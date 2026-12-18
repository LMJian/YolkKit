import XCTest
import CoreGraphics
import ImageIO
@testable import ScrollStitchCore

private actor BatchPhotoWriter:PhotoLibraryWriting {
    var writes=0
    func authorization() async -> PhotoAuthorization {.authorized}
    func requestAddOnly() async -> PhotoAuthorization {.authorized}
    func write(fileURL:URL, pairedVideoURL: URL?) async throws {writes+=1}
    func count() -> Int {writes}
}
final class CaptureResultSetTests:XCTestCase {
    private func temporaryRoot() -> URL {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }
    private func fixture() throws -> (TaskStore,CaptureResultSet) {
        let store=try TaskStore(root:temporaryRoot())
        let (task,owner)=try store.beginCapture()
        try store.finishCapture(taskID:task.taskID,owner:owner,reason:.userStopped)
        return (store, try makeResultSet(store: store, taskID: task.taskID, selection: String(repeating: "a", count: 64)))
    }
    private func makeResultSet(store: TaskStore, taskID: UUID, selection: String) throws -> CaptureResultSet {
        let capture=try store.captureSnapshot(taskID:taskID,verifyFiles:false)
        let identity=String(repeating:"a",count:64),recipe=String(repeating:"b",count:64)
        var pages=[CaptureResultPage]()
        for index in 0..<2 {
            let url=try store.taskDirectory(taskID).appendingPathComponent("exports/page-\(index).png")
            let context=try XCTUnwrap(CGContext(data:nil,width:20,height:30,bitsPerComponent:8,bytesPerRow:80,
                space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue))
            context.setFillColor(CGColor(red:CGFloat(index),green:0.3,blue:0.6,alpha:1));context.fill(CGRect(x:0,y:0,width:20,height:30))
            let writer=try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL,"public.png" as CFString,1,nil))
            CGImageDestinationAddImage(writer,try XCTUnwrap(context.makeImage()),nil);XCTAssertTrue(CGImageDestinationFinalize(writer))
            let data=try Data(contentsOf:url)
            let result=try ResultManifest(taskID:taskID,revision:capture.sequence,
                selectionFingerprint:TaskStore.digest(data:Data("page-\(index)".utf8)),path:AssetPath("exports/page-\(index).png"),
                format:"png",size:PixelSize(width:20,height:30),sizeBytes:data.count,sha256:TaskStore.digest(data:data))
            pages.append(CaptureResultPage(sourceIdentity:identity,recipe:recipe,document:0,page:index,result:result))
        }
        return CaptureResultSet(taskID:taskID,revision:capture.sequence,sourceIdentity:identity,recipe:recipe,
            selectionFingerprint:selection,status:.complete,pages:pages,gaps:[])
    }
    private func scrollFixture() throws -> (ScrollLibrary, ScrollSession, TaskStore, CaptureResultSet) {
        let library = try ScrollLibrary(root: temporaryRoot())
        let (initial, store, owner) = try library.begin(axis: .vertical)
        var session = initial
        try store.finishCapture(taskID: session.taskID, owner: owner, reason: .userStopped)
        for event: ScrollEvent in [.selected, .recordingStarted, .finish, .inputSealed, .reconstructed] {
            try session.apply(event)
        }
        try library.save(session)
        let set = try makeResultSet(store: store, taskID: session.taskID, selection: session.selectionFingerprint)
        try store.publishCaptureResultSet(set)
        let directory = try store.taskDirectory(session.taskID)
        let output = try set.pages[0].result.path.resolved(in: directory)
        try FileManager.default.copyItem(at: output, to: directory.appendingPathComponent("assets/sample-frame.png"))
        return (library, session, store, set)
    }
    func testFailedPhotoSaveCanRetryUsingTheVerifiedResultWithMissingFrameIndex() throws {
        let (_, initial, store, _) = try scrollFixture()
        var session = initial
        try session.apply(.failed("Photos save failed"))

        XCTAssertFalse(try store.hasSealedScrollInput(taskID: session.taskID))
        XCTAssertEqual(try session.retrying(in: store)?.phase, .saving)

        var uncertain = initial
        try uncertain.apply(.uncertainSave)
        XCTAssertThrowsError(try uncertain.retrying(in: store)) {
            XCTAssertEqual($0 as? ScrollStitchError, .staleOperation)
        }
    }

    func testProcessingRecoveryUsesVerifiedOutputAndPreservesConfirmedPages() throws {
        let (_, initial, store, set) = try scrollFixture()
        var session = ScrollSession(id: initial.id, taskID: initial.taskID, axis: initial.axis)
        for event: ScrollEvent in [.selected, .recordingStarted, .finish, .inputSealed] {
            try session.apply(event)
        }
        try session.recover(from: store)
        XCTAssertEqual(session.phase, .saving)
        do {
            let access = try store.openResult(taskID: session.taskID, resultID: set.pages[0].result.id)
            let intent = try store.beginPhotoSave(access)
            try store.finishPhotoSave(access, operationID: intent.operationID, success: true)
        }
        try session.recover(from: store)
        XCTAssertEqual(session.phase, .saving)
        try session.apply(.permissionDenied)
        XCTAssertEqual(try session.retrying(in: store)?.phase, .saving)
    }

    func testRecoveryNeverReplaysUnknownWriteOrOrphanedSuccess() throws {
        for saved in [false, true] {
            let (library, initial, store, set) = try scrollFixture()
            let directory = try store.taskDirectory(initial.taskID)
            let ledger = directory.appendingPathComponent("photo-save-v1.json")
            var session = initial
            do {
                let access = try store.openResult(taskID: initial.taskID, resultID: set.pages[0].result.id)
                let intent = try store.beginPhotoSave(access)
                if saved { try store.finishPhotoSave(access, operationID: intent.operationID, success: true) }
                XCTAssertThrowsError(try session.recover(from: store)) {
                    XCTAssertEqual($0 as? ScrollStitchError, .resourceBusy)
                }
                XCTAssertEqual(session, initial)
                withExtendedLifetime(access) {}
            }
            let bytes = try Data(contentsOf: ledger)
            try session.recover(from: store)
            XCTAssertEqual(session.phase, saved ? .saving : .saveUncertain)
            let otherPage = CaptureResultPage(sourceIdentity: set.sourceIdentity, recipe: set.recipe,
                document: 0, page: 0, result: set.pages[1].result)
            try store.publishCaptureResultSet(CaptureResultSet(taskID: set.taskID, revision: set.revision,
                sourceIdentity: set.sourceIdentity, recipe: set.recipe, selectionFingerprint: set.selectionFingerprint,
                status: .complete, pages: [otherPage], gaps: []))
            session = initial
            try session.recover(from: store)
            XCTAssertEqual(session.phase, .saveUncertain)
            try FileManager.default.removeItem(at: directory.appendingPathComponent("result-set-v2.json"))
            session = initial
            try session.recover(from: store)
            XCTAssertEqual(session.phase, .saveUncertain)
            var failed = initial
            try failed.apply(.failed("interrupted"))
            XCTAssertThrowsError(try failed.retrying(in: store)) {
                XCTAssertEqual($0 as? ResultExportError, .unconfirmedWrite)
            }
            try library.save(session)
            XCTAssertNoThrow(try library.begin(axis: .vertical))
            XCTAssertEqual(try Data(contentsOf: ledger), bytes)
        }
    }

    func testUnreadablePhotoLedgerLeavesRecoveryPending() throws {
        let (_, initial, store, _) = try scrollFixture()
        let ledger = try store.taskDirectory(initial.taskID).appendingPathComponent("photo-save-v1.json")
        // Reading a directory fails at the I/O layer, before JSON decoding.
        try FileManager.default.createDirectory(at: ledger, withIntermediateDirectories: false)
        var session = initial
        XCTAssertThrowsError(try session.recover(from: store))
        XCTAssertEqual(session, initial)
    }

    func testDamagedExportOrLedgerCannotBlockTheNextCapture() throws {
        for name in ["result-set-v2.json", "exports/page-0.png", "photo-save-v1.json"] {
            let (library, initial, store, _) = try scrollFixture()
            let directory = try store.taskDirectory(initial.taskID)
            let file = directory.appendingPathComponent(name)
            let damaged = Data("broken".utf8)
            try damaged.write(to: file)
            var session = initial
            try session.recover(from: store)
            XCTAssertEqual(session.phase, .saveUncertain)
            try library.save(session)
            XCTAssertNoThrow(try library.begin(axis: .horizontal))
            XCTAssertEqual(try Data(contentsOf: file), damaged)
            XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("assets/sample-frame.png").path))
        }
    }

    @MainActor func testSavedCaptureReleasesFilesAndPreservesPhotoLedger() async throws {
        let (library, initial, store, set) = try scrollFixture()
        var session = initial
        let writer = BatchPhotoWriter()
        let controller = PhotoExportController(writer: writer)
        let count = await controller.saveAll(store: store, results: set.pages.map(\.result))
        XCTAssertEqual(count, 2)
        try library.discardSavedMedia(for: session)
        XCTAssertEqual(try store.captureResultSet(taskID: session.taskID, selectionFingerprint: session.selectionFingerprint), set)

        try session.apply(.photosSaved(count))
        try library.save(session)
        let restoredLibrary = try ScrollLibrary(root: library.root)
        let restored = try XCTUnwrap(try restoredLibrary.sessions().first)
        let directory = try store.taskDirectory(session.taskID)
        let ledgerURL = directory.appendingPathComponent("photo-save-v1.json")
        let ledger = try Data(contentsOf: ledgerURL)

        do {
            let access = try store.openResult(taskID: session.taskID, resultID: set.pages[0].result.id)
            XCTAssertThrowsError(try restoredLibrary.discardSavedMedia(for: restored)) {
                XCTAssertEqual($0 as? ScrollStitchError, .resourceBusy)
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: access.url.path))
        }
        try restoredLibrary.discardSavedMedia(for: restored)
        XCTAssertNil(try store.captureResultSet(taskID: session.taskID, selectionFingerprint: session.selectionFingerprint))
        for name in ["assets", "exports", "temporary"] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path))
        }
        XCTAssertEqual(try Data(contentsOf: ledgerURL), ledger)
        XCTAssertEqual(try restoredLibrary.sessions(), [restored])

        // A restart after publication was retired can still remove leftover media.
        let remainder = directory.appendingPathComponent("temporary")
        try FileManager.default.createDirectory(at: remainder, withIntermediateDirectories: false)
        try Data([1]).write(to: remainder.appendingPathComponent("remaining-frame.jpeg"))
        try restoredLibrary.discardSavedMedia(for: restored)
        XCTAssertFalse(FileManager.default.fileExists(atPath: remainder.path))
        XCTAssertEqual(try Data(contentsOf: ledgerURL), ledger)
    }
    func testIncompletePhotoLedgerDoesNotReleaseCaptureMedia() throws {
        let (library, initial, store, set) = try scrollFixture()
        var session = initial
        // Even an older session marked as saved needs a successful record for every page.
        try session.apply(.photosSaved(2))
        try library.save(session)
        let directory = try store.taskDirectory(session.taskID)
        let ledgerURL = directory.appendingPathComponent("photo-save-v1.json")
        do {
            let access = try store.openResult(taskID: session.taskID, resultID: set.pages[0].result.id)
            let intent = try store.beginPhotoSave(access)
            try store.finishPhotoSave(access, operationID: intent.operationID, success: true)
        }
        try library.discardSavedMedia(for: session)
        XCTAssertEqual(try store.captureResultSet(taskID: session.taskID, selectionFingerprint: session.selectionFingerprint), set)
        do {
            let access = try store.openResult(taskID: session.taskID, resultID: set.pages[1].result.id)
            let intent = try store.beginPhotoSave(access)
            try store.finishPhotoSave(access, operationID: intent.operationID, success: false)
        }
        try library.discardSavedMedia(for: session)
        XCTAssertEqual(try store.captureResultSet(taskID: session.taskID, selectionFingerprint: session.selectionFingerprint), set)
        do {
            let access = try store.openResult(taskID: session.taskID, resultID: set.pages[1].result.id)
            _ = try store.beginPhotoSave(access)
        }
        let ledger = try Data(contentsOf: ledgerURL)
        try library.discardSavedMedia(for: session)
        XCTAssertEqual(try store.captureResultSet(taskID: session.taskID, selectionFingerprint: session.selectionFingerprint), set)
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("assets/sample-frame.png").path))
        XCTAssertEqual(try Data(contentsOf: ledgerURL), ledger)
    }
    func testEveryPageRestoresAndHasIndependentPhotoIntent() throws {
        let (store,set)=try fixture();try store.publishCaptureResultSet(set)
        XCTAssertEqual(try store.captureResultSet(taskID:set.taskID,selectionFingerprint:set.selectionFingerprint),set)
        XCTAssertEqual(try store.currentResult(taskID:set.taskID,selectionFingerprint:set.selectionFingerprint),set.pages[0].result)
        let access=try store.openResults(taskID:set.taskID,resultIDs:set.pages.map{$0.result.id})
        let first=access[0],second=access[1]
        let intent=try store.beginPhotoSave(first)
        XCTAssertThrowsError(try store.beginPhotoSave(first))
        XCTAssertNil(try store.photoSaveRecord(second))
        try store.finishPhotoSave(first,operationID:intent.operationID,success:true)
        XCTAssertEqual(try store.photoSaveRecord(first)?.phase,.saved)
        XCTAssertNotEqual(try store.beginPhotoSave(second).operationID,intent.operationID)
        XCTAssertFalse(try store.cleanup(taskID:set.taskID,explicit:true))
        XCTAssertTrue(FileManager.default.fileExists(atPath:second.url.path))
    }
    func testPublishFailureLeavesPriorCompleteSetReadable() throws {
        let (store,set)=try fixture();try store.publishCaptureResultSet(set)
        let bad=CaptureResultSet(taskID:set.taskID,revision:set.revision+1,sourceIdentity:set.sourceIdentity,
            recipe:set.recipe,selectionFingerprint:set.selectionFingerprint,status:.complete,pages:set.pages,gaps:[])
        XCTAssertThrowsError(try store.publishCaptureResultSet(bad))
        XCTAssertEqual(try store.captureResultSet(taskID:set.taskID,selectionFingerprint:set.selectionFingerprint),set)
        for page in set.pages { XCTAssertNoThrow(try store.openResult(taskID:set.taskID,resultID:page.result.id)) }
    }
    @MainActor func testBatchResumeSkipsSuccessfulPagesAndStopsAtUnknownWrite() async throws {
        let (store,set)=try fixture();try store.publishCaptureResultSet(set)
        do {
            let access=try store.openResult(taskID:set.taskID,resultID:set.pages[0].result.id)
            let intent=try store.beginPhotoSave(access)
            try store.finishPhotoSave(access,operationID:intent.operationID,success:true)
        }
        do {
            let access=try store.openResult(taskID:set.taskID,resultID:set.pages[1].result.id)
            _=try store.beginPhotoSave(access)
        }
        let writer=BatchPhotoWriter(),controller=PhotoExportController(writer:writer)
        let saved=await controller.saveAll(store:store,results:set.pages.map(\.result))
        XCTAssertEqual(saved,1);XCTAssertEqual(controller.state,.unknown)
        let writes=await writer.count();XCTAssertEqual(writes,0)
        XCTAssertFalse(controller.inFlight)
    }
    @MainActor func testCancelledBatchPreservesSavedPageAndContinuesRemainingOnce() async throws {
        let (store,set)=try fixture();try store.publishCaptureResultSet(set)
        let writer=BatchPhotoWriter(),controller=PhotoExportController(writer:writer)
        var done=0
        let saved=await controller.saveAll(store:store,results:set.pages.map(\.result),cancelled:{done==1},progress:{current,_ in done=current})
        XCTAssertEqual(saved,1)
        let completed=await controller.saveAll(store:store,results:set.pages.map(\.result))
        XCTAssertEqual(completed,2)
        let writes=await writer.count();XCTAssertEqual(writes,2)
    }
    func testDisconnectedDocumentsCannotBeLabeledComplete() throws {
        let (_,set)=try fixture()
        let second=CaptureResultPage(sourceIdentity:set.sourceIdentity,recipe:set.recipe,document:1,page:0,result:set.pages[1].result)
        let invalid=CaptureResultSet(taskID:set.taskID,revision:set.revision,sourceIdentity:set.sourceIdentity,recipe:set.recipe,
            selectionFingerprint:set.selectionFingerprint,status:.complete,pages:[set.pages[0],second],gaps:[])
        XCTAssertThrowsError(try invalid.validate())
        let partial=CaptureResultSet(taskID:set.taskID,revision:set.revision,sourceIdentity:set.sourceIdentity,recipe:set.recipe,
            selectionFingerprint:set.selectionFingerprint,status:.recoverableFailure,pages:[set.pages[0],second],gaps:["未连接"])
        XCTAssertNoThrow(try partial.validate())
        XCTAssertFalse(partial.readyForPhotoSave)
    }
}
