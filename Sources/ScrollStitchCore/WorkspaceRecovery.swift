import Foundation

public struct WorkspaceSnapshot: Sendable {
    public let manifest: TaskManifest?
    public let edit: EditSnapshot?
}

public enum WorkspaceRecovery {
    public static func read(_ store: TaskStore, now: Date = Date()) throws -> WorkspaceSnapshot {
        if let current = try store.current() {
            guard current.kind == .collage else { throw ScrollStitchError.wrongTask }
            _ = try store.cleanup(taskID: current.taskID, explicit: false, now: now)
        }
        guard let current = try store.current() else { return WorkspaceSnapshot(manifest: nil, edit: nil) }
        return try WorkspaceSnapshot(manifest: current, edit: store.reconcileEdit(taskID: current.taskID))
    }
}
