import XCTest
import CoreGraphics
import ImageIO
@testable import ScrollStitchCore

final class ScrollSessionTests:XCTestCase {
    func testPauseAndResumeKeepStreamStateAndCommittedPageCount() throws {
        var value=ScrollSession(taskID:UUID(),axis:.horizontal)
        try value.apply(.selected);try value.apply(.recordingStarted)
        try value.apply(.pagePaused(0));try value.apply(.pagePaused(0))
        XCTAssertEqual(value.phase,.paused)
        XCTAssertThrowsError(try value.apply(.pageResumed(2)))
        try value.apply(.pageResumed(0)) // No frames before this pause.
        XCTAssertEqual(value.phase,.recording);XCTAssertEqual(value.page,0)
        try value.apply(.pagePaused(0));try value.apply(.pageResumed(1))
        try value.apply(.pageResumed(1)) // Duplicate state delivery is harmless.
        XCTAssertEqual(value.page,1);XCTAssertEqual(value.phase,.recording)
        XCTAssertThrowsError(try value.apply(.pageResumed(2)))
        try value.apply(.finish)
        try value.apply(.finish)
        XCTAssertEqual(value.phase,.sealing)
    }
    func testFinishAutomaticallyAdvancesThroughProcessingAndPhotos() throws {
        var value=ScrollSession(taskID:UUID(),axis:.vertical)
        try value.apply(.selected);try value.apply(.recordingStarted);try value.apply(.finish)
        try value.apply(.inputSealed);try value.apply(.reconstructed)
        try value.apply(.photosSaved(2))
        XCTAssertEqual(value.phase,.saved);XCTAssertEqual(value.savedPages,2)
        XCTAssertFalse(value.phase.unfinished)
    }
    func testCrashDuringSaveNeverTurnsUnknownWriteIntoRetry() throws {
        var value=ScrollSession(taskID:UUID(),axis:.vertical)
        try value.apply(.selected);try value.apply(.recordingStarted);try value.apply(.finish)
        try value.apply(.inputSealed);try value.apply(.reconstructed)
        value.recover(hasResult:true,hasUncertainPhotoWrite:true)
        XCTAssertEqual(value.phase,.saveUncertain)
    }
    func testProcessingRecoveryDoesNotHaveOneShotViewFlag() throws {
        var value=ScrollSession(taskID:UUID(),axis:.vertical)
        try value.apply(.selected);try value.apply(.recordingStarted);try value.apply(.finish)
        try value.apply(.inputSealed)
        value.recover(hasResult:false,hasUncertainPhotoWrite:false)
        XCTAssertEqual(value.phase,.processing)
        value.recover(hasResult:true,hasUncertainPhotoWrite:false)
        XCTAssertEqual(value.phase,.saving)
    }
    func testNewWorkPreservesEarlierWorkAndRejectsConcurrentRecording() throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:root)}
        let library=try ScrollLibrary(root:root)
        var (first,store,owner)=try library.begin(axis:.vertical)
        XCTAssertThrowsError(try library.begin(axis:.horizontal))
        try store.finishCapture(taskID:first.taskID,owner:owner,reason:.unknown)
        try first.apply(.failed("test interruption"));try library.save(first)
        let original=try Data(contentsOf:store.taskDirectory(first.taskID).appendingPathComponent("capture.json"))
        let (second,_,secondOwner)=try library.begin(axis:.horizontal)
        XCTAssertNotEqual(first.id,second.id)
        XCTAssertEqual(try Data(contentsOf:store.taskDirectory(first.taskID).appendingPathComponent("capture.json")),original)
        XCTAssertEqual(try library.sessions().count,2)
        withExtendedLifetime([owner,secondOwner]) {}
    }
    private func pendingSeal(in library: ScrollLibrary) throws -> (ScrollSession, TaskStore, FileLease) {
        let (created, store, owner) = try library.begin(axis: .vertical)
        var session = created
        try session.apply(.selected)
        try session.apply(.recordingStarted)
        try session.apply(.finish)
        try library.save(session)

        let jpeg = try testJPEG()
        _ = try store.appendCapturedFrame(taskID: session.taskID, owner: owner, jpeg: jpeg,
            size: PixelSize(width: 20, height: 30), pts: 1)
        let path = try store.taskDirectory(session.taskID).appendingPathComponent("scroll-frames.json")
        var input = try ScrollFrameInput(options: .init(), topCropRatio: 0)
        input.complete = true
        try JSONEncoder().encode(input).write(to: path)
        return (session, store, owner)
    }
    func testRecoveryRequiresBothCompleteInputAndEndedSnapshot() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try ScrollLibrary(root: root)
        let (session, store, owner) = try pendingSeal(in: library)
        var halfSealed = try XCTUnwrap(library.sessions().first)
        try halfSealed.recover(from: store)
        XCTAssertEqual(halfSealed.phase, .interrupted)

        try store.finishCapture(taskID: session.taskID, owner: owner, reason: .userStopped)
        var sealed = try XCTUnwrap(library.sessions().first)
        try sealed.recover(from: store)
        XCTAssertEqual(sealed.phase, .processing)
        try sealed.recover(from: store)
        XCTAssertEqual(sealed.phase, .processing)
        withExtendedLifetime(owner) {}
    }
    func testSealedCaptureWithUnconfirmedPhotoWriteCannotBeRebuilt() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try ScrollLibrary(root: root)
        do {
            let (initial, store, owner) = try pendingSeal(in: library)
            var session = initial
            let directory = try store.taskDirectory(session.taskID)
            try store.finishCapture(taskID: session.taskID, owner: owner, reason: .userStopped)
            let page = String(repeating: "a", count: 64)
            let ledger = PhotoSaveLedger(records: [page: PhotoSaveRecord(resultID: page, phase: .writing)])
            try JSONEncoder().encode(ledger).write(to: directory.appendingPathComponent("photo-save-v1.json"))
            XCTAssertThrowsError(try session.recover(from: store)) {
                XCTAssertEqual($0 as? ScrollStitchError, .resourceBusy)
            }
            XCTAssertEqual(session.phase, .sealing)
            withExtendedLifetime(owner) {}
        }
        var session = try XCTUnwrap(library.sessions().first)
        try session.recover(from: library.store(for: session.id))
        XCTAssertEqual(session.phase, .saveUncertain)
    }

    func testDamagedHistoryRequiresEndedCaptureAndReleasedOwner() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try ScrollLibrary(root: root)
        func damageHistoricalRecord() throws -> (URL, Data) {
            let (session, store, owner) = try library.begin(axis: .vertical)
            let url = root.appendingPathComponent(session.id.uuidString).appendingPathComponent("scroll-session.json")
            let damaged = Data("{".utf8)
            try damaged.write(to: url)
            XCTAssertThrowsError(try library.begin(axis: .horizontal))
            try store.finishCapture(taskID: session.taskID, owner: owner, reason: .unknown)
            XCTAssertThrowsError(try library.begin(axis: .horizontal))
            withExtendedLifetime(owner) {}
            return (url, damaged)
        }
        let (url, damaged) = try damageHistoricalRecord()
        let (healthy, _, owner) = try library.begin(axis: .horizontal)
        XCTAssertEqual(try library.sessions().map(\.id), [healthy.id])
        XCTAssertEqual(try Data(contentsOf: url), damaged)
        withExtendedLifetime(owner) {}
    }

    private func testJPEG() throws -> Data {
        let canvas = try XCTUnwrap(CGContext(data: nil, width: 20, height: 30, bitsPerComponent: 8,
            bytesPerRow: 80, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        canvas.setFillColor(gray: 0.5, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: 20, height: 30))
        let bytes = NSMutableData()
        let writer = try XCTUnwrap(CGImageDestinationCreateWithData(bytes, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(writer, try XCTUnwrap(canvas.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(writer))
        return bytes as Data
    }

    func testUnknownCaptureSchemaSurvivesAutomaticCleanup() throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:root)}
        let store=try TaskStore(root:root),pair=try store.beginCapture(now:Date.distantPast)
        let path=try store.taskDirectory(pair.0.taskID).appendingPathComponent("capture.json")
        var json=try XCTUnwrap(JSONSerialization.jsonObject(with:Data(contentsOf:path)) as? [String:Any])
        json["schemaVersion"]=999
        let bytes=try JSONSerialization.data(withJSONObject:json);try bytes.write(to:path)
        XCTAssertThrowsError(try store.cleanup(taskID:pair.0.taskID,explicit:false,now:Date.distantFuture))
        XCTAssertEqual(try Data(contentsOf:path),bytes)
        XCTAssertNotNil(try store.current())
        withExtendedLifetime(pair.1) {}
    }
    func testRecordedWorkDoesNotExpireWithoutExplicitDeletion() throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:root)}
        let store=try TaskStore(root:root),pair=try store.beginCapture(now:Date.distantPast)
        try store.finishCapture(taskID:pair.0.taskID,owner:pair.1,reason:.userStopped)
        XCTAssertFalse(try store.cleanup(taskID:pair.0.taskID,explicit:false,now:Date.distantFuture))
        XCTAssertNotNil(try store.current())
    }

    func testDiscardOnlyConfirmedFailedOrInterruptedSessionAfterOwnersRelease() throws {
        for interrupted in [false, true] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let library = try ScrollLibrary(root: root)
            do {
                let (initial, store, owner) = try pendingSeal(in: library)
                var work = initial
                try store.finishCapture(taskID: work.taskID, owner: owner, reason: interrupted ? .unknown : .userStopped)
                try work.apply(interrupted ? .interrupted : .failed("缺少重叠画面"))
                try library.save(work)
                XCTAssertThrowsError(try library.discardFailedCapture(work))
                withExtendedLifetime(owner) {}
            }
            let work = try XCTUnwrap(library.sessions().first)
            let store = try library.store(for: work.id)
            XCTAssertEqual(try work.retrying(in: store) == nil, interrupted)
            XCTAssertTrue(try work.canDiscardFailedCapture(in: store))
            do {
                let reader = try store.acquireShareLease(taskID: work.taskID)
                XCTAssertThrowsError(try library.discardFailedCapture(work))
                withExtendedLifetime(reader) {}
            }
            XCTAssertEqual(try store.captureSnapshot(taskID: work.taskID).frames.count, 1)
            let (other, otherStore, lease) = try library.begin(axis: .horizontal)
            try library.discardFailedCapture(work)
            XCTAssertFalse(FileManager.default.fileExists(atPath: store.root.path))
            XCTAssertEqual(try library.sessions(), [other])
            XCTAssertEqual(try otherStore.captureSnapshot(taskID: other.taskID).phase, .capturing)
            try otherStore.finishCapture(taskID: other.taskID, owner: lease, reason: .unknown)
            var cancelled = other
            try cancelled.apply(.failed("已取消屏幕共享"))
            try library.save(cancelled)
            XCTAssertFalse(try cancelled.canDiscardFailedCapture(in: otherStore))
        }
    }

    func testDiscardRechecksSessionAndEntirePhotoLedgerAfterConfirmation() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try ScrollLibrary(root: root)
        do {
            let (initial, store, owner) = try pendingSeal(in: library)
            try store.finishCapture(taskID: initial.taskID, owner: owner, reason: .userStopped)
            var work = initial
            try work.apply(.failed("保存未完成"))
            try library.save(work)
        }
        let work = try XCTUnwrap(library.sessions().first)
        let store = try library.store(for: work.id)
        XCTAssertTrue(try work.canDiscardFailedCapture(in: store))
        let retry = try XCTUnwrap(work.retrying(in: store))
        try library.save(retry)
        XCTAssertThrowsError(try library.discardFailedCapture(work))
        XCTAssertFalse(try retry.canDiscardFailedCapture(in: store))
        try library.save(work)
        let ledger = try store.taskDirectory(work.taskID).appendingPathComponent("photo-save-v1.json")
        let id = String(repeating: "a", count: 64)
        let protected = try [PhotoSavePhase.writing, .saved].map { phase in
            try JSONEncoder().encode(PhotoSaveLedger(records: [id: PhotoSaveRecord(resultID: id, phase: phase)]))
        }
        for data in protected + [Data("{".utf8)] {
            try data.write(to: ledger)
            XCTAssertThrowsError(try library.discardFailedCapture(work))
            XCTAssertEqual(try Data(contentsOf: ledger), data)
            XCTAssertEqual(try store.captureSnapshot(taskID: work.taskID).frames.count, 1)
            XCTAssertEqual(try library.sessions(), [work])
        }
    }
}
