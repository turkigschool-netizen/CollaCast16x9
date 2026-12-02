import json
import math
import struct
import zlib
from pathlib import Path

ROOT = Path(r"C:\Users\Lenovo\.gemini\antigravity\scratch\CollaCast16x9")

def write_png(path: Path, size: int):
    # Draw a crisp dark-indigo rounded-style gradient with a bright cyan 16:9 frame & stylus accent
    rows = []
    cx, cy = size / 2.0, size / 2.0
    frame_w = size * 0.68
    frame_h = frame_w * 9.0 / 16.0
    fx0, fx1 = cx - frame_w / 2.0, cx + frame_w / 2.0
    fy0, fy1 = cy - frame_h / 2.0, cy + frame_h / 2.0
    border = max(4.0, size * 0.04)

    for y in range(size):
        row = bytearray([0])
        ty = y / size
        for x in range(size):
            tx = x / size
            # Background gradient (#0f172a -> #1e1b4b)
            r = int(15 + 22 * tx + 10 * ty)
            g = int(23 + 12 * tx + 15 * ty)
            b = int(42 + 45 * (tx + ty) * 0.5)

            # 16:9 frame
            in_outer = (fx0 <= x <= fx1) and (fy0 <= y <= fy1)
            in_inner = (fx0 + border <= x <= fx1 - border) and (fy0 + border <= y <= fy1 - border)
            if in_outer and not in_inner:
                r, g, b = 34, 211, 238  # cyan #22d3ee
            elif in_inner:
                # Subtle inner whiteboard card
                r, g, b = 241, 245, 249
                # Diagonal pen stroke line inside whiteboard
                dx = (x - fx0) / frame_w
                dy = (y - fy0) / frame_h
                if 0.2 <= dx <= 0.78:
                    curve_y = 0.52 + 0.14 * math.sin(dx * 8.0)
                    if abs(dy - curve_y) < 0.045:
                        r, g, b = 37, 99, 235  # blue ink stroke

            row.extend((r, g, b, 255))
        rows.append(bytes(row))

    raw = b"".join(rows)
    def chunk(tag: bytes, data: bytes) -> bytes:
        return struct.pack("!I", len(data)) + tag + data + struct.pack("!I", zlib.crc32(tag + data) & 0xFFFFFFFF)

    ihdr = struct.pack("!IIBBBBB", size, size, 8, 6, 0, 0, 0)
    png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", zlib.compress(raw, 9)) + chunk(b"IEND", b"")
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(png)

write_png(ROOT / "CollaCast16x9/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png", 1024)
write_png(ROOT / "docs/icon.png", 256)

(ROOT / "CollaCast16x9/Assets.xcassets/Contents.json").write_text(
    json.dumps({"info": {"author": "xcode", "version": 1}}, indent=2), encoding="utf-8"
)
(ROOT / "CollaCast16x9/Assets.xcassets/AppIcon.appiconset/Contents.json").write_text(
    json.dumps({
        "images": [
            {
                "filename": "AppIcon-1024.png",
                "idiom": "universal",
                "platform": "ios",
                "size": "1024x1024"
            }
        ],
        "info": {"author": "xcode", "version": 1}
    }, indent=2),
    encoding="utf-8"
)
print("Icons generated successfully.")
