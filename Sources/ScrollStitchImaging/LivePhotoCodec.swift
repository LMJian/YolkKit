@preconcurrency import AVFoundation
import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
#if SWIFT_PACKAGE
import ScrollStitchCore
#endif

enum LivePhotoCodec {
    static let frameRate: Int32 = 24
    static let frameCount = 72
    static let keyFrame = frameCount / 2
    private static let stillImageTimeKey = "com.apple.quicktime.still-image-time"

    static func time(for frame: Int) -> CMTime {
        CMTime(value: Int64(frame), timescale: frameRate)
    }

    static func writeCover(_ image: CGImage, identifier: String, to url: URL) throws {
        guard let writer = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil) else {
            throw ScrollStitchError.storageFailure
        }
        CGImageDestinationAddImage(writer, image, [
            kCGImageDestinationLossyCompressionQuality: ImageRenderer.jpegQuality,
            kCGImagePropertyMakerAppleDictionary: ["17": identifier],
        ] as CFDictionary)
        guard CGImageDestinationFinalize(writer) else { throw ScrollStitchError.storageFailure }
    }

    static func writeMovie(to url: URL, size: PixelSize, identifier: String,
                           cancelled: () -> Bool,
                           draw: (Int, CGContext) async throws -> Void) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: size.width,
            AVVideoHeightKey: size.height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
        ])
        let identifierItem = AVMutableMetadataItem()
        identifierItem.keySpace = .quickTimeMetadata
        identifierItem.key = AVMetadataKey.quickTimeMetadataKeyContentIdentifier as NSString
        identifierItem.value = identifier as NSString
        identifierItem.dataType = kCMMetadataBaseDataType_UTF8 as String
        writer.metadata = [identifierItem]

        let bufferAdapter = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: size.width,
            kCVPixelBufferHeightKey as String: size.height,
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
        ])
        var format: CMFormatDescription?
        let specification: [CFString: Any] = [
            kCMMetadataFormatDescriptionMetadataSpecificationKey_Identifier: "mdta/" + stillImageTimeKey,
            kCMMetadataFormatDescriptionMetadataSpecificationKey_DataType: kCMMetadataBaseDataType_SInt8,
        ]
        guard CMMetadataFormatDescriptionCreateWithMetadataSpecifications(
            allocator: nil, metadataType: kCMMetadataFormatType_Boxed,
            metadataSpecifications: [specification] as CFArray, formatDescriptionOut: &format
        ) == noErr, let format else { throw ScrollStitchError.storageFailure }
        let metadata = AVAssetWriterInput(mediaType: .metadata, outputSettings: nil, sourceFormatHint: format)
        let metadataAdapter = AVAssetWriterInputMetadataAdaptor(assetWriterInput: metadata)
        guard writer.canAdd(video), writer.canAdd(metadata) else { throw ScrollStitchError.storageFailure }
        writer.add(video)
        writer.add(metadata)
        guard writer.startWriting() else { throw writer.error ?? ScrollStitchError.storageFailure }
        defer { if writer.status == .writing { writer.cancelWriting() } }
        writer.startSession(atSourceTime: .zero)

        let marker = AVMutableMetadataItem()
        marker.keySpace = .quickTimeMetadata
        marker.key = stillImageTimeKey as NSString
        marker.value = NSNumber(value: Int8(0))
        marker.dataType = kCMMetadataBaseDataType_SInt8 as String
        let range = CMTimeRange(start: time(for: keyFrame), duration: time(for: 1))
        guard metadataAdapter.append(AVTimedMetadataGroup(items: [marker], timeRange: range)) else {
            throw writer.error ?? ScrollStitchError.storageFailure
        }
        metadata.markAsFinished()

        for index in 0..<frameCount {
            let clock = ContinuousClock()
            let deadline = clock.now + .seconds(10)
            while !video.isReadyForMoreMediaData {
                if cancelled() { throw ScrollStitchError.cancelled }
                guard writer.status == .writing, clock.now < deadline else {
                    throw writer.error ?? ScrollStitchError.storageFailure
                }
                try await Task.sleep(for: .milliseconds(5))
            }
            if cancelled() { throw ScrollStitchError.cancelled }
            guard let pool = bufferAdapter.pixelBufferPool else { throw ScrollStitchError.storageFailure }
            let buffer = try await drawFrame(size: size, pool: pool, index: index, draw: draw)
            guard bufferAdapter.append(buffer, withPresentationTime: time(for: index)) else {
                throw writer.error ?? ScrollStitchError.storageFailure
            }
        }
        if cancelled() { throw ScrollStitchError.cancelled }
        video.markAsFinished()
        writer.endSession(atSourceTime: time(for: frameCount))
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? ScrollStitchError.storageFailure }
    }

    private static func drawFrame(size: PixelSize, pool: CVPixelBufferPool, index: Int,
                                  draw: (Int, CGContext) async throws -> Void) async throws -> CVPixelBuffer {
        var allocation: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &allocation) == kCVReturnSuccess,
              let buffer = allocation, CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else {
            throw ScrollStitchError.budgetExceeded
        }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let color = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer),
                width: size.width, height: size.height, bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: color,
                bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue) else {
            throw ScrollStitchError.budgetExceeded
        }
        CVBufferSetAttachment(buffer, kCVImageBufferCGColorSpaceKey, color, .shouldPropagate)
        try await draw(index, context)
        return buffer
    }

    static func stillImageTime(in asset: AVURLAsset) async throws -> CMTime? {
        for track in try await asset.loadTracks(withMediaType: .metadata) {
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            guard reader.canAdd(output) else { continue }
            reader.add(output)
            let adaptor = AVAssetReaderOutputMetadataAdaptor(assetReaderTrackOutput: output)
            guard reader.startReading() else { continue }
            defer { reader.cancelReading() }
            while let group = adaptor.nextTimedMetadataGroup() {
                if group.items.contains(where: { $0.identifier?.rawValue == "mdta/" + stillImageTimeKey }) {
                    return group.timeRange.start
                }
            }
        }
        return nil
    }
}
