import XCTest
@testable import ScrollStitchCore

final class AppGroupStorageTests: XCTestCase {
    func testAppGroupUsesLibraryAndPreservesFilesOutsideWorkspace() throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let unrelated = root.appendingPathComponent("ScrollStitch")
        try FileManager.default.createDirectory(at: unrelated, withIntermediateDirectories: true)
        let marker = unrelated.appendingPathComponent("keep")
        let bytes = Data("preserve".utf8)
        try bytes.write(to: marker)
        let store = try TaskStore.inAppGroup(root)
        let task = try store.createCollage()
        let reopened = try TaskStore.inAppGroup(root)
        XCTAssertEqual(try reopened.current()?.taskID, task.taskID)
        XCTAssertEqual(reopened.root, root.appendingPathComponent("Library/ScrollStitch"))
        XCTAssertEqual(try Data(contentsOf: marker), bytes)
    }
}
