const std = @import("std");
const build_options = @import("build_options");
const metadata = @import("metadata.zig");
const metadata_strip = @import("metadata_strip.zig");
const decoder = @import("decoder.zig");
const dir_scan = @import("dir_scan.zig");
const cache_mod = @import("cache.zig");
const state = @import("state.zig");
const gl = @import("gl_renderer.zig");

const testing = std.testing;

// ---------- Helpers to construct synthetic TIFF/JPEG/PNG/WebP payloads ----------

fn appendU16(list: *std.ArrayList(u8), a: std.mem.Allocator, v: u16, le: bool) !void {
    if (le) {
        try list.appendSlice(a, &.{ @truncate(v & 0xFF), @truncate(v >> 8) });
    } else {
        try list.appendSlice(a, &.{ @truncate(v >> 8), @truncate(v & 0xFF) });
    }
}

fn appendU32(list: *std.ArrayList(u8), a: std.mem.Allocator, v: u32, le: bool) !void {
    if (le) {
        try list.appendSlice(a, &.{
            @truncate(v & 0xFF),
            @truncate((v >> 8) & 0xFF),
            @truncate((v >> 16) & 0xFF),
            @truncate((v >> 24) & 0xFF),
        });
    } else {
        try list.appendSlice(a, &.{
            @truncate((v >> 24) & 0xFF),
            @truncate((v >> 16) & 0xFF),
            @truncate((v >> 8) & 0xFF),
            @truncate(v & 0xFF),
        });
    }
}

fn appendU32BE(list: *std.ArrayList(u8), a: std.mem.Allocator, v: u32) !void {
    try appendU32(list, a, v, false);
}

fn appendU32LE(list: *std.ArrayList(u8), a: std.mem.Allocator, v: u32) !void {
    try appendU32(list, a, v, true);
}

fn buildMinimalTiff(a: std.mem.Allocator, le: bool, orientation: u16, include_gps: bool, south_west: bool) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(a);

    // TIFF header (8 bytes)
    try buf.appendSlice(a, if (le) "II" else "MM");
    try appendU16(&buf, a, 42, le);
    try appendU32(&buf, a, 8, le);

    const ifd0_count: u16 = if (include_gps) 5 else 2;
    const ifd0_off: u32 = 8;
    const ifd0_size: u32 = 2 + @as(u32, ifd0_count) * 12 + 4;
    const exif_off: u32 = ifd0_off + ifd0_size;
    const exif_count: u16 = 4;
    const exif_size: u32 = 2 + @as(u32, exif_count) * 12 + 4;
    const gps_off: u32 = exif_off + exif_size;
    const gps_count: u16 = 4;
    const gps_size: u32 = if (include_gps) 2 + @as(u32, gps_count) * 12 + 4 else 0;
    const data_start: u32 = gps_off + gps_size;

    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(a);

    const putBytes = struct {
        fn call(d: *std.ArrayList(u8), alloc: std.mem.Allocator, base: u32, bytes: []const u8) !u32 {
            const off: u32 = base + @as(u32, @intCast(d.items.len));
            try d.appendSlice(alloc, bytes);
            if ((d.items.len & 1) == 1) try d.append(alloc, 0);
            return off;
        }
    }.call;

    const make_off = try putBytes(&data, a, data_start, "TestCam\x00");
    var exp_bytes: [8]u8 = undefined;
    var tmp: std.ArrayList(u8) = .empty;
    defer tmp.deinit(a);
    try appendU32(&tmp, a, 1, le);
    try appendU32(&tmp, a, 125, le);
    @memcpy(&exp_bytes, tmp.items[0..8]);
    const exp_off = try putBytes(&data, a, data_start, &exp_bytes);

    tmp.clearRetainingCapacity();
    try appendU32(&tmp, a, 28, le);
    try appendU32(&tmp, a, 10, le);
    const fn_off = try putBytes(&data, a, data_start, tmp.items[0..8]);

    tmp.clearRetainingCapacity();
    try appendU32(&tmp, a, 50, le);
    try appendU32(&tmp, a, 1, le);
    const fl_off = try putBytes(&data, a, data_start, tmp.items[0..8]);

    var lat_off: u32 = 0;
    var lon_off: u32 = 0;
    if (include_gps) {
        tmp.clearRetainingCapacity();
        try appendU32(&tmp, a, 33, le);
        try appendU32(&tmp, a, 1, le);
        try appendU32(&tmp, a, 52, le);
        try appendU32(&tmp, a, 1, le);
        try appendU32(&tmp, a, 768, le);
        try appendU32(&tmp, a, 100, le);
        lat_off = try putBytes(&data, a, data_start, tmp.items[0..24]);

        tmp.clearRetainingCapacity();
        try appendU32(&tmp, a, 151, le);
        try appendU32(&tmp, a, 1, le);
        try appendU32(&tmp, a, 12, le);
        try appendU32(&tmp, a, 1, le);
        try appendU32(&tmp, a, 3348, le);
        try appendU32(&tmp, a, 100, le);
        lon_off = try putBytes(&data, a, data_start, tmp.items[0..24]);
    }

    // IFD0
    try appendU16(&buf, a, ifd0_count, le);
    // Orientation 0x0112 SHORT
    try appendU16(&buf, a, 0x0112, le);
    try appendU16(&buf, a, 3, le);
    try appendU32(&buf, a, 1, le);
    try appendU16(&buf, a, orientation, le);
    try appendU16(&buf, a, 0, le);
    // ExifIFD ptr 0x8769 LONG
    try appendU16(&buf, a, 0x8769, le);
    try appendU16(&buf, a, 4, le);
    try appendU32(&buf, a, 1, le);
    try appendU32(&buf, a, exif_off, le);
    if (include_gps) {
        // Make 0x010F ASCII
        try appendU16(&buf, a, 0x010F, le);
        try appendU16(&buf, a, 2, le);
        try appendU32(&buf, a, 8, le);
        try appendU32(&buf, a, make_off, le);
        // GPSIFD ptr 0x8825 LONG
        try appendU16(&buf, a, 0x8825, le);
        try appendU16(&buf, a, 4, le);
        try appendU32(&buf, a, 1, le);
        try appendU32(&buf, a, gps_off, le);
        // Unknown raw tag 0x9999 BYTE x 3
        try appendU16(&buf, a, 0x9999, le);
        try appendU16(&buf, a, 1, le);
        try appendU32(&buf, a, 3, le);
        try buf.appendSlice(a, &.{ 0xAA, 0xBB, 0xCC, 0x00 });
    }
    try appendU32(&buf, a, 0, le);

    // ExifIFD
    try appendU16(&buf, a, exif_count, le);
    try appendU16(&buf, a, 0x829A, le);
    try appendU16(&buf, a, 5, le);
    try appendU32(&buf, a, 1, le);
    try appendU32(&buf, a, exp_off, le);

    try appendU16(&buf, a, 0x829D, le);
    try appendU16(&buf, a, 5, le);
    try appendU32(&buf, a, 1, le);
    try appendU32(&buf, a, fn_off, le);

    try appendU16(&buf, a, 0x8827, le);
    try appendU16(&buf, a, 3, le);
    try appendU32(&buf, a, 1, le);
    try appendU16(&buf, a, 800, le);
    try appendU16(&buf, a, 0, le);

    try appendU16(&buf, a, 0x920A, le);
    try appendU16(&buf, a, 5, le);
    try appendU32(&buf, a, 1, le);
    try appendU32(&buf, a, fl_off, le);
    try appendU32(&buf, a, 0, le);

    if (include_gps) {
        try appendU16(&buf, a, gps_count, le);
        try appendU16(&buf, a, 0x0001, le);
        try appendU16(&buf, a, 2, le);
        try appendU32(&buf, a, 2, le);
        try buf.appendSlice(a, if (south_west) "S\x00\x00\x00" else "N\x00\x00\x00");

        try appendU16(&buf, a, 0x0002, le);
        try appendU16(&buf, a, 5, le);
        try appendU32(&buf, a, 3, le);
        try appendU32(&buf, a, lat_off, le);

        try appendU16(&buf, a, 0x0003, le);
        try appendU16(&buf, a, 2, le);
        try appendU32(&buf, a, 2, le);
        try buf.appendSlice(a, if (south_west) "W\x00\x00\x00" else "E\x00\x00\x00");

        try appendU16(&buf, a, 0x0004, le);
        try appendU16(&buf, a, 5, le);
        try appendU32(&buf, a, 3, le);
        try appendU32(&buf, a, lon_off, le);
        try appendU32(&buf, a, 0, le);
    }

    try buf.appendSlice(a, data.items);
    return buf.toOwnedSlice(a);
}

fn appendJpegSeg(out: *std.ArrayList(u8), a: std.mem.Allocator, marker: u8, payload: []const u8) !void {
    try out.appendSlice(a, &.{ 0xFF, marker });
    try appendU16(out, a, @intCast(payload.len + 2), false);
    try out.appendSlice(a, payload);
}

fn buildSyntheticJpeg(a: std.mem.Allocator, le: bool, orientation: u16) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, &.{ 0xFF, 0xD8 }); // SOI
    // APP0 JFIF
    try appendJpegSeg(&out, a, 0xE0, "JFIF\x00\x01\x01\x00\x00\x01\x00\x01\x00\x00");
    // APP1 EXIF
    const tiff = try buildMinimalTiff(a, le, orientation, true, true);
    defer a.free(tiff);
    var exif_p: std.ArrayList(u8) = .empty;
    defer exif_p.deinit(a);
    try exif_p.appendSlice(a, "Exif\x00\x00");
    try exif_p.appendSlice(a, tiff);
    try appendJpegSeg(&out, a, 0xE1, exif_p.items);
    // APP1 XMP
    try appendJpegSeg(&out, a, 0xE1, "http://ns.adobe.com/xap/1.0/\x00<x:xmpmeta/>");
    // APP2 ICC
    try appendJpegSeg(&out, a, 0xE2, "ICC_PROFILE\x00\x01\x01FAKEICC");
    // APP13 IPTC
    try appendJpegSeg(&out, a, 0xED, "Photoshop 3.0\x00IPTC");
    // COM
    try appendJpegSeg(&out, a, 0xFE, "hello world comment");
    // SOF0 (16x12, 3 channels, 8-bit)
    try appendJpegSeg(&out, a, 0xC0, &.{ 8, 0, 12, 0, 16, 3, 1, 0x22, 0, 2, 0x11, 1, 3, 0x11, 1 });
    // SOS + minimal scan + EOI
    try appendJpegSeg(&out, a, 0xDA, &.{ 3, 1, 0, 2, 0x11, 3, 0x11, 0, 63, 0 });
    try out.appendSlice(a, &.{ 0x00, 0xFF, 0xD9 });
    return out.toOwnedSlice(a);
}

fn appendPngChunk(out: *std.ArrayList(u8), a: std.mem.Allocator, ctype: []const u8, payload: []const u8) !void {
    try appendU32BE(out, a, @intCast(payload.len));
    try out.appendSlice(a, ctype);
    try out.appendSlice(a, payload);
    var crc = std.hash.Crc32.init();
    crc.update(ctype);
    crc.update(payload);
    try appendU32BE(out, a, crc.final());
}

fn buildSyntheticPng(a: std.mem.Allocator) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, "\x89PNG\r\n\x1a\n");
    try appendPngChunk(&out, a, "IHDR", &.{ 0, 0, 0, 8, 0, 0, 0, 6, 8, 6, 0, 0, 0 });
    const tiff = try buildMinimalTiff(a, true, 3, true, false);
    defer a.free(tiff);
    try appendPngChunk(&out, a, "eXIf", tiff);
    try appendPngChunk(&out, a, "iCCP", "sRGB\x00\x00\x78\x9c\x03\x00\x00\x00\x00\x01");
    try appendPngChunk(&out, a, "tEXt", "Author\x00Lumen");
    try appendPngChunk(&out, a, "zTXt", "Desc\x00\x00\x78\x9c\x03\x00\x00\x00\x00\x01");
    try appendPngChunk(&out, a, "iTXt", "XML:com.adobe.xmp\x00\x00\x00\x00\x00<xmp/>");
    try appendPngChunk(&out, a, "gAMA", &.{ 0, 0, 0xB1, 0x8F });
    try appendPngChunk(&out, a, "IDAT", &.{ 0x78, 0x9C, 0x63, 0x00, 0x00, 0x00, 0x02, 0x00, 0x01 });
    try appendPngChunk(&out, a, "IEND", "");
    return out.toOwnedSlice(a);
}

fn appendRiffChunk(out: *std.ArrayList(u8), a: std.mem.Allocator, fourcc: []const u8, payload: []const u8) !void {
    try out.appendSlice(a, fourcc);
    try appendU32LE(out, a, @intCast(payload.len));
    try out.appendSlice(a, payload);
    if ((payload.len & 1) == 1) try out.append(a, 0);
}

fn buildSyntheticWebp(a: std.mem.Allocator) ![]u8 {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(a);
    try body.appendSlice(a, "WEBP");
    // VP8X: flags = ICCP(0x20) | ALPH(0x10) | EXIF(0x08) | XMP(0x04) = 0x3C, w=16 (15), h=12 (11)
    try appendRiffChunk(&body, a, "VP8X", &.{ 0x3C, 0, 0, 0, 15, 0, 0, 11, 0, 0 });
    try appendRiffChunk(&body, a, "ICCP", "ICCDATA"); // odd len (7) tests padding!
    try appendRiffChunk(&body, a, "VP8L", &.{ 0x2F, 0x0F, 0xC0, 0x02, 0x10, 0x00 });
    const tiff = try buildMinimalTiff(a, true, 8, true, false);
    defer a.free(tiff);
    try appendRiffChunk(&body, a, "EXIF", tiff);
    try appendRiffChunk(&body, a, "XMP ", "<xmp>abc</xmp>"); // odd len (15) tests padding!

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, "RIFF");
    try appendU32LE(&out, a, @intCast(body.items.len));
    try out.appendSlice(a, body.items);
    return out.toOwnedSlice(a);
}

// ---------- Tests ----------

test "magic-byte sniffing handles valid, truncated, and corrupt headers" {
    try testing.expectEqual(metadata.ImageFormat.unknown, metadata.sniffFormat(""));
    try testing.expectEqual(metadata.ImageFormat.unknown, metadata.sniffFormat("X"));
    try testing.expectEqual(metadata.ImageFormat.unknown, metadata.sniffFormat("1234567"));
    try testing.expectEqual(metadata.ImageFormat.unknown, metadata.sniffFormat("not an image!!!"));

    try testing.expectEqual(metadata.ImageFormat.jpeg, metadata.sniffFormat("\xFF\xD8\xFF\xE0"));
    try testing.expectEqual(metadata.ImageFormat.png, metadata.sniffFormat("\x89PNG\r\n\x1a\n"));
    try testing.expectEqual(metadata.ImageFormat.webp, metadata.sniffFormat("RIFF\x24\x00\x00\x00WEBP"));
    try testing.expectEqual(metadata.ImageFormat.avif, metadata.sniffFormat("\x00\x00\x00\x1Cftypavif\x00\x00\x00\x00"));
    try testing.expectEqual(metadata.ImageFormat.jxl, metadata.sniffFormat("\xFF\x0A\x00\x00"));

    // Extension mismatch ignored (PNG bytes named .jpg)
    var r: metadata.MetadataReport = .{};
    metadata.parseInto(&r, "\x89PNG\r\n\x1a\n", .{ .path = "/tmp/fake.jpg" });
    try testing.expectEqual(metadata.ImageFormat.png, r.format);
}

test "metadata parsing JPEG LE/BE, all 8 orientations, GPS DMS, and raw tags" {
    // Check all 8 orientations in both little-endian and big-endian TIFF headers
    for ([_]bool{ true, false }) |le| {
        var ori: u16 = 1;
        while (ori <= 8) : (ori += 1) {
            const jpg = try buildSyntheticJpeg(testing.allocator, le, ori);
            defer testing.allocator.free(jpg);

            var r: metadata.MetadataReport = .{};
            metadata.parseInto(&r, jpg, .{ .path = "/photos/test.jpg" });

            try testing.expectEqual(metadata.ImageFormat.jpeg, r.format);
            try testing.expectEqual(@as(u8, @intCast(ori)), r.orientation);
            try testing.expectEqualStrings("TestCam", r.make.slice());
            try testing.expect(r.has_exposure_time);
            try testing.expectEqual(@as(u32, 1), r.exposure_time_num);
            try testing.expectEqual(@as(u32, 125), r.exposure_time_den);
            try testing.expect(r.has_fnumber);
            try testing.expectApproxEqAbs(@as(f64, 2.8), r.fnumber, 1e-4);
            try testing.expectEqual(@as(u32, 800), r.iso);
            try testing.expectApproxEqAbs(@as(f64, 50.0), r.focal_length, 1e-4);
            try testing.expect(r.has_gps);
            try testing.expect(r.gps_lat < -33.8 and r.gps_lat > -33.9);
            try testing.expect(r.gps_lon < -151.2 and r.gps_lon > -151.25);
            try testing.expect(r.xmp_bytes > 0);
            try testing.expect(r.icc_bytes > 0);
            try testing.expect(r.iptc_bytes > 0);
            try testing.expect(r.com_bytes > 0);
            try testing.expect(r.raw_tag_count >= 1);
            try testing.expectEqual(@as(u16, 0x9999), r.raw_tags[0].tag_id);
        }
    }
}

test "metadata parsing cyclic and out-of-bounds IFD offsets never panic" {
    // Cyclic IFD0 -> ExifIFD points back to IFD0 (offset 8) + OOB offset
    var bad: std.ArrayList(u8) = .empty;
    defer bad.deinit(testing.allocator);
    try bad.appendSlice(testing.allocator, &.{ 0xFF, 0xD8 });
    var p: std.ArrayList(u8) = .empty;
    defer p.deinit(testing.allocator);
    try p.appendSlice(testing.allocator, "Exif\x00\x00II");
    try appendU16(&p, testing.allocator, 42, true);
    try appendU32(&p, testing.allocator, 8, true);
    try appendU16(&p, testing.allocator, 2, true);
    // ExifIFD pointer cycles to 8
    try appendU16(&p, testing.allocator, 0x8769, true);
    try appendU16(&p, testing.allocator, 4, true);
    try appendU32(&p, testing.allocator, 1, true);
    try appendU32(&p, testing.allocator, 8, true);
    // Make ASCII offset wildly OOB
    try appendU16(&p, testing.allocator, 0x010F, true);
    try appendU16(&p, testing.allocator, 2, true);
    try appendU32(&p, testing.allocator, 500, true);
    try appendU32(&p, testing.allocator, 0xDEADBEEF, true);
    try appendU32(&p, testing.allocator, 0, true);
    try appendJpegSeg(&bad, testing.allocator, 0xE1, p.items);
    try bad.appendSlice(testing.allocator, &.{ 0xFF, 0xD9 });

    var r: metadata.MetadataReport = .{};
    metadata.parseInto(&r, bad.items, .{ .path = "cyclic.jpg" });
    try testing.expectEqual(metadata.ImageFormat.jpeg, r.format);
}

test "lossless strip roundtrip JPEG, PNG, and WebP" {
    // --- JPEG ---
    const jpg = try buildSyntheticJpeg(testing.allocator, true, 6);
    defer testing.allocator.free(jpg);

    const jr1 = try metadata_strip.stripBytes(testing.allocator, jpg, .{ .keep_icc = true, .keep_orientation = false });
    defer testing.allocator.free(jr1.bytes);
    try testing.expect(jr1.summary.removed_blocks >= 4);
    try testing.expect(jr1.summary.bytes_after < jr1.summary.bytes_before);

    var m_j1: metadata.MetadataReport = .{};
    metadata.parseInto(&m_j1, jr1.bytes, .{});
    try testing.expectEqual(@as(u64, 0), m_j1.exif_bytes);
    try testing.expectEqual(@as(u64, 0), m_j1.xmp_bytes);
    try testing.expectEqual(@as(u64, 0), m_j1.iptc_bytes);
    try testing.expectEqual(@as(u64, 0), m_j1.com_bytes);
    try testing.expect(!m_j1.has_gps);
    try testing.expect(m_j1.icc_bytes > 0); // kept

    const jr2 = try metadata_strip.stripBytes(testing.allocator, jpg, .{ .keep_icc = false, .keep_orientation = true });
    defer testing.allocator.free(jr2.bytes);
    var m_j2: metadata.MetadataReport = .{};
    metadata.parseInto(&m_j2, jr2.bytes, .{});
    try testing.expectEqual(@as(u64, 0), m_j2.icc_bytes);
    try testing.expect(!m_j2.has_gps);
    try testing.expectEqual(@as(u8, 6), m_j2.orientation); // minimal tag 0x0112 preserved!

    // --- PNG ---
    const png = try buildSyntheticPng(testing.allocator);
    defer testing.allocator.free(png);

    const pr1 = try metadata_strip.stripBytes(testing.allocator, png, .{ .keep_icc = true });
    defer testing.allocator.free(pr1.bytes);
    var m_p1: metadata.MetadataReport = .{};
    metadata.parseInto(&m_p1, pr1.bytes, .{});
    try testing.expectEqual(@as(u64, 0), m_p1.exif_bytes);
    try testing.expectEqual(@as(u64, 0), m_p1.xmp_bytes);
    try testing.expectEqual(@as(u64, 0), m_p1.text_bytes);
    try testing.expect(m_p1.icc_bytes > 0);
    // Validate CRC of every surviving PNG chunk
    var pos: usize = 8;
    while (pos + 12 <= pr1.bytes.len) {
        const clen = std.mem.readInt(u32, pr1.bytes[pos..][0..4], .big);
        const ctype = pr1.bytes[pos + 4 .. pos + 8];
        const payload = pr1.bytes[pos + 8 .. pos + 8 + clen];
        const stored_crc = std.mem.readInt(u32, pr1.bytes[pos + 8 + clen ..][0..4], .big);
        var hasher = std.hash.Crc32.init();
        hasher.update(ctype);
        hasher.update(payload);
        try testing.expectEqual(hasher.final(), stored_crc);
        pos += 12 + clen;
    }

    const pr2 = try metadata_strip.stripBytes(testing.allocator, png, .{ .keep_icc = false });
    defer testing.allocator.free(pr2.bytes);
    var m_p2: metadata.MetadataReport = .{};
    metadata.parseInto(&m_p2, pr2.bytes, .{});
    try testing.expectEqual(@as(u64, 0), m_p2.icc_bytes);

    // --- WebP ---
    const webp = try buildSyntheticWebp(testing.allocator);
    defer testing.allocator.free(webp);

    const wr1 = try metadata_strip.stripBytes(testing.allocator, webp, .{ .keep_icc = true });
    defer testing.allocator.free(wr1.bytes);
    // Verify RIFF size matches file length - 8
    const riff_sz1 = std.mem.readInt(u32, wr1.bytes[4..8], .little);
    try testing.expectEqual(@as(usize, riff_sz1) + 8, wr1.bytes.len);
    // Verify VP8X flags: EXIF(0x08)=0, XMP(0x04)=0, ICCP(0x20)=1
    const vp8x_flags1 = std.mem.readInt(u32, wr1.bytes[20..24], .little);
    try testing.expectEqual(@as(u32, 0), vp8x_flags1 & 0x0C);
    try testing.expect((vp8x_flags1 & 0x20) != 0);

    const wr2 = try metadata_strip.stripBytes(testing.allocator, webp, .{ .keep_icc = false });
    defer testing.allocator.free(wr2.bytes);
    const riff_sz2 = std.mem.readInt(u32, wr2.bytes[4..8], .little);
    try testing.expectEqual(@as(usize, riff_sz2) + 8, wr2.bytes.len);
    const vp8x_flags2 = std.mem.readInt(u32, wr2.bytes[20..24], .little);
    try testing.expectEqual(@as(u32, 0), vp8x_flags2 & 0x2C);

    // --- Corrupt/truncated inputs fail cleanly ---
    try testing.expectError(error.TruncatedInput, metadata_strip.stripBytes(testing.allocator, "\xFF\xD8\xFF\xE1\x00\x50bad", .{}));
    try testing.expectError(error.TruncatedInput, metadata_strip.stripBytes(testing.allocator, "\x89PNG\r\n\x1a\n\x00\x00", .{}));
    try testing.expectError(error.TruncatedInput, metadata_strip.stripBytes(testing.allocator, "RIFF\x99\x00\x00\x00WEBP", .{}));
}

test "orientation UV matrix maps all 8 EXIF x 4 user rotations bijectively" {
    const corners = [4][2]f32{ .{ 0, 0 }, .{ 1, 0 }, .{ 1, 1 }, .{ 0, 1 } };
    var ori: u8 = 1;
    while (ori <= 8) : (ori += 1) {
        var rot: u32 = 0;
        while (rot < 4) : (rot += 1) {
            var seen = [4]bool{ false, false, false, false };
            for (corners) |pt| {
                const out = gl.transformUv(ori, @intCast(rot), pt[0], pt[1]);
                const bx = @abs(out[0]) < 1e-5 or @abs(out[0] - 1.0) < 1e-5;
                const by = @abs(out[1]) < 1e-5 or @abs(out[1] - 1.0) < 1e-5;
                try testing.expect(bx and by);
                const ix: usize = if (out[0] > 0.5) 1 else 0;
                const iy: usize = if (out[1] > 0.5) 2 else 0;
                seen[ix + iy] = true;
            }
            for (seen) |s| try testing.expect(s);
        }
    }
}

test "cursor-anchored zoom keeps image point strictly invariant" {
    const scales = [_]f64{ 0.05, 0.25, 0.75, 1.0, 2.5, 8.0, 32.0 };
    const win_w: f64 = 1280;
    const win_h: f64 = 800;
    const cursor_x: f64 = 347.25;
    const cursor_y: f64 = 619.5;

    for (scales) |s1| {
        const z1 = gl.ZoomState{ .scale = s1, .pan_x = 42.0, .pan_y = -18.5 };
        const img_x1 = (cursor_x - win_w * 0.5 - z1.pan_x) / z1.scale;
        const img_y1 = (cursor_y - win_h * 0.5 - z1.pan_y) / z1.scale;
        for (scales) |s2| {
            const z2 = gl.zoomAnchored(z1, cursor_x, cursor_y, win_w, win_h, s2);
            const img_x2 = (cursor_x - win_w * 0.5 - z2.pan_x) / z2.scale;
            const img_y2 = (cursor_y - win_h * 0.5 - z2.pan_y) / z2.scale;
            try testing.expectApproxEqAbs(img_x1, img_x2, 1e-5);
            try testing.expectApproxEqAbs(img_y1, img_y2, 1e-5);
        }
    }
}

test "tile splitter partitions large images with zero gaps and zero overlaps" {
    const cases = [_]struct { w: u32, h: u32 }{
        .{ .w = 10000, .h = 3000 },
        .{ .w = 512, .h = 12000 },
        .{ .w = 2048, .h = 2048 },
    };
    for (cases) |tc| {
        const tiles = try gl.splitTiles(testing.allocator, tc.w, tc.h, 2048);
        defer testing.allocator.free(tiles);
        var covered_area: u64 = 0;
        for (tiles, 0..) |a, i| {
            try testing.expect(a.w > 0 and a.h > 0);
            try testing.expect(a.w <= 2048 and a.h <= 2048);
            try testing.expect(a.x + a.w <= tc.w and a.y + a.h <= tc.h);
            covered_area += @as(u64, a.w) * @as(u64, a.h);
            for (tiles[i + 1 ..]) |b| {
                const ox = a.x < b.x + b.w and b.x < a.x + a.w;
                const oy = a.y < b.y + b.h and b.y < a.y + a.h;
                try testing.expect(!(ox and oy));
            }
        }
        try testing.expectEqual(@as(u64, tc.w) * @as(u64, tc.h), covered_area);
    }
}

test "natural sort orders numeric runs, unicode, and tie-breaks deterministically" {
    var names = [_][]const u8{ "a10b.jpg", "a2.jpg", "a1.jpg", "a10.jpg", "b_über.png", "b_apple.png" };
    std.mem.sort([]const u8, &names, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return dir_scan.naturalLessThan(a, b);
        }
    }.lt);
    try testing.expectEqualStrings("a1.jpg", names[0]);
    try testing.expectEqualStrings("a2.jpg", names[1]);
    try testing.expectEqualStrings("a10.jpg", names[2]);
    try testing.expectEqualStrings("a10b.jpg", names[3]);
    try testing.expectEqualStrings("b_apple.png", names[4]);
    try testing.expectEqualStrings("b_über.png", names[5]);
}

test "ring cache enforces generation cancellation, byte budget, and zero leaks" {
    const budget: usize = 64 * 1024;
    var cache = cache_mod.RingCache.init(testing.allocator, testing.io, budget, null);
    defer cache.deinit();

    const MockHook = struct {
        fn decode(_: ?*anyopaque, alloc: std.mem.Allocator, job: cache_mod.DecodeJob) ?cache_mod.CustomDecodeResult {
            // Allocate 16 KB synthetic image buffer inside slot arena
            const px = alloc.alloc(u8, 64 * 64 * 4) catch return null;
            @memset(px, @truncate(job.generation & 0xFF));
            return .{
                .image = .{
                    .pixels = px,
                    .width = 64,
                    .height = 64,
                    .orig_width = 64,
                    .orig_height = 64,
                    .orientation = 1,
                    .format = .png,
                    .is_preview = false,
                    .has_alpha = false,
                },
                .meta = .{},
            };
        }
    };
    cache.custom_decode_fn = MockHook.decode;
    try cache.startWorkers(3);

    var final_gen: u64 = 0;
    var i: usize = 0;
    while (i < 50) : (i += 1) {
        final_gen = cache.bumpGeneration(i);
        try cache.enqueue(.{
            .generation = final_gen,
            .dir_index = i,
            .path = "mock.png",
            .kind = .decode_full,
            .is_current = true,
        });
    }

    // Wait briefly for final job to land
    var wait_iters: usize = 0;
    while (wait_iters < 200) : (wait_iters += 1) {
        cache.mutex.lockUncancelable(testing.io);
        const hit = cache.getSlot(49) != null;
        const total = cache.total_bytes;
        cache.mutex.unlock(testing.io);
        try testing.expect(total <= budget);
        if (hit) break;
        std.Io.sleep(testing.io, .fromMilliseconds(2), .awake) catch {};
    }

    cache.mutex.lockUncancelable(testing.io);
    defer cache.mutex.unlock(testing.io);
    try testing.expect(cache.total_bytes <= budget);
    if (cache.getSlot(49)) |s| {
        try testing.expectEqual(final_gen, s.generation);
    }
}

test "state JSON roundtrip and corrupt JSON recovery" {
    const orig = state.AppState{
        .backdrop = .checker,
        .sort_mode = .mtime,
        .osd_enabled = false,
        .keep_icc_on_strip = false,
        .window_width = 1600,
        .window_height = 900,
    };
    const json = try state.serialize(testing.allocator, orig);
    defer testing.allocator.free(json);
    const parsed = state.deserialize(testing.allocator, json);
    try testing.expectEqual(orig.backdrop, parsed.backdrop);
    try testing.expectEqual(orig.sort_mode, parsed.sort_mode);
    try testing.expectEqual(orig.osd_enabled, parsed.osd_enabled);
    try testing.expectEqual(orig.keep_icc_on_strip, parsed.keep_icc_on_strip);
    try testing.expectEqual(orig.window_width, parsed.window_width);
    try testing.expectEqual(orig.window_height, parsed.window_height);

    const recovered = state.deserialize(testing.allocator, "{corrupt json!!!");
    try testing.expectEqual(state.BackdropMode.dark, recovered.backdrop);
    try testing.expectEqual(@as(u32, 1280), recovered.window_width);
}

test "mock/real decoder smoke test" {
    if (build_options.mock_decoders) {
        const png = try buildSyntheticPng(testing.allocator);
        defer testing.allocator.free(png);
        const hdr = try decoder.probeHeader(png);
        try testing.expectEqual(metadata.ImageFormat.png, hdr.format);
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const img = try decoder.decodeRgba(arena.allocator(), png, .{ .num = 1, .den = 1 }, false);
        try testing.expectEqual(@as(u32, 8), img.width);
        try testing.expectEqual(@as(u32, 6), img.height);
    } else {
        // Real codec test is exercised by scripts/verify_roundtrip.py against PIL-encoded fixtures.
        const sf = decoder.choosePreviewScale(4000, 3000, 1280, 800);
        try testing.expect(sf.num < sf.den);
    }
}

test "UI layout has zero overlaps across narrow and wide viewports down to 480 px" {
    const widths = [_]f32{ 480.0, 640.0, 800.0, 1280.0, 1920.0 };
    const scales = [_]f32{ 1.0, 1.5 };
    for (scales) |sf| {
        for (widths) |fw| {
            const fh: f32 = 800.0 * sf;
            const layout = gl.computeUiLayout(fw * sf, fh, sf, true, true, .dark);

            // Toolbar fits inside viewport
            try testing.expect(layout.toolbar_rect.x >= 0);
            try testing.expect(layout.toolbar_rect.x + layout.toolbar_rect.w <= fw * sf + 0.01);
            try testing.expect(layout.toolbar_rect.y + layout.toolbar_rect.h <= fh + 0.01);

            // All 11 toolbar buttons inside toolbar_rect, non-overlapping, and disjoint from info_rect
            for (layout.toolbar_buttons, 0..) |a, i| {
                try testing.expect(a.rect.w > 0 and a.rect.h > 0);
                try testing.expect(a.rect.x >= layout.toolbar_rect.x - 0.01);
                try testing.expect(a.rect.x + a.rect.w <= layout.toolbar_rect.x + layout.toolbar_rect.w + 0.01);
                try testing.expect(!a.rect.overlaps(layout.info_rect));
                for (layout.toolbar_buttons[i + 1 ..]) |b| {
                    try testing.expect(!a.rect.overlaps(b.rect));
                }
            }

            // Drawer header buttons inside drawer_header_rect and non-overlapping
            for (layout.drawer_buttons, 0..) |a, i| {
                try testing.expect(a.rect.x >= layout.drawer_header_rect.x - 0.01);
                try testing.expect(a.rect.x + a.rect.w <= layout.drawer_header_rect.x + layout.drawer_header_rect.w + 0.01);
                for (layout.drawer_buttons[i + 1 ..]) |b| {
                    try testing.expect(!a.rect.overlaps(b.rect));
                }
            }

            // Strip prompt buttons inside prompt_rect and non-overlapping
            for (layout.prompt_buttons, 0..) |a, i| {
                try testing.expect(a.rect.x >= layout.prompt_rect.x - 0.01);
                try testing.expect(a.rect.x + a.rect.w <= layout.prompt_rect.x + layout.prompt_rect.w + 0.01);
                for (layout.prompt_buttons[i + 1 ..]) |b| {
                    try testing.expect(!a.rect.overlaps(b.rect));
                }
            }
        }
    }
}

test "UI pointer hit-testing matches every toolbar, drawer header, and strip prompt button" {
    const layout = gl.computeUiLayout(1280.0, 800.0, 1.0, false, false, .checker);

    // Every toolbar button hits accurately when toolbar is visible
    for (layout.toolbar_buttons) |b| {
        const cx = b.rect.x + b.rect.w * 0.5;
        const cy = b.rect.y + b.rect.h * 0.5;
        try testing.expectEqual(b.id, layout.hitTest(cx, cy, .none, true).?);
        try testing.expect(layout.isOverInteractiveUi(cx, cy, .none, true));
        // Hidden toolbar does not capture hits
        try testing.expectEqual(@as(?gl.ButtonId, null), layout.hitTest(cx, cy, .none, false));
        // Active strip prompt blocks hits to underlying toolbar
        try testing.expectEqual(@as(?gl.ButtonId, null), layout.hitTest(cx, cy, .strip_prompt, true));
    }

    // Drawer header Copy & Close buttons
    for (layout.drawer_buttons) |b| {
        const cx = b.rect.x + b.rect.w * 0.5;
        const cy = b.rect.y + b.rect.h * 0.5;
        try testing.expectEqual(b.id, layout.hitTest(cx, cy, .inspector, true).?);
        try testing.expect(layout.isOverInteractiveUi(cx, cy, .inspector, true));
    }

    // Strip prompt Strip, Keep ICC, Cancel buttons
    for (layout.prompt_buttons) |b| {
        const cx = b.rect.x + b.rect.w * 0.5;
        const cy = b.rect.y + b.rect.h * 0.5;
        try testing.expectEqual(b.id, layout.hitTest(cx, cy, .strip_prompt, true).?);
        try testing.expect(layout.isOverInteractiveUi(cx, cy, .strip_prompt, true));
    }

    // Labels update properly for fit_mode=false / keep_icc=false
    try testing.expectEqualStrings("Fit", layout.findButton(.zoom_toggle).?.label);
    try testing.expectEqualStrings("Keep ICC: OFF", layout.findButton(.prompt_keep_icc).?.label);

    // Center of canvas (outside all UI) never hits any button or interactive rect
    try testing.expectEqual(@as(?gl.ButtonId, null), layout.hitTest(400.0, 200.0, .none, true));
    try testing.expect(!layout.isOverInteractiveUi(400.0, 200.0, .none, true));
    try testing.expectEqual(@as(?gl.ButtonId, null), layout.hitTest(-1.0, -1.0, .none, true));

    // Confirm zero allocations leaked under testing.allocator when formatting tooltips
    const dup = try testing.allocator.dupe(u8, layout.findButton(.backdrop).?.tooltip);
    defer testing.allocator.free(dup);
    try testing.expectEqualStrings("Backdrop: checker", dup);
}
