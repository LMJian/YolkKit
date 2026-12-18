import Foundation
#if SWIFT_PACKAGE
import ScrollStitchCore
#endif

enum ScrollFrameStorage {
    static func outputsDirectory(in root: URL) throws -> URL {
        let value = root.appendingPathComponent("Outputs", isDirectory: true)
        try FileManager.default.createDirectory(at: value, withIntermediateDirectories: true)
        return value
    }
}

/// Confined to the native stream's serial sample queue. Commit first, then
/// offer derived analysis to a bounded queue. A full cache queue loses no input.
public final class ScrollFrameArchive: @unchecked Sendable {
    private let store: TaskStore
    private let taskID: UUID
    private let owner: FileLease
    private let directory: URL
    private let preprocessor = FramePreprocessor()
    private var input: ScrollFrameInput
    private var lastFrame: FrameRecord?
    // Keep at most one unencoded buffer between regular samples. Dropping a
    // superseded buffer must not trigger a JPEG conversion or a disk write.
    private var pending: (pts: Double, orientation: UInt32, encode: () throws -> (Data, PixelSize))?
    private var bytes = 0
    private var sealed = false
    private var frameWriteFailed = false
    public private(set) var paused = false
    public private(set) var frameCount = 0
    public var page: Int { max(0, input.segmentStarts.count - 1) }

    public init(store: TaskStore, taskID: UUID, owner: FileLease,
                options: ScrollCaptureOptions, topCropRatio: Double) throws {
        self.store = store; self.taskID = taskID; self.owner = owner
        directory = try store.taskDirectory(taskID)
        input = try ScrollFrameInput(options: options, topCropRatio: topCropRatio)
        try captureWriteJSON(input, to: directory.appendingPathComponent("scroll-frames.json"))
    }

    @discardableResult
    public func append(jpeg: Data, size: PixelSize, pts: Double, videoOrientation: UInt32 = 1,
                       hostForeground: Bool = false) throws -> Bool {
        try append(pts: pts, videoOrientation: videoOrientation, hostForeground: hostForeground) { (jpeg, size) }
    }

    @discardableResult
    func append(pts: Double, videoOrientation: UInt32, hostForeground: Bool,
                encode: @escaping () throws -> (Data, PixelSize)) throws -> Bool {
        guard !sealed, !paused, !hostForeground, pts.isFinite, pts >= 0,
              pts > (pending?.pts ?? lastFrame?.monotonicPTS ?? -1) else { return false }
        if let lastFrame, pts - lastFrame.monotonicPTS < 0.25 {
            pending = (pts, videoOrientation, encode)
            return false
        }
        pending = nil
        let (jpeg, size) = try encode()
        try write(jpeg, size: size, pts: pts, orientation: videoOrientation)
        return true
    }

    private func flushPending() throws {
        guard let pending else { return }
        self.pending = nil
        let (jpeg, size) = try pending.encode()
        if let lastFrame, lastFrame.orientation == Int(pending.orientation),
           lastFrame.asset.sha256 == TaskStore.digest(data: jpeg) { return }
        try write(jpeg, size: size, pts: pending.pts, orientation: pending.orientation)
    }

    private func write(_ jpeg: Data, size: PixelSize, pts: Double, orientation: UInt32) throws {
        guard bytes + jpeg.count <= CaptureStorageBudget.materialBudget else { throw ScrollStitchError.budgetExceeded }
        if frameCount % 16 == 0 {
            let available = try directory.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity
            if let available, available < jpeg.count + 64 * 1024 * 1024 { throw ScrollStitchError.storageFailure }
        }
        // Pixels are already upright. Preserve the stream orientation only to
        // distinguish layout changes that keep the same pixel dimensions.
        let frame = try store.appendCapturedFrame(taskID: taskID, owner: owner, jpeg: jpeg, size: size,
                                                  pts: pts, orientation: Int(orientation))
        lastFrame = frame; frameCount += 1; bytes += jpeg.count
        preprocessor.enqueue(jpeg, for: try frame.asset.path.resolved(in: directory), options: input.options)
    }

    @discardableResult
    public func togglePage() throws -> Bool {
        guard !sealed else { throw ScrollStitchError.staleOperation }
        var next = input
        if paused {
            if frameCount > (next.segmentStarts.last ?? 0) { next.segmentStarts.append(frameCount) }
            lastFrame = nil
        } else { try flushPending() }
        try next.validate(frameCount: frameCount)
        try captureWriteJSON(next, to: directory.appendingPathComponent("scroll-frames.json"))
        input = next; paused.toggle()
        return paused
    }

    public func seal() { sealed = true }

    func sealAfterFrameWriteFailure() {
        frameWriteFailed = true
        seal()
    }

    public func finish(complete: Bool) throws {
        sealed = true
        var failure: Error?
        if complete && !frameWriteFailed {
            do { try flushPending() } catch { failure = error }
        }
        pending = nil
        input.complete = complete && !frameWriteFailed && failure == nil && frameCount > 0
        try input.validate(frameCount: frameCount)
        try captureWriteJSON(input, to: directory.appendingPathComponent("scroll-frames.json"))
        try store.finishCapture(taskID: taskID, owner: owner, reason: input.complete ? .userStopped : .unknown)
        if let failure { throw failure }
    }
}
