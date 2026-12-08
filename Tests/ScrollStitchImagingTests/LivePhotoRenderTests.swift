@preconcurrency import AVFoundation
import CoreGraphics
import ImageIO
import XCTest
import ScrollStitchCore
@testable import ScrollStitchImaging

@MainActor
final class LivePhotoRenderTests: XCTestCase {
    private nonisolated static let imageSize = try! PixelSize(width: 96, height: 64)

    private nonisolated static func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> CGColor {
        CGColor(srgbRed: r, green: g, blue: b, alpha: 1)
    }

    private nonisolated static func addPhoto(_ color: CGColor, to store: TaskStore, taskID: UUID) throws -> SourceAsset {
        let image = store.root.appendingPathComponent(UUID().uuidString + ".png")
        let context = try XCTUnwrap(CGContext(data: nil, width: imageSize.width, height: imageSize.height,
            bitsPerComponent: 8, bytesPerRow: imageSize.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(color)
        context.fill(CGRect(x: 0, y: 0, width: imageSize.width, height: imageSize.height))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(image as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return try ImageImporter.ingest(image, store: store, taskID: taskID)
    }

    private nonisolated static func addLivePhoto(to store: TaskStore, taskID: UUID, alternate: Bool) async throws -> SourceAsset {
        let still = try addPhoto(alternate ? color(0.07, 0.2, 0.85) : color(0.87, 0.06, 0.12), to: store, taskID: taskID)
        let url = try store.taskDirectory(taskID).appendingPathComponent("temporary/" + UUID().uuidString + ".mov")
        try await LivePhotoCodec.writeMovie(to: url, size: imageSize, identifier: UUID().uuidString, cancelled: { false }) { index, ctx in
            let later = index >= LivePhotoCodec.keyFrame
            let fill = alternate
                ? (later ? self.color(0.09, 0.76, 0.62) : self.color(0.07, 0.2, 0.85))
                : (later ? self.color(0.15, 0.14, 0.88) : self.color(0.87, 0.06, 0.12))
            ctx.setFillColor(fill)
            ctx.fill(CGRect(x: 0, y: 0, width: self.imageSize.width, height: self.imageSize.height))
            if !alternate {
                ctx.setFillColor(self.color(0.9, 0.9, 0.1))
                ctx.fill(CGRect(x: 0, y: 0, width: 32, height: self.imageSize.height))
            }
        }
        return try store.importLivePhotoVideo(from: url, for: still, taskID: taskID)
    }

    private func rgb(_ image: CGImage, x: Int, y: Int) throws -> [UInt8] {
        let pixel = try XCTUnwrap(image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)))
        var bytes: [UInt8] = [0, 0, 0, 0]
        try bytes.withUnsafeMutableBytes { data in
            let context = try XCTUnwrap(CGContext(data: data.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                bytesPerRow: 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
            context.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        return Array(bytes.prefix(3))
    }

    private func verifyPixel(_ image: CGImage, x: Int = 30, y: Int, expected: [Int],
                             file: StaticString = #filePath, line: UInt = #line) throws {
        for (actual, expected) in zip(try rgb(image, x: x, y: y), expected) {
            XCTAssertLessThanOrEqual(abs(Int(actual) - expected), 22, "channel \(actual) expected \(expected) at \(x),\(y)", file: file, line: line)
        }
    }

    func testTwoLiveTilesMoveTogetherWithPersistedOrderCropSpacingAndStaticTile() async throws {
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try TaskStore(root: directory)
        let task = try store.createCollage()
        let first = try await Self.addLivePhoto(to: store, taskID: task.taskID, alternate: false)
        let still = try Self.addPhoto(Self.color(0.11, 0.79, 0.28), to: store, taskID: task.taskID)
        let last = try await Self.addLivePhoto(to: store, taskID: task.taskID, alternate: true)

        var edit = try store.commitEdit(EditSnapshot(taskID: task.taskID, assets: [first, still, last]), expectedRevision: 0)
        edit = try store.applyEdit(taskID: task.taskID, expectedRevision: edit.revision, command: .remove(edit.imports[0].id))
        _ = try store.reconcileEdit(taskID: task.taskID)
        edit = try store.undoEdit(taskID: task.taskID, expectedRevision: edit.revision)
        edit = try store.applyEdit(taskID: task.taskID, expectedRevision: edit.revision, command: .reorder(edit.imports.map(\.id).reversed()))
        edit = try store.applyEdit(taskID: task.taskID, expectedRevision: edit.revision,
                                   command: .crop(first.id, CropRect(x: 32, width: 64, height: 64)))
        edit = try store.applyEdit(taskID: task.taskID, expectedRevision: edit.revision,
                                   command: .options(spacing: 8, background: .black, width: nil))
        let reopened = try TaskStore(root: directory)
        let recovered = try reopened.reconcileEdit(taskID: task.taskID)
        XCTAssertEqual(recovered.assets, [last, still, first])
        guard case .ready(let plan) = try LayoutEngine.propose(taskID: edit.taskID, revision: recovered.revision,
            inputs: LayoutEngine.inputs(for: recovered), spacingPx: recovered.spacingPx, background: recovered.background) else {
            return XCTFail("The fixture should fit in the unscaled collage.")
        }
        let artifact = try await LivePhotoRenderer.render(plan, store: reopened)
        let movie = try XCTUnwrap(artifact.livePhotoVideo)
        let asset = AVURLAsset(url: try reopened.verifiedMovieURL(movie, taskID: task.taskID))
        let audio = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertTrue(audio.isEmpty)
        let marker = try await LivePhotoCodec.stillImageTime(in: asset)
        XCTAssertEqual(marker, LivePhotoCodec.time(for: LivePhotoCodec.keyFrame))
        let metadata = try await asset.load(.metadata)
        let identifier = try XCTUnwrap(AVMetadataItem.metadataItems(from: metadata,
            filteredByIdentifier: .quickTimeMetadataContentIdentifier).first)
        let value = try await identifier.load(.stringValue)
        let coverSource = try XCTUnwrap(CGImageSourceCreateWithURL(artifact.url as CFURL, nil))
        let coverProps = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(coverSource, 0, nil) as? [CFString: Any])
        XCTAssertEqual((coverProps[kCGImagePropertyMakerAppleDictionary] as? [String: Any])?["17"] as? String, value)
        XCTAssertNotNil(value)

        let frames = AVAssetImageGenerator(asset: asset)
        frames.requestedTimeToleranceBefore = .zero
        frames.requestedTimeToleranceAfter = .zero
        let early = try await frames.image(at: LivePhotoCodec.time(for: 12)).image
        let late = try await frames.image(at: LivePhotoCodec.time(for: 60)).image
        let key = try await frames.image(at: LivePhotoCodec.time(for: 36)).image
        let cover = try XCTUnwrap(CGImageSourceCreateImageAtIndex(coverSource, 0, nil))
        XCTAssertEqual(early.width, artifact.size.width)
        XCTAssertEqual(early.height, artifact.size.height)
        try verifyPixel(early, y: 20, expected: [18, 51, 217])
        try verifyPixel(late, y: 20, expected: [23, 194, 158])
        for frame in [early, late, key, cover] {
            try verifyPixel(frame, y: 47, expected: [0, 0, 0])
            try verifyPixel(frame, y: 70, expected: [28, 201, 71])
        }
        // x=3 falls within the excluded yellow stripe without the persisted crop.
        try verifyPixel(early, x: 3, y: 130, expected: [222, 15, 31])
        try verifyPixel(late, x: 3, y: 130, expected: [38, 36, 224])
        try verifyPixel(key, x: 3, y: 130, expected: [222, 15, 31])
        try verifyPixel(cover, x: 3, y: 130, expected: [222, 15, 31])

        let staticArtifact = try ImageRenderer.render(plan, store: reopened, format: .png)
        XCTAssertNil(staticArtifact.livePhotoVideo)
        XCTAssertEqual(staticArtifact.size, plan.size)
    }
}
