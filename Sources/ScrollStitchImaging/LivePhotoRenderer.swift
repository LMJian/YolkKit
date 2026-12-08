@preconcurrency import AVFoundation
import CoreGraphics
import Foundation
#if SWIFT_PACKAGE
import ScrollStitchCore
#endif

/// Encodes a single canvas. Each source video is aligned to its own key photo.
public enum LivePhotoRenderer {
    public static func render(_ plan: CompositionPlan, store: TaskStore,
                              cancelled: () -> Bool = { false },
                              progress: (Int, Int) -> Void = { _, _ in }) async throws -> ExportArtifact {
        try plan.validate()
        guard plan.items.contains(where: { $0.input.asset.livePhotoVideo != nil }) else {
            throw ScrollStitchError.invalidSelection
        }
        let lease = try store.acquireShareLease(taskID: plan.taskID)
        defer { withExtendedLifetime(lease) {} }
        try ImageRenderer.assertCurrent(plan, store: store)
        let canvas = try LivePhotoCanvas(plan: plan)

        var tiles: [LivePhotoTile] = []
        for item in plan.items {
            if cancelled() { throw ScrollStitchError.cancelled }
            let asset = item.input.asset
            let url = try store.assetURL(asset, taskID: plan.taskID)
            guard try ImageImporter.inspect(url).size == asset.size else {
                throw ScrollStitchError.corruptData
            }
            let rect = canvas.rect(for: item)
            let still = try ImageRenderer.croppedImage(url, size: asset.size, crop: item.input.crop,
                                                       outputWidth: Int(rect.width))
            let motion: LiveMotionSource?
            if let video = asset.livePhotoVideo {
                let videoURL = try store.verifiedMovieURL(video, taskID: plan.taskID)
                motion = try await LiveMotionSource.open(videoURL, imageSize: asset.size, crop: item.input.crop,
                                                        tileWidth: Int(rect.width))
            } else {
                motion = nil
            }
            tiles.append(LivePhotoTile(rect: rect, still: still, motion: motion))
        }

        let coverContext = try canvas.makeContext()
        canvas.fill(coverContext)
        for tile in tiles { coverContext.draw(tile.still, in: tile.rect) }
        guard let cover = coverContext.makeImage() else { throw ScrollStitchError.budgetExceeded }

        let directory = try store.taskDirectory(plan.taskID)
        let identifier = UUID().uuidString
        let staging = try AssetPath("temporary/live-" + identifier).resolved(in: directory)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: staging) }
        let stagedCover = staging.appendingPathComponent("cover.jpeg")
        let stagedMovie = staging.appendingPathComponent("motion.mov")
        try LivePhotoCodec.writeCover(cover, identifier: identifier, to: stagedCover)
        try await LivePhotoCodec.writeMovie(to: stagedMovie, size: canvas.size, identifier: identifier,
                                            cancelled: cancelled) { index, context in
            progress(index + 1, LivePhotoCodec.frameCount)
            if index == LivePhotoCodec.keyFrame {
                context.draw(cover, in: canvas.bounds)
                return
            }
            canvas.fill(context)
            for tile in tiles {
                if cancelled() { throw ScrollStitchError.cancelled }
                let image: CGImage
                if let motion = tile.motion {
                    image = try await motion.frame(at: index)
                } else {
                    image = tile.still
                }
                context.draw(image, in: tile.rect)
            }
        }
        if cancelled() { throw ScrollStitchError.cancelled }

        let info = try ImageImporter.inspect(stagedCover)
        guard info.size == canvas.size, info.orientation == 1 else { throw ScrollStitchError.corruptData }
        try ImageRenderer.assertCurrent(plan, store: store)
        let coverDestination = try AssetPath("exports/" + identifier + ".jpeg").resolved(in: directory)
        let moviePath = try AssetPath("exports/" + identifier + ".mov")
        let movieDestination = try moviePath.resolved(in: directory)
        let coverSize = try stageForPublication(stagedCover)
        let movieSize = try stageForPublication(stagedMovie)
        guard movieSize <= LivePhotoVideo.maximumBytes else { throw ScrollStitchError.budgetExceeded }
        let coverHash = try TaskStore.digest(url: stagedCover)
        let movieHash = try TaskStore.digest(url: stagedMovie)

        try FileManager.default.moveItem(at: stagedCover, to: coverDestination)
        do {
            try FileManager.default.moveItem(at: stagedMovie, to: movieDestination)
        } catch {
            try? FileManager.default.removeItem(at: coverDestination)
            throw error
        }
        return ExportArtifact(taskID: plan.taskID, revision: plan.revision, url: coverDestination,
            size: canvas.size, sizeBytes: coverSize, sha256: coverHash, format: .jpeg,
            livePhotoVideo: LivePhotoVideo(path: moviePath, sizeBytes: movieSize, sha256: movieHash))
    }

    private static func stageForPublication(_ file: URL) throws -> Int {
        #if os(iOS)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: file.path)
        #endif
        var protected = file
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try protected.setResourceValues(values)
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.synchronize()
        guard let bytes = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize, bytes > 0 else {
            throw ScrollStitchError.corruptData
        }
        return bytes
    }
}

private struct LivePhotoTile {
    let rect: CGRect
    let still: CGImage
    let motion: LiveMotionSource?
}

struct LivePhotoCanvas {
    let size: PixelSize
    private let planHeight: Int
    private let background: CanvasBackground
    var bounds: CGRect { CGRect(x: 0, y: 0, width: size.width, height: size.height) }

    init(plan: CompositionPlan) throws {
        let scale = min(1, 1920 / Double(max(plan.size.width, plan.size.height)))
        // H.264 uses even dimensions. Scale the full canvas, including its gaps.
        let width = Int(Double(plan.size.width) * scale / 2) * 2
        let height = Int(Double(plan.size.height) * scale / 2) * 2
        guard width >= 16, height >= 16 else { throw ScrollStitchError.budgetExceeded }
        size = try PixelSize(width: width, height: height)
        planHeight = plan.size.height
        background = plan.background
        guard plan.items.allSatisfy({ rect(for: $0).height >= 1 }) else { throw ScrollStitchError.budgetExceeded }
    }

    func rect(for item: PlacedImage) -> CGRect {
        let top = Int((Double(item.y) * Double(size.height) / Double(planHeight)).rounded())
        let bottom = Int((Double(item.y + item.height) * Double(size.height) / Double(planHeight)).rounded())
        return CGRect(x: 0, y: size.height - bottom, width: size.width, height: bottom - top)
    }

    func makeContext() throws -> CGContext {
        guard let color = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: size.width, height: size.height,
                                      bitsPerComponent: 8, bytesPerRow: size.width * 4,
                                      space: color, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw ScrollStitchError.budgetExceeded
        }
        return context
    }

    func fill(_ context: CGContext) {
        context.interpolationQuality = .high
        context.setFillColor(CGColor(gray: background == .white ? 1 : 0, alpha: 1))
        context.fill(bounds)
    }
}

private final class LiveMotionSource {
    private let generator: AVAssetImageGenerator
    private let first: CMTime
    private let end: CMTime
    private let keyPhoto: CMTime
    private let imageSize: PixelSize
    private let crop: PixelCrop
    private var clampedFrame: (time: CMTime, image: CGImage)?

    private init(generator: AVAssetImageGenerator, range: CMTimeRange, keyPhoto: CMTime,
                 imageSize: PixelSize, crop: PixelCrop) {
        self.generator = generator
        self.first = range.start
        self.end = max(range.start, CMTimeSubtract(range.end, CMTime(value: 1, timescale: 60)))
        self.keyPhoto = keyPhoto
        self.imageSize = imageSize
        self.crop = crop
    }

    static func open(_ url: URL, imageSize: PixelSize, crop: PixelCrop, tileWidth: Int) async throws -> LiveMotionSource {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw ScrollStitchError.unsupportedInput
        }
        let range = try await track.load(.timeRange)
        guard range.start.isNumeric, range.duration.isNumeric, range.duration > .zero else {
            throw ScrollStitchError.corruptData
        }
        let marker = try await LivePhotoCodec.stillImageTime(in: asset)
        let keyPhoto: CMTime
        if let marker, marker.isNumeric, range.containsTime(marker) {
            keyPhoto = marker
        } else {
            keyPhoto = CMTimeAdd(range.start, CMTimeMultiplyByFloat64(range.duration, multiplier: 0.5))
        }

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        let dimension = min(3840.0, ceil(Double(max(imageSize.width, imageSize.height)) * Double(tileWidth) / Double(crop.width)))
        generator.maximumSize = CGSize(width: dimension, height: dimension)
        generator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 12)
        generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 24)
        return LiveMotionSource(generator: generator, range: range, keyPhoto: keyPhoto, imageSize: imageSize, crop: crop)
    }

    func frame(at index: Int) async throws -> CGImage {
        let target = CMTimeAdd(keyPhoto, LivePhotoCodec.time(for: index - LivePhotoCodec.keyFrame))
        let time = min(end, max(first, target))
        if let clampedFrame, clampedFrame.time == time { return clampedFrame.image }
        let (frame, _) = try await generator.image(at: time)
        let active = Self.cropRect(frame: frame, sourceSize: imageSize, crop: crop)
        guard let image = frame.cropping(to: active) else { throw ScrollStitchError.invalidDimensions }
        if target != time { clampedFrame = (time, image) }
        return image
    }

    private static func cropRect(frame: CGImage, sourceSize: PixelSize, crop: PixelCrop) -> CGRect {
        let width = Double(frame.width), height = Double(frame.height)
        let aspect = Double(sourceSize.width) / Double(sourceSize.height)
        let matchedWidth = min(width, height * aspect)
        let matchedHeight = min(height, width / aspect)
        let scaleX = matchedWidth / Double(sourceSize.width)
        let scaleY = matchedHeight / Double(sourceSize.height)
        return CGRect(x: (width - matchedWidth) / 2 + Double(crop.x) * scaleX,
                      y: (height - matchedHeight) / 2 + Double(crop.y) * scaleY,
                      width: Double(crop.width) * scaleX, height: Double(crop.height) * scaleY)
            .integral.intersection(CGRect(x: 0, y: 0, width: frame.width, height: frame.height))
    }
}
