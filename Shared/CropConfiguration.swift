import Foundation
import CoreGraphics

/// Shared configuration transferred over localhost HTTP between the host app and broadcast extension.
/// Using HTTP/TCP on localhost avoids `com.apple.security.application-groups`, allowing free Apple ID signing.
struct CropConfiguration: Codable, Equatable, Sendable {
    /// Normalized horizontal origin [0, 1] in upright display coordinates (top-left origin).
    var normalizedX: Double
    /// Normalized vertical origin [0, 1] in upright display coordinates (top-left origin).
    var normalizedY: Double
    /// Normalized width [0.25, 1.0]; height is derived automatically to preserve exact 16:9 aspect ratio.
    var normalizedWidth: Double
    /// Target output width/height preset.
    var resolutionPreset: ResolutionPreset
    /// Target frame rate cap for capture and encoding.
    var targetFPS: Int
    /// Target H.264 average bitrate in bits per second.
    var bitrateBps: Int
    /// Partial segment duration in seconds for LL-HLS (0.20s parts grouped into ~0.8s parent segments).
    var segmentDurationSeconds: Double
    /// Controls ReplayKit orientation compensation when needed across iPad models.
    var orientationMode: OrientationMode
    /// Enables or pauses the background LL-HLS writer to conserve extension memory when using Mirror mode.
    var hlsEnabled: Bool

    static let partsPerFullSegment = 4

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

    enum OrientationMode: String, Codable, CaseIterable, Identifiable, Sendable {
        case auto
        case rotate180
        case swap90
        case raw

        var id: String { rawValue }

        var label: String {
            switch self {
            case .auto: return "تلقائي"
            case .rotate180: return "عكس 180°"
            case .swap90: return "تبديل 90°"
            case .raw: return "بدون تدوير"
            }
        }
    }

    static let defaultPort: UInt16 = 8888
    static let directStreamPort: UInt16 = 8889

    static let `default` = CropConfiguration(
        normalizedX: 0.0,
        normalizedY: 0.16,
        normalizedWidth: 1.0,
        resolutionPreset: .p1080,
        targetFPS: 60,
        bitrateBps: 8_500_000,
        segmentDurationSeconds: 0.20,
        orientationMode: .auto,
        hlsEnabled: true
    )

    init(
        normalizedX: Double,
        normalizedY: Double,
        normalizedWidth: Double,
        resolutionPreset: ResolutionPreset,
        targetFPS: Int,
        bitrateBps: Int,
        segmentDurationSeconds: Double,
        orientationMode: OrientationMode = .auto,
        hlsEnabled: Bool = true
    ) {
        self.normalizedX = normalizedX
        self.normalizedY = normalizedY
        self.normalizedWidth = normalizedWidth
        self.resolutionPreset = resolutionPreset
        self.targetFPS = targetFPS
        self.bitrateBps = bitrateBps
        self.segmentDurationSeconds = segmentDurationSeconds
        self.orientationMode = orientationMode
        self.hlsEnabled = hlsEnabled
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        normalizedX = try c.decodeIfPresent(Double.self, forKey: .normalizedX) ?? 0.0
        normalizedY = try c.decodeIfPresent(Double.self, forKey: .normalizedY) ?? 0.16
        normalizedWidth = try c.decodeIfPresent(Double.self, forKey: .normalizedWidth) ?? 1.0
        resolutionPreset = try c.decodeIfPresent(ResolutionPreset.self, forKey: .resolutionPreset) ?? .p1080
        targetFPS = try c.decodeIfPresent(Int.self, forKey: .targetFPS) ?? 60
        bitrateBps = try c.decodeIfPresent(Int.self, forKey: .bitrateBps) ?? 8_500_000
        segmentDurationSeconds = try c.decodeIfPresent(Double.self, forKey: .segmentDurationSeconds) ?? 0.20
        orientationMode = try c.decodeIfPresent(OrientationMode.self, forKey: .orientationMode) ?? .auto
        hlsEnabled = try c.decodeIfPresent(Bool.self, forKey: .hlsEnabled) ?? true
    }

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
    var cropAvgMs: Double
    var encodeAvgMs: Double
    var measuredFPS: Double
    var freeMemoryMB: Int
    var rawOrientation: UInt32
    var directClientsConnected: Int
    var audioBuffersReceived: Int
}
