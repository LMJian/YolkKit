import Foundation

public enum ScrollAxis: String, Codable, CaseIterable, Sendable { case vertical, horizontal }
public enum ScrollPhase: String, Codable, Sendable {
    case choosing, starting, recording, paused, sealing, processing, saving, saved
    case permissionRequired, interrupted, failed, saveUncertain
    public var capturing: Bool { [.choosing, .starting, .recording, .paused, .sealing].contains(self) }
    public var unfinished: Bool { capturing || self == .processing || self == .saving }
}
public enum ScrollEvent: Sendable {
    case selected, recordingStarted, pagePaused(Int), pageResumed(Int), finish, inputSealed
    case reconstructed, photosSaved(Int), permissionDenied, uncertainSave, failed(String), interrupted
}
/// A durable user request. Views never own this state or start automatic work.
public struct ScrollSession: Codable, Equatable, Sendable, Identifiable {
    public var version = 1
    public let id: UUID
    public let taskID: UUID
    public let axis: ScrollAxis
    public let createdAt: Date
    public private(set) var phase: ScrollPhase = .choosing
    public private(set) var page = 0
    public private(set) var savedPages = 0
    public private(set) var message: String?
    var selectionFingerprint: String { TaskStore.digest(data: Data(id.uuidString.utf8)) }
    public init(id: UUID = UUID(), taskID: UUID, axis: ScrollAxis, now: Date = Date()) {
        self.id=id; self.taskID=taskID; self.axis=axis; self.createdAt=now
    }
    public mutating func apply(_ event: ScrollEvent) throws {
        switch (phase,event) {
        case (.choosing,.selected): phase = .starting
        case (.starting,.recordingStarted): phase = .recording
        case (.recording,.pagePaused(let current)),(.paused,.pagePaused(let current)):
            guard current == page else { throw ScrollStitchError.staleOperation }
            phase = .paused
        case (.paused,.pageResumed(let next)):
            guard next == page || next == page + 1 else { throw ScrollStitchError.staleOperation }
            page = next; phase = .recording
        case (.recording,.pageResumed(let current)):
            guard current == page else { throw ScrollStitchError.staleOperation }
        case (.recording,.finish),(.paused,.finish),(.starting,.finish): phase = .sealing
        case (.sealing,.inputSealed): phase = .processing
        case (.processing,.reconstructed): phase = .saving
        case (.saving,.photosSaved(let count)):
            guard count>0 else { throw ScrollStitchError.corruptData }
            savedPages=count; phase = .saved; message=nil
        case (.saving,.permissionDenied): phase = .permissionRequired
        case (.saving,.uncertainSave): phase = .saveUncertain
        case (_,.failed(let reason)): phase = .failed; message=String(reason.prefix(240))
        case (_,.interrupted): phase = .interrupted
        // Duplicate delivery cannot toggle a paused session or increment its page.
        case (.starting,.selected),(.recording,.recordingStarted),
             (.sealing,.finish),(.processing,.inputSealed),
             (.saving,.reconstructed): return
        default: throw ScrollStitchError.staleOperation
        }
    }
    /// Recovery repeats computation, but never guesses whether a Photos write succeeded.
    public mutating func recover(hasResult: Bool, hasUncertainPhotoWrite: Bool) {
        if phase.capturing { phase = .interrupted }
        else if phase == .processing || phase == .saving {
            phase = hasUncertainPhotoWrite ? .saveUncertain : (hasResult ? .saving : .processing)
        }
    }

    mutating func recover(from store: TaskStore) throws {
        guard phase.unfinished else { return }
        do {
            if phase.capturing {
                guard phase == .sealing, try store.hasSealedScrollInput(taskID: taskID) else {
                    phase = .interrupted
                    return
                }
            }
            phase = try recoveryPhase(in: store)
        } catch {
            // Isolate damaged output only after confirming the writer stopped.
            // A temporary read failure or a busy owner must leave recovery pending.
            switch error {
            case ResultExportError.unconfirmedWrite, ResultExportError.invalidResult,
                 ScrollStitchError.corruptData, ScrollStitchError.invalidDimensions, is DecodingError,
                 CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile:
                guard try store.hasStoppedCapture() else { throw error }
                if phase == .saving || (error as? ResultExportError) == .unconfirmedWrite {
                    phase = .saveUncertain
                } else {
                    try apply(.failed("截图记录不完整，现有素材已保留。可以重新开始截图。"))
                }
            default: throw error
            }
        }
    }

    private func recoveryPhase(in store: TaskStore) throws -> ScrollPhase {
        let lease = try store.acquireShareLease(taskID: taskID)
        defer { withExtendedLifetime(lease) {} }
        let records: [PhotoSaveRecord]
        do { records = try store.capturePhotoRecords(taskID: taskID) }
        catch ScrollStitchError.corruptData { throw ResultExportError.unconfirmedWrite }
        guard !records.contains(where: { $0.phase == .writing }) else { throw ResultExportError.unconfirmedWrite }

        let saved = Set(records.filter { $0.phase == .saved }.map(\.resultID))
        guard let set = try store.captureResultSet(taskID: taskID, selectionFingerprint: selectionFingerprint),
              set.readyForPhotoSave else {
            guard saved.isEmpty, phase != .saving else { throw ResultExportError.unconfirmedWrite }
            return .processing
        }
        // Only these exact pages can be skipped safely by PhotoExportController.
        guard saved.isSubset(of: set.pages.map(\.result.id)) else { throw ResultExportError.unconfirmedWrite }
        return .saving
    }

    func retrying(in store: TaskStore) throws -> ScrollSession? {
        guard [.permissionRequired, .failed, .interrupted].contains(phase) else {
            throw ScrollStitchError.staleOperation
        }
        let next = try recoveryPhase(in: store)
        guard try next == .saving || store.hasSealedScrollInput(taskID: taskID) else { return nil }
        var retry = self
        retry.phase = next
        retry.message = nil
        return retry
    }
    func canDiscardFailedCapture(in store: TaskStore) throws -> Bool {
        guard phase == .failed || phase == .interrupted, savedPages == 0,
              try !store.captureSnapshot(taskID: taskID, verifyFiles: false).frames.isEmpty else { return false }
        return try store.capturePhotoRecords(taskID: taskID).allSatisfy { $0.phase == .failed }
    }
    public func validate() throws {
        guard version == 1 else { throw ScrollStitchError.unsupportedSchema }
        guard page >= 0, page < 512, savedPages >= 0 else { throw ScrollStitchError.corruptData }
    }
}

/// Each session owns a TaskStore. Only confirmed saves release media automatically.
/// The main app is the sole command executor; the extension only reads snapshots.
public final class ScrollLibrary: @unchecked Sendable {
    public let root: URL
    public init(root: URL) throws {
        self.root=root
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        try TaskStore.protect(root)
    }
    public func store(for id: UUID) throws -> TaskStore {
        try TaskStore(root:root.appendingPathComponent(id.uuidString))
    }
    func discardSavedMedia(for session: ScrollSession) throws {
        guard session.phase == .saved else { return }
        try store(for: session.id).discardSavedCaptureMedia(taskID: session.taskID,
            selectionFingerprint: session.selectionFingerprint, savedPages: session.savedPages)
    }
    /// Only after explicit confirmation. Recheck the disk state and all photo
    /// records while neither a capture nor a Photos writer can own the task.
    func discardFailedCapture(_ work: ScrollSession) throws {
        let path = try AssetPath(work.id.uuidString + "/scroll-session.json").resolved(in: root)
        guard FileManager.default.fileExists(atPath: path.path) else { throw ScrollStitchError.wrongTask }
        let store = try store(for: work.id)
        let owners = try store.acquireDiagnosticLease()
        try withExtendedLifetime(owners) {
            let current = try JSONDecoder().decode(ScrollSession.self, from: Data(contentsOf: path))
            try current.validate()
            guard current == work, try current.canDiscardFailedCapture(in: store) else {
                throw ScrollStitchError.staleOperation
            }
            let tasks = try AssetPath("tasks").resolved(in: store.root)
            guard try FileManager.default.contentsOfDirectory(atPath: tasks.path) == [work.taskID.uuidString] else {
                throw ScrollStitchError.wrongTask
            }
            try FileManager.default.removeItem(at: store.root)
        }
    }
    public func sessions() throws -> [ScrollSession] {
        let files=try FileManager.default.contentsOfDirectory(at:root,includingPropertiesForKeys:[.isSymbolicLinkKey])
        var values=[ScrollSession]()
        for file in files where UUID(uuidString:file.lastPathComponent) != nil {
            guard (try file.resourceValues(forKeys:[.isSymbolicLinkKey])).isSymbolicLink != true else {
                throw ScrollStitchError.invalidPath
            }
            let path=file.appendingPathComponent("scroll-session.json")
            guard FileManager.default.fileExists(atPath:path.path) else { continue }
            let bytes = try Data(contentsOf: path)
            do {
                let value = try JSONDecoder().decode(ScrollSession.self, from: bytes)
                try value.validate()
                guard value.id.uuidString == file.lastPathComponent else { throw ScrollStitchError.corruptData }
                values.append(value)
            } catch let error {
                // Isolate damaged metadata only when the independent capture
                // snapshot and owner lock prove this capture has stopped.
                guard (error is DecodingError || (error as? ScrollStitchError) == .corruptData ||
                       (error as? ScrollStitchError) == .unsupportedSchema),
                      let id = UUID(uuidString: file.lastPathComponent),
                      (try? store(for: id).hasStoppedCapture()) == true else { throw error }
            }
        }
        return values.sorted {$0.createdAt>$1.createdAt}
    }
    public func save(_ session: ScrollSession) throws {
        try session.validate()
        let directory=root.appendingPathComponent(session.id.uuidString)
        guard FileManager.default.fileExists(atPath:directory.path) else { throw ScrollStitchError.wrongTask }
        let file=directory.appendingPathComponent("scroll-session.json")
        let encoder=JSONEncoder(); encoder.outputFormatting=[.sortedKeys]
        try encoder.encode(session).write(to:file,options:.atomic)
        try TaskStore.protect(file)
        let handle=try FileHandle(forWritingTo:file)
        defer {try? handle.close()}
        try handle.synchronize()
    }
    public func begin(axis: ScrollAxis) throws -> (ScrollSession,TaskStore,FileLease) {
        guard !(try sessions()).contains(where:{$0.phase.unfinished}) else {
            throw ScrollStitchError.captureActive
        }
        let id=UUID(),store=try store(for:id)
        let (manifest,lease)=try store.beginCapture()
        let session=ScrollSession(id:id,taskID:manifest.taskID,axis:axis)
        try save(session)
        return (session,store,lease)
    }
}
