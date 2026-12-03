import Foundation
import CoreImage
import CoreMedia
import CoreVideo
import ImageIO
import ReplayKit

/// Crops full-screen ReplayKit `CMSampleBuffer` frames on the GPU into an exact 16:9 `420v` `CVPixelBuffer`
/// bounded to at most 3 pooled buffers (`kCVPixelBufferPoolAllocationThresholdKey`) to stay well below
/// ReplayKit's 50 MB extension memory ceiling while preserving pen stroke sharpness with Lanczos scaling.
final class PixelCropPipeline {
    private let ciContext: CIContext
    private let bt709ColorSpace = CGColorSpace(name: CGColorSpace.itur_709) ?? CGColorSpaceCreateDeviceRGB()
    private var pixelBufferPool: CVPixelBufferPool?
    private var currentOutputWidth: Int = 0
    private var currentOutputHeight: Int = 0
    private let poolAuxAttributes: CFDictionary = [
        kCVPixelBufferPoolAllocationThresholdKey as String: 3
    ] as CFDictionary

    struct Output {
        let pixelBuffer: CVPixelBuffer
        let inputW: Int
        let inputH: Int
        let cropDesc: String
        let cropMs: Double
        let rawOrientation: UInt32
    }

    init() {
        self.ciContext = CIContext(options: [
            .cacheIntermediates: false,
            .priorityRequestLow: false
        ])
    }

    func process(sampleBuffer: CMSampleBuffer, config: CropConfiguration) -> Output? {
        let startNanos = DispatchTime.now().uptimeNanoseconds
        guard let sourceBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return nil
        }

        let targetW = config.resolutionPreset.width
        let targetH = config.resolutionPreset.height
        ensurePool(width: targetW, height: targetH)

        guard let pool = pixelBufferPool else { return nil }

        var destBuffer: CVPixelBuffer?
        let allocStatus = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(
            kCFAllocatorDefault,
            pool,
            poolAuxAttributes,
            &destBuffer
        )
        guard allocStatus == kCVReturnSuccess, let outputPixelBuffer = destBuffer else {
            return nil
        }

        attachBT709Metadata(to: outputPixelBuffer)

        var image = CIImage(cvPixelBuffer: sourceBuffer)
        let rawOrientationNum = CMGetAttachment(
            sampleBuffer,
            key: RPVideoSampleOrientationKey as CFString,
            attachmentModeOut: nil
        ) as? NSNumber
        let rawOrientation = rawOrientationNum?.uint32Value ?? CGImagePropertyOrientation.up.rawValue

        if let effectiveOrientation = resolveOrientation(rawValue: rawOrientation, mode: config.orientationMode) {
            image = image.oriented(effectiveOrientation)
        }

        // Normalize origin to (0, 0).
        let extent = image.extent
        if extent.origin.x != 0 || extent.origin.y != 0 {
            image = image.transformed(by: CGAffineTransform(translationX: -extent.origin.x, y: -extent.origin.y))
        }

        let displaySize = extent.size
        let ciCrop = config.exact16x9RectCoreImage(forDisplaySize: displaySize)
        var cropped = image
            .cropped(to: ciCrop)
            .transformed(by: CGAffineTransform(translationX: -ciCrop.minX, y: -ciCrop.minY))

        let scaleX = CGFloat(targetW) / max(1.0, ciCrop.width)
        let scaleY = CGFloat(targetH) / max(1.0, ciCrop.height)
        if abs(scaleX - 1.0) > 0.001 || abs(scaleY - 1.0) > 0.001 {
            if let lanczos = CIFilter(name: "CILanczosScaleTransform") {
                lanczos.setValue(cropped, forKey: kCIInputImageKey)
                lanczos.setValue(scaleY, forKey: kCIInputScaleKey)
                lanczos.setValue(scaleX / max(0.0001, scaleY), forKey: kCIInputAspectRatioKey)
                if let lanczosOut = lanczos.outputImage {
                    cropped = lanczosOut
                } else {
                    cropped = cropped.transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))
                }
            } else {
                cropped = cropped.transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))
            }
        }

        // Clamp exact destination bounds to prevent 1px edge bleed after Lanczos filtering.
        let renderRect = CGRect(x: 0, y: 0, width: targetW, height: targetH)
        let finalImage = cropped.clampedToExtent().cropped(to: renderRect)

        // CoreImage uses bottom-left origin while CVPixelBuffer stores row 0 at the top-left;
        // `isFlipped = true` renders right-side up onto CVPixelBuffer memory.
        let destination = CIRenderDestination(pixelBuffer: outputPixelBuffer)
        destination.colorSpace = bt709ColorSpace
        destination.isFlipped = true

        do {
            let task = try ciContext.startTask(toRender: finalImage, to: destination)
            _ = try task.waitUntilCompleted()
        } catch {
            return nil
        }

        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - startNanos) / 1_000_000.0
        let topLeft = config.exact16x9RectTopLeft(forDisplaySize: displaySize)
        let desc = "\(Int(topLeft.width))x\(Int(topLeft.height))@(\(Int(topLeft.minX)),\(Int(topLeft.minY)))"
        return Output(
            pixelBuffer: outputPixelBuffer,
            inputW: Int(displaySize.width),
            inputH: Int(displaySize.height),
            cropDesc: desc,
            cropMs: elapsedMs,
            rawOrientation: rawOrientation
        )
    }

    private func resolveOrientation(
        rawValue: UInt32,
        mode: CropConfiguration.OrientationMode
    ) -> CGImagePropertyOrientation? {
        guard let parsed = CGImagePropertyOrientation(rawValue: rawValue) else {
            return nil
        }
        switch mode {
        case .auto:
            return parsed == .up ? nil : parsed
        case .swap90:
            switch parsed {
            case .left: return .right
            case .right: return .left
            case .leftMirrored: return .rightMirrored
            case .rightMirrored: return .leftMirrored
            case .up: return nil
            default: return parsed
            }
        case .rotate180:
            switch parsed {
            case .up: return .down
            case .down: return nil
            case .left: return .right
            case .right: return .left
            case .upMirrored: return .downMirrored
            case .downMirrored: return .upMirrored
            case .leftMirrored: return .rightMirrored
            case .rightMirrored: return .leftMirrored
            }
        case .raw:
            return nil
        }
    }

    private func attachBT709Metadata(to pixelBuffer: CVPixelBuffer) {
        CVBufferSetAttachment(
            pixelBuffer,
            kCVImageBufferColorPrimariesKey,
            kCVImageBufferColorPrimaries_ITU_R_709_2,
            .shouldPropagate
        )
        CVBufferSetAttachment(
            pixelBuffer,
            kCVImageBufferTransferFunctionKey,
            kCVImageBufferTransferFunction_ITU_R_709_2,
            .shouldPropagate
        )
        CVBufferSetAttachment(
            pixelBuffer,
            kCVImageBufferYCbCrMatrixKey,
            kCVImageBufferYCbCrMatrix_ITU_R_709_2,
            .shouldPropagate
        )
    }

    private func ensurePool(width: Int, height: Int) {
        if pixelBufferPool != nil, currentOutputWidth == width, currentOutputHeight == height {
            return
        }

        pixelBufferPool = nil
        currentOutputWidth = width
        currentOutputHeight = height

        let poolAttributes: [String: Any] = [
            kCVPixelBufferPoolMinimumBufferCountKey as String: 2
        ]
        let pixelAttributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]

        var newPool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(
            kCFAllocatorDefault,
            poolAttributes as CFDictionary,
            pixelAttributes as CFDictionary,
            &newPool
        )
        pixelBufferPool = newPool
    }
}
