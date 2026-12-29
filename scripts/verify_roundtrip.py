#!/usr/bin/env python3
"""Generate synthetic JPEG/PNG/WebP fixtures with EXIF/GPS/XMP/ICC/text metadata,
run lumen --metadata, --strip-metadata, and --benchmark, and verify lossless
pixel identity before and after stripping."""

from __future__ import annotations

import os
import struct
import subprocess
import sys
import tempfile
import zlib
from pathlib import Path

from PIL import Image, ImageDraw, PngImagePlugin


def make_test_image(w: int, h: int, rgba: bool = False) -> Image.Image:
    mode = "RGBA" if rgba else "RGB"
    img = Image.new(mode, (w, h))
    draw = ImageDraw.Draw(img)
    # Deterministic geometric gradient + patterns for easy pixel diff verification
    for y in range(0, h, max(1, h // 16)):
        c = (int(255 * y / max(1, h - 1)), (y * 37) % 256, 200)
        if rgba:
            c = c + (128 if (y // max(1, h // 16)) % 2 == 0 else 255,)
        draw.rectangle([0, y, w, min(h, y + max(1, h // 16))], fill=c)
    draw.ellipse([w // 4, h // 4, 3 * w // 4, 3 * h // 4], fill=(240, 120, 40, 220) if rgba else (240, 120, 40))
    draw.rectangle([w // 8, h // 8, w // 3, h // 3], fill=(40, 180, 240, 96) if rgba else (40, 180, 240))
    return img


def build_rich_exif(orientation: int = 6) -> bytes:
    """Build a valid little-endian TIFF/EXIF payload with Camera, Exposure, GPS, and unknown tag."""
    # IFD0: Make, Model, Orientation, Software, Artist, Copyright, ExifIFD ptr, GPSIFD ptr, Unknown(0xC612)
    def entry(tag: int, typ: int, count: int, val_bytes: bytes) -> bytes:
        assert len(val_bytes) == 4
        return struct.pack("<HHII", tag, typ, count, struct.unpack("<I", val_bytes)[0])

    # We'll assemble data area after all IFDs
    # Header = 8 bytes: "II", 42, 8
    header = b"II" + struct.pack("<HI", 42, 8)
    data = bytearray()
    base_data_offset = 8

    # First reserve space: IFD0 (9 entries) + ExifIFD (6 entries) + GPSIFD (6 entries)
    ifd0_count = 9
    exif_count = 7
    gps_count = 7
    ifd0_off = 8
    ifd0_size = 2 + ifd0_count * 12 + 4
    exif_off = ifd0_off + ifd0_size
    exif_size = 2 + exif_count * 12 + 4
    gps_off = exif_off + exif_size
    gps_size = 2 + gps_count * 12 + 4
    data_start = gps_off + gps_size

    def put(b: bytes) -> int:
        off = data_start + len(data)
        data.extend(b)
        if len(data) % 2 == 1:
            data.append(0)
        return off

    def ascii_field(tag: int, s: str) -> bytes:
        raw = s.encode("ascii") + b"\x00"
        if len(raw) <= 4:
            return entry(tag, 2, len(raw), raw.ljust(4, b"\x00"))
        return entry(tag, 2, len(raw), struct.pack("<I", put(raw)))

    def rat_field(tag: int, num: int, den: int) -> bytes:
        return entry(tag, 5, 1, struct.pack("<I", put(struct.pack("<II", num, den))))

    def srat_field(tag: int, num: int, den: int) -> bytes:
        return entry(tag, 10, 1, struct.pack("<I", put(struct.pack("<ii", num, den))))

    def dms_field(tag: int, d: int, m: int, s_num: int, s_den: int) -> bytes:
        raw = struct.pack("<IIIIII", d, 1, m, 1, s_num, s_den)
        return entry(tag, 5, 3, struct.pack("<I", put(raw)))

    ifd0_entries = [
        ascii_field(0x010F, "LumenCam"),
        ascii_field(0x0110, "LC-100 Pro"),
        entry(0x0112, 3, 1, struct.pack("<HH", orientation, 0)),
        ascii_field(0x0131, "Lumen Test Suite 1.0"),
        ascii_field(0x013B, "Test Photographer"),
        ascii_field(0x8298, "Copyright 2026 Lumen"),
        entry(0x8769, 4, 1, struct.pack("<I", exif_off)),
        entry(0x8825, 4, 1, struct.pack("<I", gps_off)),
        entry(0xC612, 1, 4, b"\x01\x02\x03\x04"),  # unknown/raw tag (DNGVersion)
    ]

    exif_entries = [
        rat_field(0x829A, 1, 250),          # ExposureTime 1/250 s
        rat_field(0x829D, 28, 10),          # FNumber f/2.8
        entry(0x8827, 3, 1, struct.pack("<HH", 400, 0)),  # ISO 400
        ascii_field(0x9003, "2026:12:29 14:35:20"),       # DateTimeOriginal
        srat_field(0x9204, -1, 3),          # ExposureBiasValue -0.33 EV
        rat_field(0x920A, 50, 1),           # FocalLength 50mm
        ascii_field(0xA434, "50mm f/1.4 DG"),  # LensModel
    ]

    gps_entries = [
        entry(0x0001, 2, 2, b"N\x00\x00\x00"),
        dms_field(0x0002, 37, 46, 2964, 100),  # 37.7749 N
        entry(0x0003, 2, 2, b"W\x00\x00\x00"),
        dms_field(0x0004, 122, 25, 984, 100),  # 122.4194 W
        entry(0x0005, 1, 1, b"\x00\x00\x00\x00"),  # Above sea level
        rat_field(0x0006, 155, 10),            # 15.5 m
        ascii_field(0x001D, "2026:12:29"),     # GPSDateStamp
    ]

    ifd0_bin = struct.pack("<H", len(ifd0_entries)) + b"".join(ifd0_entries) + struct.pack("<I", 0)
    exif_bin = struct.pack("<H", len(exif_entries)) + b"".join(exif_entries) + struct.pack("<I", 0)
    gps_bin = struct.pack("<H", len(gps_entries)) + b"".join(gps_entries) + struct.pack("<I", 0)
    return header + ifd0_bin + exif_bin + gps_bin + bytes(data)


def make_jpeg_with_metadata(path: Path, w: int, h: int, orientation: int = 6) -> None:
    img = make_test_image(w, h, rgba=False)
    tmp_buf = path.with_suffix(".raw.jpg")
    img.save(tmp_buf, format="JPEG", quality=92)
    raw = tmp_buf.read_bytes()
    tmp_buf.unlink()

    assert raw[:2] == b"\xFF\xD8"
    exif_payload = b"Exif\x00\x00" + build_rich_exif(orientation=orientation)
    xmp_payload = b"http://ns.adobe.com/xap/1.0/\x00<x:xmpmeta><rdf:RDF>LumenXMP</rdf:RDF></x:xmpmeta>"
    icc_payload = b"ICC_PROFILE\x00\x01\x01" + (b"\x00" * 16) + b"LUMEN_ICC_DATA_1234"
    iptc_payload = b"Photoshop 3.0\x008BIM\x04\x04\x00\x00\x00\x00\x00\x08IPTCtest"
    com_payload = b"Synthetic JPEG comment for lumen verification"

    def seg(marker: int, payload: bytes) -> bytes:
        return bytes([0xFF, marker]) + struct.pack(">H", len(payload) + 2) + payload

    # Insert APP1 EXIF, APP1 XMP, APP2 ICC, APP13 IPTC, COM right after SOI
    injected = (
        raw[:2]
        + seg(0xE1, exif_payload)
        + seg(0xE1, xmp_payload)
        + seg(0xE2, icc_payload)
        + seg(0xED, iptc_payload)
        + seg(0xFE, com_payload)
        + raw[2:]
    )
    path.write_bytes(injected)


def make_png_with_metadata(path: Path, w: int, h: int) -> None:
    img = make_test_image(w, h, rgba=True)
    pnginfo = PngImagePlugin.PngInfo()
    pnginfo.add_text("Author", "Lumen PNG Test")
    pnginfo.add_text("Comment", "Secret metadata comment")
    pnginfo.add_itxt("XML:com.adobe.xmp", "<x:xmpmeta>PNG XMP</x:xmpmeta>")
    tmp_buf = path.with_suffix(".raw.png")
    img.save(tmp_buf, format="PNG", pnginfo=pnginfo)
    raw = tmp_buf.read_bytes()
    tmp_buf.unlink()

    # Inject eXIf and iCCP chunks right after IHDR (8 + 25 = 33 bytes)
    def png_chunk(ctype: bytes, payload: bytes) -> bytes:
        crc = zlib.crc32(ctype + payload) & 0xFFFFFFFF
        return struct.pack(">I", len(payload)) + ctype + payload + struct.pack(">I", crc)

    exif_chunk = png_chunk(b"eXIf", build_rich_exif(orientation=3))
    iccp_chunk = png_chunk(b"iCCP", b"LumenRGB\x00\x00" + zlib.compress(b"LUMEN_PNG_ICC_PROFILE"))
    path.write_bytes(raw[:33] + exif_chunk + iccp_chunk + raw[33:])


def make_webp_with_metadata(path: Path, w: int, h: int) -> None:
    img = make_test_image(w, h, rgba=True)
    tmp_buf = path.with_suffix(".raw.webp")
    img.save(tmp_buf, format="WEBP", lossless=True)
    raw = tmp_buf.read_bytes()
    tmp_buf.unlink()

    assert raw[:4] == b"RIFF" and raw[8:12] == b"WEBP"
    # Parse existing chunks
    pos = 12
    chunks = []
    while pos + 8 <= len(raw):
        fourcc = raw[pos : pos + 4]
        sz = struct.unpack("<I", raw[pos + 4 : pos + 8])[0]
        payload = raw[pos + 8 : pos + 8 + sz]
        chunks.append((fourcc, payload))
        pos += 8 + sz + (sz & 1)

    def riff_chunk(fourcc: bytes, payload: bytes) -> bytes:
        pad = b"\x00" if (len(payload) & 1) else b""
        return fourcc + struct.pack("<I", len(payload)) + payload + pad

    # Build VP8X header with ICCP(0x20)|ALPH(0x10)|EXIF(0x08)|XMP(0x04)
    flags = 0x20 | 0x10 | 0x08 | 0x04
    vp8x_payload = struct.pack("<I", flags) + (w - 1).to_bytes(3, "little") + (h - 1).to_bytes(3, "little")

    body = bytearray(b"WEBP")
    body.extend(riff_chunk(b"VP8X", vp8x_payload))
    body.extend(riff_chunk(b"ICCP", b"LUMEN_WEBP_ICC_PROFILE"))
    for fourcc, payload in chunks:
        if fourcc not in (b"VP8X", b"EXIF", b"XMP ", b"ICCP"):
            body.extend(riff_chunk(fourcc, payload))
    body.extend(riff_chunk(b"EXIF", build_rich_exif(orientation=8)))
    body.extend(riff_chunk(b"XMP ", b"<x:xmpmeta>WebP XMP</x:xmpmeta>"))

    out = b"RIFF" + struct.pack("<I", len(body)) + bytes(body)
    path.write_bytes(out)


def run_cmd(args: list[str]) -> subprocess.CompletedProcess[str]:
    res = subprocess.run(args, capture_output=True, text=True)
    if res.returncode != 0:
        raise RuntimeError(f"Command failed ({res.returncode}): {args}\nSTDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}")
    return res


def assert_pixels_equal(p1: Path, p2: Path, label: str) -> None:
    im1 = Image.open(p1).convert("RGBA")
    im2 = Image.open(p2).convert("RGBA")
    assert im1.size == im2.size, f"{label}: size mismatch {im1.size} vs {im2.size}"
    b1, b2 = im1.tobytes(), im2.tobytes()
    assert b1 == b2, f"{label}: pixel buffer mismatch ({len(b1)} bytes)"


def main() -> int:
    if len(sys.argv) < 2:
        print(f"Usage: {sys.argv[0]} <path-to-lumen-binary>", file=sys.stderr)
        return 2
    lumen = sys.argv[1]
    run_bench = "--bench" in sys.argv[2:]

    with tempfile.TemporaryDirectory(prefix="lumen-verify-") as td:
        tmp = Path(td)
        jpg = tmp / "sample_meta.jpg"
        png = tmp / "sample_meta.png"
        webp = tmp / "sample_meta.webp"
        bad = tmp / "corrupt.jpg"

        make_jpeg_with_metadata(jpg, 640, 480, orientation=6)
        make_png_with_metadata(png, 320, 240)
        make_webp_with_metadata(webp, 320, 240)
        bad.write_bytes(b"\xFF\xD8\xFF\xE1\x00\x99trunc")

        for label, src in [("JPEG", jpg), ("PNG", png), ("WebP", webp)]:
            meta_before = run_cmd([lumen, "--metadata", str(src)]).stdout
            assert "GPS" in meta_before and "PRESENT" in meta_before, f"{label}: GPS not detected before strip:\n{meta_before}"

            stripped = tmp / f"stripped_{src.name}"
            strip_out = run_cmd([lumen, "--strip-metadata", "--output", str(stripped), str(src)]).stdout
            print(f"[{label} strip --keep-icc=default] {strip_out.strip()}")

            meta_after = run_cmd([lumen, "--metadata", str(stripped)]).stdout
            assert "PRESENT (privacy-sensitive)" not in meta_after, f"{label}: GPS still present after strip!\n{meta_after}"
            assert "XMP:" not in meta_after or "XMP: none" in meta_after, f"{label}: XMP still present!\n{meta_after}"
            assert "IPTC:" not in meta_after or "IPTC: none" in meta_after, f"{label}: IPTC still present!\n{meta_after}"

            assert_pixels_equal(src, stripped, f"{label} lossless strip")

            # Also test stripping without ICC
            stripped_noicc = tmp / f"stripped_noicc_{src.name}"
            strip_out2 = run_cmd([lumen, "--strip-metadata", "--output", str(stripped_noicc), "--no-keep-icc", str(src)]).stdout
            meta_noicc = run_cmd([lumen, "--metadata", str(stripped_noicc)]).stdout
            assert "ICC Profile: none" in meta_noicc, f"{label}: ICC still present with --no-keep-icc!\n{meta_noicc}"
            assert_pixels_equal(src, stripped_noicc, f"{label} strip no-icc")

        # Test JPEG --keep-orientation
        jpg_keep_ori = tmp / "keep_ori.jpg"
        run_cmd([lumen, "--strip-metadata", "--keep-orientation", "--output", str(jpg_keep_ori), str(jpg)])
        meta_ori = run_cmd([lumen, "--metadata", str(jpg_keep_ori)]).stdout
        assert "Orientation: 6" in meta_ori, f"JPEG keep-orientation failed:\n{meta_ori}"
        assert "PRESENT (privacy-sensitive)" not in meta_ori, f"JPEG keep-orientation leaked GPS!\n{meta_ori}"
        assert_pixels_equal(jpg, jpg_keep_ori, "JPEG keep-orientation")

        # Corrupt input must fail cleanly without modifying file
        orig_bad = bad.read_bytes()
        res = subprocess.run([lumen, "--strip-metadata", str(bad)], capture_output=True, text=True)
        assert res.returncode != 0, "Corrupt JPEG should have failed stripping"
        assert bad.read_bytes() == orig_bad, "Corrupt JPEG was modified!"

        if run_bench:
            bench_jpg = tmp / "bench_4000x3000.jpg"
            bench_png = tmp / "bench_4000x3000.png"
            bench_webp = tmp / "bench_4000x3000.webp"
            make_jpeg_with_metadata(bench_jpg, 4000, 3000, orientation=1)
            make_png_with_metadata(bench_png, 4000, 3000)
            make_webp_with_metadata(bench_webp, 4000, 3000)
            for label, fpath in [("JPEG 4000x3000", bench_jpg), ("PNG 4000x3000", bench_png), ("WebP 4000x3000", bench_webp)]:
                out = run_cmd([lumen, "--benchmark", str(fpath), "10"]).stdout
                print(f"=== BENCHMARK {label} ===\n{out.strip()}")

        print("ALL ROUNDTRIP VERIFICATION CHECKS PASSED")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
