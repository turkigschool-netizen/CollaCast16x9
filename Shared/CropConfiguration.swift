import Foundation
import CoreGraphics

/// Shared configuration transferred over localhost HTTP between the host app and broadcast extension.
/// Using HTTP on localhost avoids `com.apple.security.application-groups`, allowing free Apple ID signing.
struct CropConfiguration: Codable, Equatable, Sendable {
    /// Normalized horizontal origin [0, 1] in upright display coordinates (top-left origin).
    var normalizedX: Double
    /// Normalized vertical origin [0, 1] in upright display coordinates (top-left origin).
    var normalizedY: Double
    /// Normalized width [0.25, 1.0]; height is derived automatically to preserve exact 16:9 aspect ratio.
    var normalizedWidth: Double
    /// Target output width/height preset.
    var resolutionPreset: ResolutionPreset
    /// Target frame rate cap for ReplayKit buffer pacing.
    var targetFPS: Int
    /// Target H.264 average bitrate in bits per second.
    var bitrateBps: Int
    /// Short independent-IDR segment interval in seconds (0.25s minimizes latency over HTTP/1.1 AirPlay).
    var segmentDurationSeconds: Double

    static let partsPerFullSegment = 3

    enum ResolutionPreset: String, Codable, CaseIterable, Identifiable, Sendable {
        case p1080 = "1080p"
        case p720 = "720p"

        var id: String { rawValue }

        var width: Int {
            switch self {
            case .p1080: return 1920
            case .p720: return 1280
            }
        }

        var height: Int {
            switch self {
            case .p1080: return 1080
            case .p720: return 720
            }
        }
    }

    static let defaultPort: UInt16 = 8888

    static let `default` = CropConfiguration(
        normalizedX: 0.0,
        normalizedY: 0.032,
        normalizedWidth: 1.0,
        resolutionPreset: .p1080,
        targetFPS: 30,
        bitrateBps: 5_500_000,
        segmentDurationSeconds: 0.25
    )

    /// Computes an exact 16:9 source rectangle in upright CoreGraphics/UI coordinates (top-left origin)
    /// without distortion. Clamps to display bounds while keeping 16:9 ratio intact.
    func exact16x9RectTopLeft(forDisplaySize size: CGSize) -> CGRect {
        let displayW = max(16.0, size.width)
        let displayH = max(9.0, size.height)

        let clampedWFrac = min(max(normalizedWidth, 0.25), 1.0)
        var cropW = displayW * clampedWFrac
        var cropH = cropW * (9.0 / 16.0)

        if cropH > displayH {
            cropH = displayH
            cropW = cropH * (16.0 / 9.0)
        }

        // Ensure even integer dimensions for YUV 4:2:0 / H.264 encoding
        let evenW = max(16.0, floor(cropW / 2.0) * 2.0)
        let evenH = max(9.0, floor((evenW * 9.0 / 16.0) / 2.0) * 2.0)

        let maxX = max(0.0, displayW - evenW)
        let maxY = max(0.0, displayH - evenH)

        let x = floor(min(max(normalizedX, 0.0), 1.0) * maxX)
        let y = floor(min(max(normalizedY, 0.0), 1.0) * maxY)

        return CGRect(x: x, y: y, width: evenW, height: evenH)
    }

    /// Converts top-left origin crop rect into CoreImage bottom-left origin coordinates.
    func exact16x9RectCoreImage(forDisplaySize size: CGSize) -> CGRect {
        let topLeft = exact16x9RectTopLeft(forDisplaySize: size)
        let ciY = max(0.0, size.height - topLeft.maxY)
        return CGRect(x: topLeft.minX, y: ciY, width: topLeft.width, height: topLeft.height)
    }
}

struct StreamStatusSnapshot: Codable, Sendable {
    var isStreaming: Bool
    var activePort: UInt16
    var lanIPv4: String?
    var segmentsGenerated: Int
    var partsGenerated: Int
    var framesProcessed: Int
    var framesDropped: Int
    var inputWidth: Int
    var inputHeight: Int
    var outputWidth: Int
    var outputHeight: Int
    var cropRectDescription: String
    var lastSegmentDuration: Double
}
