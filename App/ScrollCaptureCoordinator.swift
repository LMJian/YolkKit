#if canImport(ScreenCaptureKit)
import SwiftUI
import UIKit
@preconcurrency import ActivityKit
import UserNotifications
import WidgetKit
@preconcurrency import BackgroundTasks

private struct CaptureStartError: LocalizedError, CustomLocalizedStringResourceConvertible {
    let localizedStringResource: LocalizedStringResource
    var errorDescription: String? { String(localized: localizedStringResource) }
}

/// App-owned orchestration survives view dismissal. Native capture only emits
/// committed frames; computation and the durable Photos ledger own completion.
@MainActor final class ScrollCaptureCoordinator: NSObject, ObservableObject {
    static let shared = ScrollCaptureCoordinator()
    @Published private(set) var session: ScrollSession?
    struct PendingCapture: Identifiable {
        let work: ScrollSession
        let canRetry: Bool
        let canDiscard: Bool
        var id: UUID { work.id }
    }
    @Published private(set) var pendingCaptures: [PendingCapture] = []
    @Published private(set) var message = "从控制中心开始滚动截图"
    @Published private(set) var errorMessage: String?
    @Published var axis: ScrollAxis = .vertical {
        didSet { UserDefaults.standard.set(axis.rawValue, forKey: "scroll.axis") }
    }
    @Published var keepsStatusBar = false {
        didSet { UserDefaults.standard.set(keepsStatusBar, forKey: "scroll.keepsStatusBar") }
    }
    private let native = ScrollNativeCapture()
    private var library: ScrollLibrary?
    private var store: TaskStore?
    private var owner: FileLease?
    private var activity: Activity<ScrollActivityAttributes>?
    private var worker: Task<Void, Never>?
    private var computeCancellation: WorkCancellation?
    private var scheduledTask: BGProcessingTask?
    private var background: UIBackgroundTaskIdentifier = .invalid
    private var backgroundGeneration = UUID()
    private var interrupted = false
    private var pendingFinish = false
    private var operation = false
    private var cleaningSavedMedia = false
    private let photos = PhotoExportController(writer: PhotoKitWriter())

    override private init() {
        super.init()
        axis = ScrollAxis(rawValue: UserDefaults.standard.string(forKey: "scroll.axis") ?? "") ?? .vertical
        keepsStatusBar = UserDefaults.standard.bool(forKey: "scroll.keepsStatusBar")
        native.onSelected = { [weak self] in try self?.transition(.selected) }
        native.onStarted = { [weak self] in
            guard let self else { return }
            do {
                try self.transition(.recordingStarted)
                await self.announce("收起系统提示后，沿选定方向缓慢滚动")
            } catch { await self.native.cancel(message: "无法保存本次截图状态。") }
        }
        native.onStopped = { [weak self] userStopped in
            guard let self else { return }
            self.interrupted = !userStopped
            await self.finish()
        }
        native.onFailure = { [weak self] message in
            self?.owner = nil
            await self?.fail(message)
        }
    }

    private func openLibrary() throws -> ScrollLibrary {
        if let library { return library }
        guard let group = Bundle.main.object(forInfoDictionaryKey: "ScrollStitchAppGroup") as? String,
              let root = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) else {
            throw ScrollStitchError.storageFailure
        }
        let value = try ScrollLibrary(root: root.appendingPathComponent("Library/ScrollStitch/scrolls"))
        library = value; return value
    }
    var active: Bool { session?.phase.unfinished == true }

    func toggle() async throws {
        if native.choosing { native.represent(); await native.waitForPicker(); return }
        if let phase = session?.phase, [.starting, .recording, .paused].contains(phase) {
            await finish(); return
        }
        guard !operation, !active, worker == nil, native.idle else { return }
        await recover()
        guard !operation, !active, worker == nil, native.idle else { return }
        operation = true
        do {
            guard ActivityAuthorizationInfo().areActivitiesEnabled else {
                throw CaptureStartError(localizedStringResource: "请在系统设置中允许皮蛋使用实时活动，才能在灵动岛点「完成」。")
            }
            let library = try openLibrary()
            let (value, store, lease) = try library.begin(axis: axis)
            session = value; self.store = store; owner = lease
            interrupted = false; pendingFinish = false; errorMessage = nil
            let archive = try ScrollFrameArchive(store: store, taskID: value.taskID, owner: lease,
                options: ScrollCaptureOptions(axis: axis, keepsStatusBar: keepsStatusBar),
                topCropRatio: ScrollNativeCapture.topCropRatio())
            // Never ask for screen sharing without the user's Done control.
            guard await announce("请确认共享整个屏幕") else {
                throw CaptureStartError(localizedStringResource: "实时活动未能启动，未开始共享。请检查皮蛋的实时活动设置后重试。")
            }
            try native.present(archive: archive)
            releaseOperation()
            await native.waitForPicker()
        } catch {
            releaseOperation()
            if let session, let store, let owner { try? store.finishCapture(taskID: session.taskID, owner: owner, reason: .unknown) }
            owner = nil
            if let failure = error as? CaptureStartError {
                await fail(failure.localizedDescription)
                throw failure
            }
            await fail("暂时无法开始共享。请结束其他录屏后重试。")
        }
    }

    private func transition(_ event: ScrollEvent) throws {
        guard var value = session, let library else { throw ScrollStitchError.wrongTask }
        try value.apply(event); try library.save(value); session = value
    }
    private func releaseOperation() {
        operation = false
        if pendingFinish {
            pendingFinish = false
            let id = session?.id
            Task {
                guard self.session?.id == id else { return }
                await finish()
            }
        }
    }
    func nextPage() async {
        guard !operation, let phase = session?.phase, phase == .recording || phase == .paused else { return }
        operation = true
        defer { releaseOperation() }
        do {
            let state = try native.togglePage()
            if state.paused {
                try transition(.pagePaused(state.page))
                await announce("已暂停，换好页面后点继续")
            } else {
                try transition(.pageResumed(state.page))
                await announce("继续截图，收起面板后缓慢滚动")
            }
        } catch { await native.cancel(message: "换页未完成，原始画面已保留。") }
    }
    func finish() async {
        if operation {
            if let phase = session?.phase, [.starting, .recording, .paused].contains(phase) { pendingFinish = true }
            return
        }
        guard let phase = session?.phase, [.recording, .paused, .starting].contains(phase) else { return }
        operation = true; defer { releaseOperation() }
        beginBackground()
        do {
            try transition(.finish)
            // stop seals the sample queue before yielding to the system. An
            // ActivityKit update must never extend the recording past Done.
            try await native.stop(complete: !interrupted)
            owner = nil
            try transition(.inputSealed)
            launchProcessing()
        } catch {
            // The session write itself can fail (e.g. a full disk). Still
            // stop sharing and release the archive's capture lease.
            if !native.idle { try? await native.stop(complete: !interrupted) }
            owner = nil
            await fail("画面未能完整封存，原始素材已保留。")
        }
    }
    private func launchProcessing() {
        guard worker == nil,let session,let store else {return}
        let cancellation=WorkCancellation();computeCancellation=cancellation
        // Register recovery before computation begins, so process suspension
        // cannot require a view to replay a one-shot "generate" flag.
        try? ScrollBackground.enqueue()
        beginBackground()
        worker=Task { [weak self] in
            guard let self else {return}
            defer {
                self.worker=nil;self.computeCancellation=nil;self.endBackground()
                self.scheduledTask?.setTaskCompleted(success:self.session?.phase == .saved)
                self.scheduledTask=nil
                if cancellation.isCancelled,UIApplication.shared.applicationState == .active {
                    Task {await self.recover()}
                }
            }
            do {
                if session.phase == .processing { await self.announce("正在整理长图…") }
                let set=try await Task.detached(priority:.userInitiated) {
                        try await CapturePipeline.resume(store:store,taskID:session.taskID,
                            selectionFingerprint:session.selectionFingerprint,
                            cancelled:{cancellation.isCancelled})
                    }.value
                guard set.readyForPhotoSave else {
                    throw CaptureProcessingError.invalid(set.gaps.first ?? "没有找到可完整连接的内容。")
                }
                if self.session?.phase == .processing {try self.transition(.reconstructed)}
                await self.announce("正在保存到照片…")
                let results=set.pages.map(\.result)
                // A cancelled batch can stop before reading its first page.
                // Published state from an earlier capture must not classify it.
                self.photos.restore(nil)
                let count=await self.photos.saveAll(store:store,results:results,
                    requestPermission:UIApplication.shared.applicationState == .active,
                    cancelled:{cancellation.isCancelled})
                if count==results.count {
                    try self.transition(.photosSaved(count))
                    self.recordExecution("photos-saved",detail:String(count))
                    ScrollBackground.cancel()
                    await self.announce("已保存到照片")
                    await self.notifySaved(session:session,count:count)
                    if let library = self.library, let saved = self.session {
                        await Task.detached(priority: .utility) {
                            try? library.discardSavedMedia(for: saved)
                        }.value
                    }
                } else if self.photos.state == .unknown {
                    try self.transition(.uncertainSave);await self.announce("保存结果待确认，未重复写入")
                } else if self.photos.state == .denied || self.photos.state == .restricted {
                    try self.transition(.permissionDenied);await self.announce("请允许添加照片，长图已保留")
                } else if cancellation.isCancelled {
                    throw ScrollStitchError.cancelled
                } else {await self.fail("保存未完成，长图已保留。")}
                if let library = self.library { self.refreshPendingCaptures(in: library) }
            } catch ScrollStitchError.cancelled {
                self.recordExecution("processing-suspended")
                try? ScrollBackground.enqueue()
                await self.announce("整理进度已保留，等待系统继续处理")
            } catch {
                if !UIApplication.shared.isProtectedDataAvailable {
                    try? ScrollBackground.enqueue()
                    await self.announce("整理进度已保留，设备解锁后继续")
                } else {await self.fail(error.localizedDescription)}
            }
        }
    }
    func protectedDataUnavailable() {
        computeCancellation?.cancel(reason:.background)
        if session?.phase == .processing || session?.phase == .saving {try? ScrollBackground.enqueue()}
    }
    func resumeBackground(_ task:BGProcessingTask) async {
        guard scheduledTask == nil else {task.setTaskCompleted(success:false);return}
        guard UIApplication.shared.isProtectedDataAvailable else {
            try? ScrollBackground.enqueue();task.setTaskCompleted(success:false);return
        }
        scheduledTask=task
        recordExecution("deferred-running")
        let taskID = ObjectIdentifier(task)
        task.expirationHandler={ @Sendable [weak self] in
            Task { @MainActor in
                guard let self, self.scheduledTask.map(ObjectIdentifier.init) == taskID else { return }
                self.computeCancellation?.cancel(reason:.background)
            }
        }
        await recover()
        if worker == nil, scheduledTask === task {task.setTaskCompleted(success:session?.phase == .saved);scheduledTask=nil}
    }
    private func recordExecution(_ event:String,detail:String? = nil) {
        guard let store,let session,let directory=try? store.taskDirectory(session.taskID) else {return}
        let url=directory.appendingPathComponent("background-execution.jsonl")
        var entry:[String:Any]=["event":event,"uptime":ProcessInfo.processInfo.systemUptime,
                               "applicationState":UIApplication.shared.applicationState.rawValue]
        if let detail {entry["detail"]=detail}
        guard var bytes=try? JSONSerialization.data(withJSONObject:entry,options:[.sortedKeys]) else {return}
        bytes.append(10)
        if !FileManager.default.fileExists(atPath:url.path) {FileManager.default.createFile(atPath:url.path,contents:nil)}
        if let file=try? FileHandle(forWritingTo:url) {
            defer {try? file.close()}
            try? file.seekToEnd();try? file.write(contentsOf:bytes);try? file.synchronize()
            try? protectCaptureFile(url)
        }
    }
    /// Called on launch/foreground. Compute retries are safe; Photos uses its durable ledger.
    func recover() async {
        guard !operation, worker == nil, native.idle, owner == nil else { return }
        guard UIApplication.shared.isProtectedDataAvailable else {return}
        do {
            let library=try openLibrary()
            let sessions = try library.sessions()
            refreshPendingCaptures(in: library, from: sessions)
            cleanPreviouslySavedMedia(sessions, in: library)
            // Commit the snapshot before the first suspension. Another intent
            // can start a new session while an old activity is being dismissed.
            let activities = Activity<ScrollActivityAttributes>.activities
            guard var value = sessions.first(where: { $0.phase.unfinished }) else {
                activity = nil
                refreshControls(.idle)
                for previous in activities { await previous.end(nil, dismissalPolicy: .immediate) }
                return
            }
            let store=try library.store(for:value.id)
            try value.recover(from: store)
            try library.save(value);self.session=value;self.store=store
            activity = activities.first { $0.attributes.sessionID == value.id.uuidString }
            if value.phase == .processing || value.phase == .saving {launchProcessing()}
            else {
                refreshPendingCaptures(in: library)
                if value.phase == .saveUncertain {
                    await announce("保存结果待确认，未重复写入")
                } else {
                    let text = value.message ?? "录制被中断，原始素材已保留"
                    errorMessage = text
                    await announce(text)
                }
            }
            for previous in activities where previous.attributes.sessionID != value.id.uuidString {
                await previous.end(nil, dismissalPolicy: .immediate)
            }
        } catch {errorMessage="恢复未完成，现有文件已保留。"}
    }
    private func cleanPreviouslySavedMedia(_ sessions: [ScrollSession], in library: ScrollLibrary) {
        guard !cleaningSavedMedia, UIApplication.shared.applicationState == .active else { return }
        let saved = sessions.filter { $0.phase == .saved }
        guard !saved.isEmpty else { return }
        cleaningSavedMedia = true
        Task {
            await Task.detached(priority: .utility) {
                for work in saved { try? library.discardSavedMedia(for: work) }
            }.value
            cleaningSavedMedia = false
        }
    }
    private func refreshPendingCaptures(in library: ScrollLibrary, from sessions: [ScrollSession]? = nil) {
        guard let sessions = sessions ?? (try? library.sessions()) else { return }
        pendingCaptures = sessions.compactMap { work in
            switch work.phase {
            case .permissionRequired, .saveUncertain:
                return PendingCapture(work: work, canRetry: work.phase == .permissionRequired, canDiscard: false)
            case .failed, .interrupted:
                guard let store = try? library.store(for: work.id) else { return nil }
                let canRetry = (try? work.retrying(in: store)) != nil
                let canDiscard = (try? work.canDiscardFailedCapture(in: store)) == true
                guard canRetry || canDiscard else { return nil }
                return PendingCapture(work: work, canRetry: canRetry, canDiscard: canDiscard)
            default: return nil
            }
        }
    }
    func discard(_ work: ScrollSession) async {
        guard !operation, !active, worker == nil, let library else { return }
        operation = true
        defer { releaseOperation() }
        do {
            try await Task.detached(priority: .utility) { try library.discardFailedCapture(work) }.value
            if session?.id == work.id { session = nil; store = nil; errorMessage = nil }
        } catch {
            errorMessage = "无法删除这次截图，请检查保存状态或稍后重试。"
        }
        refreshPendingCaptures(in: library)
    }
    /// Explicit recovery is available only for a sealed input or completed
    /// result. The durable photo ledger still blocks uncertain writes.
    func retry(_ work:ScrollSession) async {
        guard !operation, !active, worker == nil, let library else { return }
        do {
            let store=try library.store(for:work.id)
            guard let current = try library.sessions().first(where: { $0.id == work.id }) else {
                throw ScrollStitchError.wrongTask
            }
            guard let value = try current.retrying(in: store) else {
                errorMessage="录制未完整封存，原始素材已保留，可重新开始截图。";return
            }
            try library.save(value);session=value;self.store=store;errorMessage=nil
            launchProcessing()
        } catch {errorMessage="当前记录不能自动重试，原始素材和保存记录已保留。"}
    }
    private func beginBackground() {
        guard background == .invalid else {return}
        let token = UUID(); backgroundGeneration = token
        background=UIApplication.shared.beginBackgroundTask(withName:"CompleteScrollScreenshot") { [weak self] in
            Task { @MainActor in
                guard let self, self.backgroundGeneration == token else { return }
                if self.scheduledTask == nil {
                    self.computeCancellation?.cancel(reason:.background)
                }
                self.endBackground()
            }
        }
    }
    private func endBackground() {
        backgroundGeneration = UUID()
        if background != .invalid {UIApplication.shared.endBackgroundTask(background);background = .invalid}
    }
    @discardableResult private func announce(_ text:String) async -> Bool {
        message=text
        guard let session else {return false}
        refreshControls(ScrollControlPhase(sessionPhase:session.phase.rawValue))
        let content=ActivityContent(state:ScrollActivityAttributes.ContentState(phase:session.phase.rawValue,message:text,page:session.page),staleDate:nil)
        if let activity {
            if session.phase.unfinished {await activity.update(content)}
            else {
                self.activity = nil
                await activity.end(content,dismissalPolicy:.after(Date().addingTimeInterval(15)))
            }
        } else if session.phase.unfinished,ActivityAuthorizationInfo().areActivitiesEnabled {
            activity=try? Activity.request(attributes:ScrollActivityAttributes(sessionID:session.id.uuidString),content:content,pushType:nil)
        }
        return activity != nil
    }
    private func refreshControls(_ phase: ScrollControlPhase) {
        ScrollControlState.publish(phase)
        ControlCenter.shared.reloadControls(ofKind: ScrollControlState.mainKind)
        ControlCenter.shared.reloadControls(ofKind: ScrollControlState.pageKind)
    }
    private func notifySaved(session:ScrollSession,count:Int) async {
        let center=UNUserNotificationCenter.current(),settings=await center.notificationSettings()
        guard [.authorized,.provisional,.ephemeral].contains(settings.authorizationStatus),
              UIApplication.shared.applicationState != .active else {return}
        let content=UNMutableNotificationContent()
        content.title = "长图已保存"
        content.body = "已将 \(count) 张图片保存到「照片」，请在「照片」中查看。"
        try? await center.add(UNNotificationRequest(identifier:"scroll.saved."+session.id.uuidString,content:content,trigger:nil))
    }
    private func fail(_ text:String) async {
        if active {
            do { try transition(.failed(text)) }
            catch { try? session?.apply(.failed(text)) }
        }
        errorMessage = text
        if let library { refreshPendingCaptures(in: library) }
        await announce(text);endBackground()
    }
}
#endif
