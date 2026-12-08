import SwiftUI
import UIKit
import Darwin

typealias PrototypeSnapshot = WorkspaceSnapshot
enum CollageOutputFormat: String, Hashable, Sendable {
    case png, jpeg, livePhoto

    var stillFormat: ImageFormat? { ImageFormat(rawValue: rawValue) }
}

struct AnalysisResult: Sendable {
    let decision: LayoutDecision?
    let diagnostics: String
}
struct RenderResult: @unchecked Sendable {
    let artifact: ExportArtifact
    let result: ResultManifest
    let photoRecord: PhotoSaveRecord?
    let unreadableSave: Bool
    let preview: CGImage
    let elapsed: Double
    let maximumResidentBytes: Int
}
struct RestoredResult: @unchecked Sendable {
    let result: ResultManifest?
    let image: CGImage?
    let record: PhotoSaveRecord?
    let unreadableSave: Bool
}
struct ThumbnailResult: @unchecked Sendable { let images: [UUID:CGImage] }
enum PrototypeResult: Sendable {
    case collagePreview(CGImage, UUID)
    case thumbnails(ThumbnailResult)
    case restored(RestoredResult)
    case editFailed(PrototypeSnapshot?, ScrollStitchError)
    case snapshot(PrototypeSnapshot)
    case analysis(AnalysisResult)
    case rendered(RenderResult)
    case cleared(Bool)
    case diagnostic(DiagnosticExport)
    case inputDiagnostic(InputDiagnosticResult)
}

@MainActor final class PrototypeModel: ObservableObject {
    @Published var snapshot = PrototypeSnapshot(manifest:nil, edit:nil)
    @Published var busy = false
    @Published private(set) var operationStartedAt: Date?
    private var progressWorker: Task<Void,Never>?
    @Published var status = "正在读取本地任务…"
    @Published var errorMessage: String?
    @Published var proposal: CompositionPlan?
    @Published var downscale: CompositionPlan?
    @Published var preview: UIImage?
    @Published var artifact: ExportArtifact?
    @Published var result: ResultManifest?
    @Published var photoState: PhotoExportState = .ready
    @Published var imageShare: ImageShareSession?
    @Published var preparingExport=false
    @Published var thumbnails: [UUID:UIImage]=[:]
    @Published var collagePreview: UIImage?
    @Published var collagePreviewAssetID: UUID?
    @Published var needsAdjustment=false
    @Published var shareFeedback: String?
    private var shareFeedbackSessionID: UUID?
    private var generationFormat: CollageOutputFormat?
    var hasLivePhotoSources: Bool {
        snapshot.edit?.assets.contains { $0.livePhotoVideo != nil } == true
    }
    private let photoController=PhotoExportController(writer:PhotoKitWriter())
    var operationLocked: Bool { busy || preparingExport || photoController.inFlight || imageShare != nil || diagnostic != nil }
    var canEdit: Bool {
        !operationLocked && snapshot.manifest?.pendingCleanup == false && snapshot.edit?.activeImport == nil
    }
    var canGenerateCollage: Bool {
        guard canEdit, let edit = snapshot.edit else { return false }
        return edit.assets.count >= 2 && edit.unresolvedImports == 0
    }
    @Published var analysis = ""
    @Published var metrics = ""
    @Published var inputDiagnosticSummary = ""
    @Published var storeReady = false
    @Published var diagnostic: DiagnosticExport?
    private var lastStage = "read"
    private var lastErrorCode = "none"
    private var lastRenderSeconds: Double?
    private var store: TaskStore?
    private var activeID: UUID?
    private var cancellation: WorkCancellation?
    private var worker: Task<Void, Never>?
    private var measuring = false
    private var previousIdleTimerSetting: Bool?
    private var launchDiagnosticConsumed=false
    private var fixtureIdleTimerSetting:Bool?
    // Explicit local operator mode; normal launches always use the original store.
    @Published private(set) var fixtureName=OperatorFixtureContext.resolve(arguments:ProcessInfo.processInfo.arguments)

    init() {
        photoController.onChange = { [weak self] state in
            guard let self else { return }
            self.photoState=state
        }
        do {
            guard let group = Bundle.main.object(forInfoDictionaryKey:"ScrollStitchAppGroup") as? String,
                  let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier:group) else {
                status = "共享容器不可用。请先配置 App Group 与签名。"; return
            }
            if let fixtureName {
                store=try TaskStore(root:container.appendingPathComponent("Library/ScrollStitchM1Fixtures/"+fixtureName))
            } else { store = try TaskStore.inAppGroup(container) }
            if fixtureName != nil {
                fixtureIdleTimerSetting=UIApplication.shared.isIdleTimerDisabled
                UIApplication.shared.isIdleTimerDisabled=true
            }
            storeReady = true; refresh()
        } catch { report(error) }
    }
    func returnToOriginalWork() {
        guard !operationLocked, fixtureName != nil else { return }
        do {
            guard let group=Bundle.main.object(forInfoDictionaryKey:"ScrollStitchAppGroup") as? String,
                  let container=FileManager.default.containerURL(forSecurityApplicationGroupIdentifier:group) else {
                throw ScrollStitchError.storageFailure
            }
            let original=try TaskStore.inAppGroup(container)
            _=OperatorFixtureContext.resolve(arguments:["--m1-production"])
            fixtureName=nil;store=original
            if let fixtureIdleTimerSetting { UIApplication.shared.isIdleTimerDisabled=fixtureIdleTimerSetting;self.fixtureIdleTimerSetting=nil }
            clearOutput();snapshot=PrototypeSnapshot(manifest:nil,edit:nil)
            thumbnails=[:];refresh()
        } catch { report(error) }
    }
    nonisolated private static func read(_ store: TaskStore) throws -> PrototypeSnapshot {
        try WorkspaceRecovery.read(store)
    }
    private func clearOutput() {
        proposal=nil; downscale=nil; preview=nil; artifact=nil; result=nil; analysis=""; metrics=""; shareFeedback=nil
        shareFeedbackSessionID = nil
        needsAdjustment=false
        photoController.restore(nil)
    }
    private func launch(_ label: String, operation: @escaping @Sendable (WorkCancellation) async throws -> PrototypeResult) {
        guard !operationLocked else { return }
        let id = UUID(), flag = WorkCancellation()
        activeID = id; cancellation = flag; busy = true; status = label; errorMessage = nil
        operationStartedAt=Date()
        // Cover the short cooperative unwind before releasing any shared-container lock.
        // Work is cancelled immediately on leaving the foreground, not kept running there.
        let background=UIApplication.shared.beginBackgroundTask(withName:"Finish local image work") {
            flag.cancel(reason:.background)
        }
        progressWorker=Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for:.milliseconds(250)) } catch { break }
                guard let self,self.activeID==id else { break }
                if !flag.isCancelled,let progress=flag.progress { self.status=progress }
            }
        }
        worker = Task { [weak self] in
            let result = await Task.detached(priority:.userInitiated) { () -> Result<PrototypeResult, any Error> in
                do { return .success(try await operation(flag)) } catch { return .failure(error) }
            }.value
            if background != .invalid { UIApplication.shared.endBackgroundTask(background) }
            guard let self, self.activeID == id else { return }
            self.progressWorker?.cancel();self.progressWorker=nil;self.operationStartedAt=nil
            if let previous = self.previousIdleTimerSetting {
                UIApplication.shared.isIdleTimerDisabled = previous
                self.previousIdleTimerSetting = nil
            }
            self.measuring = false
            self.busy = false; self.worker = nil; self.cancellation = nil; self.activeID = nil
            if flag.isCancelled {
                self.generationFormat=nil
                if case .success(.snapshot(let snapshot)) = result { self.apply(.snapshot(snapshot)) }
                if case .success(.editFailed(let snapshot,_)) = result {
                    if let snapshot { self.apply(.snapshot(snapshot)) } else { self.clearOutput() }
                }
                if flag.reason == .memoryPressure { self.status = "系统内存紧张，处理已停止。已提交素材已保留，请刷新查看。" }
                else if flag.reason == .background {
                    self.status="处理已暂停，原始素材已保留。返回后可继续生成。"
                } else { self.report(ScrollStitchError.cancelled) }
                if flag.reason == .background, UIApplication.shared.applicationState == .active { self.refresh() }
                return
            }
            switch result {
            case .success(let value): self.apply(value)
            case .failure(let error): self.report(error)
            }
        }
    }
    private func apply(_ result: PrototypeResult) {
        switch result {
        case .collagePreview(let image,let id):
            collagePreview=UIImage(cgImage:image);collagePreviewAssetID=id
        case .thumbnails(let loaded):
            thumbnails=loaded.images.mapValues { UIImage(cgImage:$0) }
        case .inputDiagnostic(let result):
            status=result.complete ? (result.offlineVerified ? "本机输入与离线诊断已完成，待审阅报告。" : "本机输入诊断已完成，待审阅报告。") : "本机输入诊断已停止，记录已保留。"
            metrics=result.complete ? (result.offlineVerified ? "失败项、生成保护及离线输出已核对。" : "失败项与生成保护已核对；本次未验证离线条件。") :
                (result.stopReason == "offline_required" ? "系统仍报告网络可用，尚未开始图片检查。请保留记录，不要反复点击。" : "诊断原因：\(result.stopReason)")
            inputDiagnosticSummary=status+"\n"+metrics
        case .diagnostic(let export): diagnostic = export; status = "诊断文件已准备，由你选择保存位置"
        case .restored(let loaded):
            generationFormat=nil
            if let descriptor=loaded.result {
                guard isCurrentResult(descriptor) else { report(ScrollStitchError.staleOperation);return }
            }
            self.result=loaded.result
            preview=loaded.image.map { UIImage(cgImage:$0) }
            if let r=loaded.result, let store, let directory=try? store.taskDirectory(r.taskID), let url=try? r.path.resolved(in:directory) {
                artifact=ExportArtifact(taskID:r.taskID,revision:r.revision,url:url,size:r.size,sizeBytes:r.sizeBytes,
                    sha256:r.sha256,format:r.format == "png" ? .png : .jpeg,livePhotoVideo:r.livePhotoVideo)
            }
            photoController.restore(loaded.record,unreadable:loaded.unreadableSave)
            status = loaded.result == nil ? "内容已保留，可以继续制作" : "上次的图片已恢复"
        case .editFailed(let snapshot,let error):
            if let snapshot { apply(.snapshot(snapshot)) } else { clearOutput() }
            report(error)
        case .snapshot(let snapshot):
            if self.snapshot.manifest?.taskID != snapshot.manifest?.taskID ||
                self.snapshot.edit?.revision != snapshot.edit?.revision { clearOutput() }
            let currentIDs = Set(snapshot.edit?.assets.map(\.id) ?? [])
            thumbnails=thumbnails.filter { currentIDs.contains($0.key) }
            self.snapshot = snapshot
            status = snapshot.manifest == nil ? "选择一种方式开始" : "已读取当前任务"
            if let count = snapshot.edit?.unresolvedImports, count > 0 {
                status = "有 \(count) 张图片未能载入，请重新选择或移除。"
            }
            if snapshot.manifest != nil && self.result == nil && UIApplication.shared.applicationState == .active { restoreResult() }
        case .analysis(let result):
            if let edit=snapshot.edit {
                let plan:CompositionPlan?
                switch result.decision { case .ready(let value):plan=value;case .requiresConsent(_,_,let value):plan=value;case nil:plan=nil }
                if let plan,plan.taskID != edit.taskID || plan.revision != edit.revision { report(ScrollStitchError.staleOperation);return }
            }
            lastStage = "analysis"
            analysis = result.diagnostics
            switch result.decision {
            case .ready(let plan):
                proposal=plan; needsAdjustment=false; status="画面已整理完成"
                if let format=generationFormat { generationFormat=nil;render(format:format) }
            case .requiresConsent(let originalWidth, let originalHeight, let plan):
                downscale = plan; status = "原尺寸 \(originalWidth)×\(originalHeight) 超出预算，需要确认缩小。"
            case nil:
                generationFormat=nil;report(ScrollStitchError.invalidSelection)
            }
        case .rendered(let result):
            guard isCurrentResult(result.result) else { report(ScrollStitchError.staleOperation);return }
            lastStage = "render"; lastRenderSeconds = result.elapsed
            artifact = result.artifact; self.result=result.result; preview = UIImage(cgImage:result.preview)
            photoController.restore(result.photoRecord,unreadable:result.unreadableSave)
            metrics = String(format:"生成 %.2f 秒 · 文件 %.2f MiB\n进程生命周期最大 RSS %.1f MiB（不是单次峰值）", result.elapsed,
                Double(result.artifact.sizeBytes + (result.artifact.livePhotoVideo?.sizeBytes ?? 0))/1_048_576,
                Double(result.maximumResidentBytes)/1_048_576)
            status = "本地结果已生成并重新解码校验"
        case .cleared(let removed):
            clearOutput(); status = removed ? "本地任务已清理" : "任务仍被采集或处理占用，已登记延后清理。"
            refresh()
        }
    }
    func cancel() {
        generationFormat=nil
        cancellation?.cancel()
        // Keep busy until the worker has exited: a new task cannot race an old commit.
        status = "正在取消；已写入的素材会保留，未完成项仍需处理。"
    }
    func handleMemoryWarning() {
        cancellation?.cancel(reason:.memoryPressure)
        preview=nil; thumbnails=[:];collagePreview=nil;collagePreviewAssetID=nil
        // Keep busy until the existing worker exits; do not race a new commit or clear the task.
        status = busy ? "系统内存紧张，正在停止处理；已提交素材会保留。" : "系统内存紧张，已释放预览。原始素材已保留。"
    }
    func refresh() {
        guard let store, !operationLocked else { return }
        launch("读取本地任务…") { _ in .snapshot(try Self.read(store)) }
    }
    func importImages(_ inputs: [PickerInput], request: CollagePickerRequest) {
        guard let store, !inputs.isEmpty, !operationLocked else { return }
        let taskID=request.taskID, revision=request.revision, replacing=request.replacing, interactionAt=Date()
        launch("正在添加图片…") { cancellation in
            do {
                _ = try await PickerBatchLoader.ingest(inputs,store:store,interactionAt:interactionAt,cancellation:cancellation,
                                                       taskID:taskID,expectedRevision:revision,replacing:replacing)
                return .snapshot(try Self.read(store))
            } catch {
                // A batch may have committed some slots before storage failed. Read back
                // authoritative state before exposing any previously generated result.
                return Self.failedEdit(store,error:error)
            }
        }
    }
    nonisolated private static func failedEdit(_ store:TaskStore,error:any Error)->PrototypeResult {
        .editFailed(try? Self.read(store),(error as? ScrollStitchError) ?? .storageFailure)
    }
    private func applyCollageEdit(_ command: EditCommand) {
        guard let store, let edit=snapshot.edit, canEdit else { return }
        launch("正在保存修改…") { _ in
            do {
                _=try store.applyEdit(taskID:edit.taskID,expectedRevision:edit.revision,command:command)
                return .snapshot(try Self.read(store))
            } catch { return Self.failedEdit(store,error:error) }
        }
    }
    func removeImport(_ id: UUID) { applyCollageEdit(.remove(id)) }
    func reorderImports(_ ids: [UUID]) { applyCollageEdit(.reorder(ids)) }
    func moveImport(_ id: UUID, offset: Int) {
        guard let edit=snapshot.edit, let index=edit.imports.firstIndex(where:{$0.id==id}),
              edit.imports.indices.contains(index+offset) else { return }
        var ids=edit.imports.map(\.id); ids.swapAt(index,index+offset); reorderImports(ids)
    }
    func setCollageCrop(_ assetID: UUID, rect: CropRect?) { applyCollageEdit(.crop(assetID,rect)) }
    func undoCollageEdit() {
        guard let store,let edit=snapshot.edit,edit.undo != nil,canEdit else { return }
        launch("正在撤销…") { _ in
            do {
                _=try store.undoEdit(taskID:edit.taskID,expectedRevision:edit.revision)
                return .snapshot(try Self.read(store))
            } catch { return Self.failedEdit(store,error:error) }
        }
    }
    func loadCollagePreview(_ asset: SourceAsset) {
        guard let store,let task=snapshot.edit,task.assets.contains(asset),!operationLocked else { return }
        if collagePreviewAssetID==asset.id,collagePreview != nil { return }
        collagePreview=nil;collagePreviewAssetID=nil
        launch("正在打开图片…") { flag in
            let lease=try store.acquireShareLease(taskID:task.taskID)
            defer { withExtendedLifetime(lease) {} }
            let image=try ImageDecoder.normalized(store.assetURL(asset,taskID:task.taskID),maxDimension:1200)
            try flag.check()
            return .collagePreview(image,asset.id)
        }
    }
    func loadThumbnails() {
        guard canEdit, let store, let task=snapshot.manifest else { return }
        let assets=snapshot.edit?.assets ?? []
        guard !assets.isEmpty, !assets.allSatisfy({thumbnails[$0.id] != nil}) else { return }
        launch("正在准备画面…") { flag in
            let lease=try store.acquireShareLease(taskID:task.taskID)
            defer { withExtendedLifetime(lease) {} }
            var images:[UUID:CGImage]=[:]
            for asset in assets {
                try flag.check()
                images[asset.id]=try autoreleasepool { try ImageDecoder.normalized(store.assetURL(asset,taskID:task.taskID),maxDimension:240) }
            }
            return .thumbnails(ThumbnailResult(images:images))
        }
    }
    func prepareEditor() {
        guard canEdit else { return }
        preview=nil
        loadThumbnails()
    }
    func generate(format: CollageOutputFormat) {
        guard canEdit,snapshot.manifest?.kind == .collage, format != .livePhoto || hasLivePhotoSources else {return}
        generationFormat=format;needsAdjustment=false;analyze()
    }
    func confirmDownscale(format: CollageOutputFormat) {
        guard canEdit,let plan=downscale else { return }
        proposal=plan;downscale=nil;generationFormat=nil;render(format:format)
    }
    func declineDownscale() { downscale=nil;generationFormat=nil }
    func setOptions(spacing: Int? = nil, background: CanvasBackground? = nil, width: WidthMode? = nil) {
        applyCollageEdit(.options(spacing:spacing,background:background,width:width))
    }
    func analyze() {
        guard canEdit,let store,let task=snapshot.edit else {return}
        clearOutput()
        launch("正在排版图片…") {flag in
            try flag.check();try store.recordInteraction(taskID:task.taskID)
            let edit=try store.editSnapshot(taskID:task.taskID)
            guard edit.unresolvedImports==0 else {throw ScrollStitchError.invalidSelection}
            let decision=try LayoutEngine.propose(taskID:edit.taskID,revision:edit.revision,
                inputs:try LayoutEngine.inputs(for:edit),widthMode:edit.widthMode,
                spacingPx:edit.spacingPx,background:edit.background)
            return .analysis(AnalysisResult(decision:decision,diagnostics:"已按选择顺序排版"))
        }
    }
    func acceptDownscale() { guard canEdit else { return }; proposal = downscale; downscale = nil; status = "已确认缩小，可生成完整预览" }
    private func render(format: CollageOutputFormat) {
        guard canEdit, let store, let plan = proposal else { return }
        preview=nil; artifact=nil
        let fingerprint=selectionFingerprint
        launch(format == .livePhoto ? "正在合成实况照片…" : "正在生成图片…") { flag in
            try store.recordInteraction(taskID:plan.taskID)
            let start = ProcessInfo.processInfo.systemUptime
            let artifact: ExportArtifact
            if let stillFormat = format.stillFormat {
                artifact = try ImageRenderer.render(plan, store: store, format: stillFormat, cancelled: { flag.isCancelled })
            } else {
                artifact = try await LivePhotoRenderer.render(plan, store: store, cancelled: { flag.isCancelled }) { frame, count in
                    flag.updateProgress("正在合成实况照片 \(frame) / \(count)…")
                }
            }
            try flag.check()
            let descriptor=try Self.resultDescriptor(artifact,fingerprint:fingerprint)
            try store.publishResult(descriptor)
            let access=try store.openResult(taskID:descriptor.taskID,resultID:descriptor.id)
            let thumbnail=try ImageDecoder.normalized(access.url,maxDimension:4096)
            var record:PhotoSaveRecord?, unreadable=false
            do { record=try store.photoSaveRecord(access) } catch { unreadable=true }
            try flag.check()
            var usage = rusage(); getrusage(RUSAGE_SELF,&usage)
            return .rendered(RenderResult(artifact:artifact,result:descriptor,photoRecord:record,unreadableSave:unreadable,preview:thumbnail,
                elapsed:ProcessInfo.processInfo.systemUptime-start,maximumResidentBytes:Int(usage.ru_maxrss)))
        }
    }
    private func isCurrentResult(_ descriptor: ResultManifest) -> Bool {
        descriptor.taskID == snapshot.manifest?.taskID &&
            descriptor.revision == snapshot.edit?.revision &&
            descriptor.selectionFingerprint == selectionFingerprint
    }
    private var selectionFingerprint: String {
        snapshot.edit?.resultFingerprint ?? ""
    }
    nonisolated private static func resultDescriptor(_ artifact: ExportArtifact, fingerprint: String) throws -> ResultManifest {
        try ResultManifest(taskID:artifact.taskID,revision:artifact.revision,selectionFingerprint:fingerprint,
            path:AssetPath("exports/"+artifact.url.lastPathComponent),format:artifact.format.rawValue,
            size:artifact.size,sizeBytes:artifact.sizeBytes,sha256:artifact.sha256,livePhotoVideo:artifact.livePhotoVideo)
    }
    func restoreResult() {
        guard let store, let task=snapshot.manifest, !operationLocked else { return }
        let fingerprint=selectionFingerprint
        launch("正在恢复作品…") { flag in
            guard let descriptor=try store.currentResult(taskID:task.taskID,selectionFingerprint:fingerprint) else {
                return .restored(RestoredResult(result:nil,image:nil,record:nil,unreadableSave:false))
            }
            let access=try store.openResult(taskID:task.taskID,resultID:descriptor.id)
            let image=try ImageDecoder.normalized(access.url,maxDimension:4096)
            try flag.check()
            var record:PhotoSaveRecord?, unreadable=false
            do { record=try store.photoSaveRecord(access) } catch { unreadable=true }
            return .restored(RestoredResult(result:descriptor,image:image,record:record,unreadableSave:unreadable))
        }
    }
    func saveToPhotos(confirmedRepeat: Bool = false) {
        guard let store, let result, !operationLocked else { return }
        shareFeedback = nil
        shareFeedbackSessionID = nil
        preparingExport=true
        Task { [weak self] in
            guard let self else { return }
            self.preparingExport=false
            await self.photoController.save(store:store,result:result,confirmedRepeat:confirmedRepeat)
        }
    }
    func shareImage() {
        guard let store, let result, !operationLocked else { return }
        preparingExport=true; errorMessage=nil;shareFeedback=nil
        shareFeedbackSessionID = nil
        Task { [weak self] in
            let access=await Task.detached { () -> Result<[ResultAccess],any Error> in
                do {
                    try store.recordInteraction(taskID:result.taskID)
                    return .success(try store.openResults(taskID:result.taskID,resultIDs:[result.id]))
                } catch { return .failure(error) }
            }.value
            guard let self else { return }
            self.preparingExport=false
            switch access {
            case .success(let value):
                let session = ImageShareSession(accesses: value)
                self.shareFeedbackSessionID = session.id
                self.imageShare = session
            case .failure(let error): self.report(error)
            }
        }
    }
    func finishImageShare(sessionID: UUID, completed: Bool, failed: Bool) {
        guard shareFeedbackSessionID == sessionID else { return }
        imageShare=nil
        status=failed ? "未能分享，图片仍保留，可以重新选择分享方式" : completed ? "系统分享操作已完成" : "图片已保留，可继续查看或保存"
        shareFeedback=status
    }
    func imageShareDismissed() {
        if let sessionID = shareFeedbackSessionID, shareFeedback == nil {
            finishImageShare(sessionID: sessionID, completed: false, failed: false)
        }
    }
    func clearTask() {
        guard let store, let task = snapshot.manifest, !operationLocked else { return }
        launch("清理当前任务…") { _ in .cleared(try store.cleanup(taskID:task.taskID,explicit:true)) }
    }
    func runRequestedInputDiagnosticIfReady() {
        guard BuildMode.operatorToolsEnabled else { return }
        guard !launchDiagnosticConsumed, !busy, storeReady, UIApplication.shared.applicationState == .active,
              ProcessInfo.processInfo.arguments.contains("--m0-local-input-diagnostic") else { return }
        launchDiagnosticConsumed=true
        runInputDiagnostics(requireOffline:false)
    }
    func runInputDiagnostics(requireOffline: Bool = true) {
        guard BuildMode.operatorToolsEnabled else { return }
        guard let store, !operationLocked else { return }
        inputDiagnosticSummary=""
        let revision=Bundle.main.object(forInfoDictionaryKey:"M0BuildRevision") as? String ?? "unbound"
        measuring=true;previousIdleTimerSetting=UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled=true
        launch(requireOffline ? "检查离线状态，运行自制输入异常与恢复诊断…" : "运行本机输入异常与恢复诊断；本次不验证离线条件…") { flag in
            .inputDiagnostic(try await InputDiagnostics.run(store:store,cancellation:flag,buildRevision:revision,requireOffline:requireOffline))
        }
    }
    func suspendMeasurements() {
        if busy {
            generationFormat=nil
            cancellation?.cancel(reason:.background)
            status="正在暂停处理，原始素材会保留…"
        }
    }
    func exportDiagnostics() {
        guard let store, let task = snapshot.manifest, !operationLocked else { return }
        let stage = lastStage, errorCode = lastErrorCode, elapsed = lastRenderSeconds
        launch("准备本地诊断文件…") { flag in
            try flag.check()
            try store.recordInteraction(taskID:task.taskID)
            return .diagnostic(try DiagnosticExport.create(store:store,taskID:task.taskID,lastStage:stage,errorCode:errorCode,renderSeconds:elapsed))
        }
    }
    private func report(_ error: any Error) {
        generationFormat=nil
        lastErrorCode = (error as? ScrollStitchError).map { String(describing:$0) } ?? "system_error"
        let message: String
        switch error as? ScrollStitchError {
        case .cancelled: message = "操作已取消，原始素材已保留。"
        case .existingTask: message = "请先完成当前作品，再开始新的制作。"
        case .invalidSelection: message = "请选择 2–20 张有效图片，并处理全部未完成项。"
        case .budgetExceeded: message = "图片过大，请选择更短的内容范围或减少图片后重试。"
        case .revisionConflict, .staleOperation, .wrongTask: message = "内容已经变化，请重新打开当前作品后重试。"
        default: message = "暂时无法完成，原始素材已保留。请稍后再试。"
        }
        status = message; errorMessage = message
    }
}
