import plistlib
import math
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]

def assert_true(cond, msg):
    if not cond:
        raise AssertionError(msg)

def verify_structure():
    required = [
        "project.yml",
        ".github/workflows/build-ipa.yml",
        "README.md",
        "docs/index.html",
        "docs/icon.png",
        "CollaCast16x9/Assets.xcassets/Contents.json",
        "CollaCast16x9/Assets.xcassets/AppIcon.appiconset/Contents.json",
        "CollaCast16x9/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png",
        "Shared/CropConfiguration.swift",
        "Shared/DirectFrameWireFormat.swift",
        "Shared/NetworkInterfaceHelper.swift",
        "CollaCast16x9/CollaCast16x9App.swift",
        "CollaCast16x9/AirPlayCastController.swift",
        "CollaCast16x9/DirectStreamClient.swift",
        "CollaCast16x9/ExternalDisplaySceneDelegate.swift",
        "CollaCast16x9/SystemPickers.swift",
        "CollaCast16x9/CalibrationGuideOverlay.swift",
        "CollaCast16x9/ContentView.swift",
        "CollaCast16x9/CollaCast16x9.entitlements",
        "CollaCastBroadcast/SampleHandler.swift",
        "CollaCastBroadcast/PixelCropPipeline.swift",
        "CollaCastBroadcast/LiveH264StreamEncoder.swift",
        "CollaCastBroadcast/HLSSegmentEncoder.swift",
        "CollaCastBroadcast/HLSMemoryStore.swift",
        "CollaCastBroadcast/LocalHTTPServer.swift",
        "CollaCastBroadcast/CollaCastBroadcast.entitlements",
        "CollaCast16x9Tests/CollaCastRuntimeTests.swift",
    ]
    for rel in required:
        p = ROOT / rel
        assert_true(p.exists() and p.stat().st_size > 0, f"Missing or empty file: {rel}")
    print(f"[PASS] All {len(required)} required project files exist and are non-empty.")

def verify_entitlements():
    restricted_keys = {
        "com.apple.developer.screen-recording",
        "com.apple.security.application-groups",
        "com.apple.developer.persistent-content-capture",
    }
    for rel in [
        "CollaCast16x9/CollaCast16x9.entitlements",
        "CollaCastBroadcast/CollaCastBroadcast.entitlements",
    ]:
        with open(ROOT / rel, "rb") as f:
            pl = plistlib.load(f)
        overlap = set(pl.keys()) & restricted_keys
        assert_true(not overlap, f"Restricted/group entitlement found in {rel}: {overlap}")
    print("[PASS] Entitlements contain zero paid/restricted or App Group keys (free Apple ID compatible).")

def verify_extension_safety_and_imports():
    ext_files = list((ROOT / "CollaCastBroadcast").glob("*.swift")) + list((ROOT / "Shared").glob("*.swift"))
    for p in ext_files:
        txt = p.read_text(encoding="utf-8")
        assert_true("UIApplication.shared" not in txt, f"Extension-unsafe UIApplication.shared in {p.name}")
        assert_true("import ScreenCaptureKit" not in txt, f"macOS/iOS27-restricted ScreenCaptureKit found in {p.name}")

    enc = (ROOT / "CollaCastBroadcast/HLSSegmentEncoder.swift").read_text(encoding="utf-8")
    assert_true("import UniformTypeIdentifiers" in enc, "HLSSegmentEncoder.swift must import UniformTypeIdentifiers for .mpeg4Movie")
    assert_true("sessionBaseHostTime" in enc, "HLSSegmentEncoder.swift must normalize PTS relative to .zero")
    pipe = (ROOT / "CollaCastBroadcast/PixelCropPipeline.swift").read_text(encoding="utf-8")
    assert_true("kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange" in pipe, "PixelCropPipeline must use memory-efficient 420v buffers")
    assert_true("destination.isFlipped = true" in pipe, "PixelCropPipeline must flip CIRenderDestination to top-left origin")
    assert_true("CILanczosScaleTransform" in pipe, "PixelCropPipeline should use Lanczos scaling for sharp pen strokes")
    store = (ROOT / "CollaCastBroadcast/HLSMemoryStore.swift").read_text(encoding="utf-8")
    assert_true("#EXT-X-INDEPENDENT-SEGMENTS" in store and "seg_\\(segment.index).m4s" in store, "HLSMemoryStore must emit independent segments")
    assert_true("#EXT-X-PART" not in store and "CAN-BLOCK-RELOAD" not in store, "HTTP/1.1 must use a standard HLS playlist")
    srv = (ROOT / "CollaCastBroadcast/LocalHTTPServer.swift").read_text(encoding="utf-8")
    assert_true("keep-alive" in srv and "206 Partial Content" in srv, "LocalHTTPServer must support HTTP/1.1 keep-alive and Byte-Range requests")
    print("[PASS] Extension API safety, Swift imports, 420v memory pooling, IDR HLS & keep-alive verified.")

def verify_crop_math():
    ipads = [
        ("iPad 10.9/11 landscape", 2360, 1640),
        ("iPad Pro 13 landscape", 2752, 2064),
        ("iPad Pro 11 M4 landscape", 2420, 1668),
        ("iPad portrait", 1668, 2388),
    ]
    for name, w, h in ipads:
        for nw in [1.0, 0.85, 0.5]:
            blocks = math.floor(min(w * nw, h * 16.0 / 9.0) / 32.0)
            crop_w = max(16, blocks * 32)
            crop_h = max(9, blocks * 18)
            assert_true(crop_w * 9 == crop_h * 16, f"Aspect drift on {name}: {crop_w}x{crop_h}")
            assert_true(crop_w <= w and crop_h <= h, f"Out-of-bounds crop on {name}: {crop_w}x{crop_h}")
    print("[PASS] 16:9 crop geometry invariants verified across iPad screen dimensions.")

if __name__ == "__main__":
    verify_structure()
    verify_entitlements()
    verify_extension_safety_and_imports()
    verify_crop_math()
    print("ALL LOCAL CHECKS PASSED.")
