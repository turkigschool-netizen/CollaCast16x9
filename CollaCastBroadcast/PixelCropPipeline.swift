import Foundation
import CoreImage
import CoreMedia
import CoreVideo
import ImageIO
import ReplayKit

/// Crops full-screen ReplayKit `CMSampleBuffer` frames on the GPU into an exact 16:9 `420v` `CVPixelBuffer`
/// bounded to at most 4 pooled buffers (`kCVPixelBufferPoolAllocationThresholdKey`) to stay well below
/// ReplayKit's 50 MB extension memory ceiling (~12.4 MB pixel pool at 1080p vs ~32 MB in BGRA).
final class PixelCropPipeline {
    private let ciContext: CIContext
    private let bt709ColorSpace = CGColorSpace(name: CGColorSpace.itur_709) ?? CGColorSpaceCreateDeviceRGB()
    private var pixelBufferPool: CVPixelBufferPool?
    private var currentOutputWidth: Int = 0
    private var currentOutputHeight: Int = 0
    private let poolAuxAttributes: CFDictionary = [
        kCVPixelBufferPoolAllocationThresholdKey as String: 4
    ] as CFDictionary

    init() {
        self.ciContext = CIContext(options: [
            .cacheIntermediates: false,
            .useSoftwareRenderer: false,
            .priorityRequestLow: false
        ])
    }

    func process(sampleBuffer: CMSampleBuffer, config: CropConfiguration) -> (pixelBuffer: CVPixelBuffer, inputW: Int, inputH: Int, cropDesc: String)? {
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

        // Apply ReplayKit orientation attachment so portrait/landscape rotations map to upright screen space.
        if let orientationNum = CMGetAttachment(sampleBuffer, key: RPVideoSampleOrientationKey as CFString, attachmentModeOut: nil) as? NSNumber,
           let orientation = CGImagePropertyOrientation(rawValue: orientationNum.uint32Value) {
            image = image.oriented(orientation)
        }

        // Normalize origin to (0, 0).
        let extent = image.extent
        if extent.origin.x != 0 || extent.origin.y != 0 {
            image = image.transformed(by: CGAffineTransform(translationX: -extent.origin.x, y: -extent.origin.y))
        }

        let displaySize = extent.size
        let ciCrop = config.exact16x9RectCoreImage(forDisplaySize: displaySize)
        let cropped = image
            .cropped(to: ciCrop)
            .transformed(by: CGAffineTransform(translationX: -ciCrop.minX, y: -ciCrop.minY))

        let scaleX = CGFloat(targetW) / max(1.0, ciCrop.width)
        let scaleY = CGFloat(targetH) / max(1.0, ciCrop.height)
        let scaled = cropped.transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))

        let destination = CIRenderDestination(pixelBuffer: outputPixelBuffer)
        destination.colorSpace = bt709ColorSpace
        do {
            let task = try ciContext.startTask(toRender: scaled, to: destination)
            _ = try task.waitUntilCompleted()
        } catch {
            return nil
        }

        let topLeft = config.exact16x9RectTopLeft(forDisplaySize: displaySize)
        let desc = "\(Int(topLeft.width))x\(Int(topLeft.height))@(\(Int(topLeft.minX)),\(Int(topLeft.minY)))"
        return (outputPixelBuffer, Int(displaySize.width), Int(displaySize.height), desc)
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
