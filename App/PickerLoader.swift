import Foundation
@preconcurrency import Photos
import UniformTypeIdentifiers

struct PickerInput: @unchecked Sendable {
    let id: UUID
    let identifier: String?
    let provider: NSItemProvider
}

/// Cancellation is shared by the UI, provider callbacks and synchronous image work.
final class WorkCancellation: @unchecked Sendable {
    enum Reason: Sendable { case user, memoryPressure, background }
    private let lock = NSLock()
    private var stopReason: Reason?
    private var progressText: String?
    var progress: String? { lock.lock();defer { lock.unlock() };return progressText }
    func updateProgress(_ text:String) { lock.lock();progressText=text;lock.unlock() }
    private var callbacks: [UUID: @Sendable () -> Void] = [:]
    var reason: Reason? { lock.lock(); defer { lock.unlock() }; return stopReason }
    var isCancelled: Bool { reason != nil }
    func check() throws { if isCancelled { throw ScrollStitchError.cancelled } }
    func cancel(reason: Reason = .user) {
        lock.lock()
        // Retain the first observed cause, including when a late UI cancellation arrives.
        if stopReason == nil { stopReason = reason }
        let actions = Array(callbacks.values); callbacks.removeAll(); lock.unlock()
        actions.forEach { $0() }
    }
    func register(_ action: @escaping @Sendable () -> Void) -> UUID {
        let id = UUID(); lock.lock(); let run = stopReason != nil
        if !run { callbacks[id] = action }; lock.unlock()
        if run { action() }; return id
    }
    func unregister(_ id: UUID) { lock.lock(); callbacks[id] = nil; lock.unlock() }
}

private final class ProviderRequest<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, any Error>?
    private var progress: Progress?
    private var ended = false
    init(_ continuation: CheckedContinuation<Value, any Error>) { self.continuation = continuation }
    func setProgress(_ progress: Progress) {
        lock.lock(); self.progress = progress; let cancel = ended; lock.unlock()
        if cancel { progress.cancel() }
    }
    func finish(_ result: Result<Value, any Error>) {
        lock.lock(); guard !ended else { lock.unlock(); return }
        ended = true; let continuation = self.continuation; self.continuation = nil; lock.unlock()
        continuation?.resume(with: result)
    }
    func cancel() {
        lock.lock(); let progress = self.progress; lock.unlock()
        finish(.failure(ScrollStitchError.cancelled)); progress?.cancel()
    }
}

enum PickerLoader {
    static func ingest(_ input: PickerInput, store: TaskStore, taskID: UUID, cancellation: WorkCancellation, retaining access: ImportBatchAccess? = nil) async throws -> SourceAsset {
        try cancellation.check()
        if input.provider.canLoadObject(ofClass: PHLivePhoto.self) {
            let selection = try await loadLivePhoto(input, cancellation: cancellation)
            let directory = try store.taskDirectory(taskID)
            let stem = "temporary/live-" + UUID().uuidString
            let image = try AssetPath(stem + ".image").resolved(in: directory)
            let movie = try AssetPath(stem + ".mov").resolved(in: directory)
            defer {
                try? FileManager.default.removeItem(at: image)
                try? FileManager.default.removeItem(at: movie)
                withExtendedLifetime(selection) {}
                withExtendedLifetime(access) {}
            }
            try await copyResource(selection.photo, to: image, maximumBytes: 64 * 1024 * 1024, cancellation: cancellation)
            try await copyResource(selection.movie, to: movie, maximumBytes: LivePhotoVideo.maximumBytes, cancellation: cancellation)
            try cancellation.check()
            let still = try ImageImporter.ingest(image, store: store, taskID: taskID)
            return try store.importLivePhotoVideo(from: movie, for: still, taskID: taskID)
        }
        return try await withCheckedThrowingContinuation { continuation in
            let request = ProviderRequest(continuation)
            let registration = cancellation.register { request.cancel() }
            if cancellation.isCancelled { cancellation.unregister(registration); return }
            let requiresOwner=access != nil
            let progress = input.provider.loadFileRepresentation(forTypeIdentifier: UTType.image.identifier) { [weak access] url, error in
                // Pending provider callbacks do not keep a cancelled batch's lease alive.
                // A callback already copying a file retains the owner until its copy ends.
                let callbackOwner=access
                defer { cancellation.unregister(registration); withExtendedLifetime(callbackOwner) {} }
                do {
                    guard !requiresOwner || callbackOwner != nil else { throw ScrollStitchError.cancelled }
                    try cancellation.check()
                    guard error == nil, let url else { throw ScrollStitchError.unsupportedInput }
                    // Provider URL lifetime ends on callback return: inspect and copy here.
                    let asset = try ImageImporter.ingest(url, store: store, taskID: taskID)
                    try cancellation.check()
                    request.finish(.success(asset))
                } catch { request.finish(.failure(error)) }
            }
            request.setProgress(progress)
        }
    }

    private static func loadLivePhoto(_ input: PickerInput, cancellation: WorkCancellation) async throws -> PickerLivePhoto {
        try await withCheckedThrowingContinuation { continuation in
            let request = ProviderRequest(continuation)
            let registration = cancellation.register { request.cancel() }
            guard !cancellation.isCancelled else { cancellation.unregister(registration); return }
            let progress = input.provider.loadObject(ofClass: PHLivePhoto.self as NSItemProviderReading.Type) { object, error in
                defer { cancellation.unregister(registration) }
                guard let photo = object as? PHLivePhoto, error == nil, let pair = PickerLivePhoto(photo) else {
                    request.finish(.failure(ScrollStitchError.unsupportedInput))
                    return
                }
                request.finish(.success(pair))
            }
            request.setProgress(progress)
        }
    }

    private static func copyResource(_ resource: PHAssetResource, to url: URL, maximumBytes: Int,
                                     cancellation: WorkCancellation) async throws {
        try cancellation.check()
        #if os(iOS)
        let attributes: [FileAttributeKey: Any] = [.protectionKey: FileProtectionType.complete]
        #else
        let attributes: [FileAttributeKey: Any] = [:]
        #endif
        guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: attributes) else {
            throw ScrollStitchError.storageFailure
        }
        let file = try FileHandle(forWritingTo: url)
        try await withCheckedThrowingContinuation { continuation in
            let copy = LiveResourceCopy(file: file, maximumBytes: maximumBytes, continuation: continuation)
            let registration = cancellation.register { copy.stop(with: ScrollStitchError.cancelled) }
            guard !cancellation.isCancelled else {
                cancellation.unregister(registration)
                copy.finish(nil)
                return
            }
            let options = PHAssetResourceRequestOptions()
            options.isNetworkAccessAllowed = true
            let id = PHAssetResourceManager.default().requestData(for: resource, options: options,
                dataReceivedHandler: { copy.append($0) },
                completionHandler: { error in
                    cancellation.unregister(registration)
                    copy.finish(error)
                })
            copy.setRequestID(id)
        }
    }
}

private struct PickerLivePhoto: @unchecked Sendable {
    // Keep the provider's Live Photo representation alive while copying its resources.
    let owner: PHLivePhoto
    let photo: PHAssetResource
    let movie: PHAssetResource
    init?(_ livePhoto: PHLivePhoto) {
        let resources = PHAssetResource.assetResources(for: livePhoto)
        let versions: [(PHAssetResourceType, PHAssetResourceType)] = [
            (.fullSizePhoto, .fullSizePairedVideo), (.photo, .pairedVideo),
        ]
        for (imageType, videoType) in versions {
            guard let image = resources.first(where: { $0.type == imageType }),
                  let video = resources.first(where: { $0.type == videoType }) else { continue }
            owner = livePhoto
            photo = image
            movie = video
            return
        }
        return nil
    }
}

private final class LiveResourceCopy: @unchecked Sendable {
    private let lock = NSLock()
    private let file: FileHandle
    private let maximumBytes: Int
    private var continuation: CheckedContinuation<Void, any Error>?
    private var requestID: PHAssetResourceDataRequestID?
    private var bytes = 0
    private var failure: (any Error)?

    init(file: FileHandle, maximumBytes: Int, continuation: CheckedContinuation<Void, any Error>) {
        self.file = file
        self.maximumBytes = maximumBytes
        self.continuation = continuation
    }

    func setRequestID(_ id: PHAssetResourceDataRequestID) {
        lock.lock()
        requestID = id
        let cancelled = failure != nil
        lock.unlock()
        if cancelled { PHAssetResourceManager.default().cancelDataRequest(id) }
    }

    func append(_ data: Data) {
        lock.lock()
        guard continuation != nil, failure == nil else { lock.unlock(); return }
        do {
            guard data.count <= maximumBytes - bytes else { throw ScrollStitchError.budgetExceeded }
            try file.write(contentsOf: data)
            bytes += data.count
            lock.unlock()
        } catch {
            failure = error
            let id = requestID
            lock.unlock()
            finish(error)
            if let id { PHAssetResourceManager.default().cancelDataRequest(id) }
        }
    }

    func stop(with error: any Error) {
        lock.lock()
        guard continuation != nil, failure == nil else { lock.unlock(); return }
        failure = error
        let id = requestID
        lock.unlock()
        finish(error)
        if let id { PHAssetResourceManager.default().cancelDataRequest(id) }
    }

    func finish(_ error: (any Error)?) {
        lock.lock()
        let completion = continuation
        continuation = nil
        let storedError = failure ?? error
        lock.unlock()
        guard let completion else { return }
        do {
            defer { try? file.close() }
            if let storedError { throw storedError }
            try file.synchronize()
        } catch {
            completion.resume(throwing: error)
            return
        }
        completion.resume()
    }
}

/// Shared by the actual picker UI and isolated provider diagnostics.
enum PickerBatchLoader {
    static func ingest(_ inputs: [PickerInput], store: TaskStore, interactionAt: Date,
                       cancellation: WorkCancellation, taskID: UUID? = nil,
                       expectedRevision: UInt64? = nil, replacing: UUID? = nil) async throws -> TaskManifest {
        try cancellation.check()
        let access=try store.beginImport(taskID:taskID,expectedRevision:expectedRevision,replacing:replacing,
            selections:inputs.map { ImportSelection(id:$0.id,identifier:$0.identifier) },now:interactionAt)
        guard let access else {
            guard let current=try store.current() else { throw ScrollStitchError.invalidSelection }
            return current
        }
        defer { withExtendedLifetime(access) {} }
        do {
            for (index,slot) in access.slots.enumerated() {
                if cancellation.isCancelled { break }
                guard let input=inputs.first(where:{$0.id==slot.inputID}) else { throw ScrollStitchError.invalidSelection }
                cancellation.updateProgress("正在添加图片 \(index+1) / \(access.slots.count)…")
                let asset: SourceAsset?, issue: ImportIssue?
                do {
                    asset=try await PickerLoader.ingest(input,store:store,taskID:access.taskID,cancellation:cancellation,retaining:access)
                    issue=nil
                } catch {
                    asset=nil
                    issue=cancellation.isCancelled ? .cancelled : ((error as? ScrollStitchError) == .budgetExceeded ? .tooLarge:.unavailable)
                }
                if cancellation.isCancelled { break }
                _=try store.completeImportItem(taskID:access.taskID,batchID:access.batchID,itemID:slot.itemID,asset:asset,issue:issue)
            }
            _=try store.finishImport(taskID:access.taskID,batchID:access.batchID)
        } catch {
            _=try? store.finishImport(taskID:access.taskID,batchID:access.batchID)
            throw error
        }
        guard let manifest=try store.current(), manifest.taskID==access.taskID else { throw ScrollStitchError.staleOperation }
        return manifest
    }
}
