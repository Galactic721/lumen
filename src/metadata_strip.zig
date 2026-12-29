const std = @import("std");
const metadata = @import("metadata.zig");

pub const StripOptions = struct {
    keep_icc: bool = true,
    keep_orientation: bool = false,
};

pub const StripSummary = struct {
    bytes_before: u64 = 0,
    bytes_after: u64 = 0,
    removed_blocks: u64 = 0,
    removed_bytes: u64 = 0,
};

pub const StripResult = struct {
    bytes: []u8,
    summary: StripSummary,
};

pub const StripError = error{
    UnsupportedFormat,
    CorruptInput,
    TruncatedInput,
    InvalidChecksum,
    OutOfMemory,
};

pub fn stripBytes(allocator: std.mem.Allocator, input: []const u8, options: StripOptions) StripError!StripResult {
    const fmt = metadata.sniffFormat(input);
    return switch (fmt) {
        .jpeg => stripJpeg(allocator, input, options),
        .png => stripPng(allocator, input, options),
        .webp => stripWebp(allocator, input, options),
        .avif, .jxl, .unknown => error.UnsupportedFormat,
    };
}

/// Losslessly strip metadata on disk via sibling temp file, fsync, permission preserve, and atomic rename.
pub fn stripFile(
    allocator: std.mem.Allocator,
    io: std.Io,
    input_path: []const u8,
    output_path_opt: ?[]const u8,
    options: StripOptions,
) !StripSummary {
    const src_file = try std.Io.Dir.cwd().openFile(io, input_path, .{ .mode = .read_only });
    const src_stat = try src_file.stat(io);
    const max_bytes: usize = 512 * 1024 * 1024;
    if (src_stat.size > max_bytes) {
        src_file.close(io);
        return error.FileTooBig;
    }
    const input = try allocator.alloc(u8, @intCast(src_stat.size));
    defer allocator.free(input);
    const got = try src_file.readPositionalAll(io, input, 0);
    src_file.close(io);
    if (got != input.len) return error.UnexpectedEof;

    const result = try stripBytes(allocator, input, options);
    defer allocator.free(result.bytes);

    const target_path = output_path_opt orelse input_path;
    const parent = std.fs.path.dirname(target_path) orelse ".";
    const base = std.fs.path.basename(target_path);

    var rand_bytes: [8]u8 = undefined;
    std.Io.random(io, &rand_bytes);
    const tmp_name = try std.fmt.allocPrint(allocator, ".{s}.lumen-tmp-{x}", .{ base, rand_bytes });
    defer allocator.free(tmp_name);
    const tmp_path = try std.fs.path.join(allocator, &.{ parent, tmp_name });
    defer allocator.free(tmp_path);

    const tmp_file = try std.Io.Dir.cwd().createFile(io, tmp_path, .{
        .truncate = true,
        .permissions = src_stat.permissions,
    });
    errdefer {
        tmp_file.close(io);
        std.Io.Dir.cwd().deleteFile(io, tmp_path) catch {};
    }

    try tmp_file.writeStreamingAll(io, result.bytes);
    tmp_file.setPermissions(io, src_stat.permissions) catch {};
    try tmp_file.sync(io);
    tmp_file.close(io);

    try std.Io.Dir.rename(std.Io.Dir.cwd(), tmp_path, std.Io.Dir.cwd(), target_path, io);
    return result.summary;
}

// ---------- JPEG lossless segment streamer ----------

fn readU16BE(b: []const u8) u16 {
    return (@as(u16, b[0]) << 8) | @as(u16, b[1]);
}

fn readU32BE(b: []const u8) u32 {
    return (@as(u32, b[0]) << 24) | (@as(u32, b[1]) << 16) | (@as(u32, b[2]) << 8) | @as(u32, b[3]);
}

fn readU32LE(b: []const u8) u32 {
    return (@as(u32, b[3]) << 24) | (@as(u32, b[2]) << 16) | (@as(u32, b[1]) << 8) | @as(u32, b[0]);
}

fn writeU32LE(out: *std.ArrayList(u8), allocator: std.mem.Allocator, v: u32) !void {
    try out.appendSlice(allocator, &.{
        @truncate(v & 0xFF),
        @truncate((v >> 8) & 0xFF),
        @truncate((v >> 16) & 0xFF),
        @truncate((v >> 24) & 0xFF),
    });
}

fn writeU32BE(out: *std.ArrayList(u8), allocator: std.mem.Allocator, v: u32) !void {
    try out.appendSlice(allocator, &.{
        @truncate((v >> 24) & 0xFF),
        @truncate((v >> 16) & 0xFF),
        @truncate((v >> 8) & 0xFF),
        @truncate(v & 0xFF),
    });
}

fn buildMinimalOrientationApp1(orientation: u8) [36]u8 {
    // 2 bytes marker (FF E1) + 2 bytes len (00 22 = 34) + 6 bytes "Exif\0\0"
    // + 8 bytes TIFF header ("II", 42, 8) + 2 bytes count (1) + 12 bytes tag 0x0112 + 4 bytes next IFD (0)
    // Total = 36 bytes.
    return .{
        0xFF, 0xE1, 0x00, 0x22,
        'E',  'x',  'i',  'f', 0x00, 0x00,
        'I',  'I',  0x2A, 0x00, 0x08, 0x00, 0x00, 0x00,
        0x01, 0x00,
        0x12, 0x01, 0x03, 0x00, 0x01, 0x00, 0x00, 0x00,
        orientation, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00,
    };
}

fn stripJpeg(allocator: std.mem.Allocator, input: []const u8, options: StripOptions) StripError!StripResult {
    if (input.len < 4 or input[0] != 0xFF or input[1] != 0xD8) {
        return error.CorruptInput;
    }

    const saved_orientation: ?u8 = if (options.keep_orientation) blk: {
        var r: metadata.MetadataReport = .{};
        metadata.parseInto(&r, input, .{});
        break :blk if (r.has_orientation and r.orientation >= 1 and r.orientation <= 8) r.orientation else null;
    } else null;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, input.len);

    // Emit SOI
    try out.appendSlice(allocator, &.{ 0xFF, 0xD8 });
    var emitted_orientation = false;
    var removed_blocks: u64 = 0;
    var removed_bytes: u64 = 0;
    var saw_sos = false;
    var saw_eoi = false;

    var i: usize = 2;
    while (i < input.len) {
        if (input[i] != 0xFF) return error.CorruptInput;
        while (i < input.len and input[i] == 0xFF) i += 1;
        if (i >= input.len) return error.TruncatedInput;
        const marker = input[i];
        i += 1;

        if (marker == 0xD9) {
            try out.appendSlice(allocator, &.{ 0xFF, 0xD9 });
            saw_eoi = true;
            break;
        }
        if (marker == 0x00) return error.CorruptInput;
        if (marker == 0x01 or (marker >= 0xD0 and marker <= 0xD7)) {
            try out.appendSlice(allocator, &.{ 0xFF, marker });
            continue;
        }
        if (marker == 0xD8) return error.CorruptInput;

        if (i + 2 > input.len) return error.TruncatedInput;
        const seg_len: usize = readU16BE(input[i .. i + 2]);
        if (seg_len < 2 or seg_len > input.len - i) return error.TruncatedInput;
        const seg_start = i - 2;
        const seg_total = 2 + seg_len;
        const payload = input[i + 2 .. i + seg_len];

        if (marker == 0xDA) {
            // SOS: emit minimal orientation APP1 right before scan if requested and not yet emitted.
            if (saved_orientation) |ori| {
                if (!emitted_orientation) {
                    const app1 = buildMinimalOrientationApp1(ori);
                    try out.appendSlice(allocator, &app1);
                    emitted_orientation = true;
                }
            }
            saw_sos = true;
            // Copy SOS header + entropy-coded scan payload verbatim through EOI.
            try out.appendSlice(allocator, input[seg_start..]);
            // Verify EOI exists in remaining tail
            if (input.len >= 2 and std.mem.lastIndexOf(u8, input[i + seg_len ..], &.{ 0xFF, 0xD9 }) != null) {
                saw_eoi = true;
            } else {
                return error.TruncatedInput;
            }
            break;
        }

        var keep = false;
        switch (marker) {
            0xE0 => keep = true, // APP0 (JFIF)
            0xE2 => {
                // Keep APP2 only when keep_icc=true and starts with "ICC_PROFILE\x00"
                if (options.keep_icc and payload.len >= 12 and std.mem.eql(u8, payload[0..12], "ICC_PROFILE\x00")) {
                    keep = true;
                }
            },
            0xE1, 0xE3...0xEF, 0xFE => {
                keep = false;
            },
            else => {
                // Preserve SOF*, DHT, DQT, DRI, DAC, DNL, etc.
                keep = true;
            },
        }

        if (keep) {
            try out.appendSlice(allocator, input[seg_start .. seg_start + seg_total]);
        } else {
            removed_blocks += 1;
            removed_bytes += seg_total;
        }

        i += seg_len;
    }

    if (!saw_sos or !saw_eoi) return error.TruncatedInput;

    const bytes = try out.toOwnedSlice(allocator);
    return .{
        .bytes = bytes,
        .summary = .{
            .bytes_before = input.len,
            .bytes_after = bytes.len,
            .removed_blocks = removed_blocks,
            .removed_bytes = removed_bytes,
        },
    };
}

// ---------- PNG lossless chunk streamer ----------

const png_sig = "\x89PNG\r\n\x1a\n";

fn computePngCrc(chunk_type: []const u8, payload: []const u8) u32 {
    var hasher = std.hash.Crc32.init();
    hasher.update(chunk_type);
    hasher.update(payload);
    return hasher.final();
}

fn isKeptPngChunk(ctype: []const u8, keep_icc: bool) bool {
    if (std.mem.eql(u8, ctype, "IHDR") or
        std.mem.eql(u8, ctype, "PLTE") or
        std.mem.eql(u8, ctype, "IDAT") or
        std.mem.eql(u8, ctype, "IEND") or
        std.mem.eql(u8, ctype, "tRNS") or
        std.mem.eql(u8, ctype, "gAMA") or
        std.mem.eql(u8, ctype, "cHRM") or
        std.mem.eql(u8, ctype, "sRGB"))
    {
        return true;
    }
    if (std.mem.eql(u8, ctype, "iCCP")) return keep_icc;
    return false;
}

fn stripPng(allocator: std.mem.Allocator, input: []const u8, options: StripOptions) StripError!StripResult {
    if (input.len < 8 or !std.mem.eql(u8, input[0..8], png_sig)) {
        return error.CorruptInput;
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, input.len);
    try out.appendSlice(allocator, png_sig);

    var removed_blocks: u64 = 0;
    var removed_bytes: u64 = 0;
    var saw_ihdr = false;
    var saw_iend = false;

    var i: usize = 8;
    while (i < input.len) {
        if (input.len - i < 12) return error.TruncatedInput;
        const chunk_len: usize = readU32BE(input[i .. i + 4]);
        const ctype = input[i + 4 .. i + 8];
        if (chunk_len > input.len - (i + 12)) return error.TruncatedInput;
        const payload = input[i + 8 .. i + 8 + chunk_len];
        const stored_crc = readU32BE(input[i + 8 + chunk_len .. i + 12 + chunk_len]);
        const calc_crc = computePngCrc(ctype, payload);
        if (stored_crc != calc_crc) return error.InvalidChecksum;

        const chunk_total = 12 + chunk_len;
        if (std.mem.eql(u8, ctype, "IHDR")) {
            if (chunk_len != 13) return error.CorruptInput;
            saw_ihdr = true;
        }
        if (std.mem.eql(u8, ctype, "IEND")) {
            saw_iend = true;
        }

        if (isKeptPngChunk(ctype, options.keep_icc)) {
            try writeU32BE(&out, allocator, @intCast(chunk_len));
            try out.appendSlice(allocator, ctype);
            try out.appendSlice(allocator, payload);
            try writeU32BE(&out, allocator, calc_crc);
        } else {
            removed_blocks += 1;
            removed_bytes += chunk_total;
        }

        i += chunk_total;
        if (saw_iend) break;
    }

    if (!saw_ihdr or !saw_iend) return error.TruncatedInput;

    const bytes = try out.toOwnedSlice(allocator);
    return .{
        .bytes = bytes,
        .summary = .{
            .bytes_before = input.len,
            .bytes_after = bytes.len,
            .removed_blocks = removed_blocks,
            .removed_bytes = removed_bytes,
        },
    };
}

// ---------- WebP lossless RIFF chunk streamer ----------

fn isKeptWebpChunk(fourcc: []const u8, keep_icc: bool) bool {
    if (std.mem.eql(u8, fourcc, "VP8 ") or
        std.mem.eql(u8, fourcc, "VP8L") or
        std.mem.eql(u8, fourcc, "VP8X") or
        std.mem.eql(u8, fourcc, "ALPH") or
        std.mem.eql(u8, fourcc, "ANIM") or
        std.mem.eql(u8, fourcc, "ANMF"))
    {
        return true;
    }
    if (std.mem.eql(u8, fourcc, "ICCP")) return keep_icc;
    if (std.mem.eql(u8, fourcc, "EXIF") or std.mem.eql(u8, fourcc, "XMP ")) return false;
    return false;
}

fn stripWebp(allocator: std.mem.Allocator, input: []const u8, options: StripOptions) StripError!StripResult {
    if (input.len < 12 or !std.mem.eql(u8, input[0..4], "RIFF") or !std.mem.eql(u8, input[8..12], "WEBP")) {
        return error.CorruptInput;
    }
    const declared_riff = readU32LE(input[4..8]);
    if (declared_riff < 4 or @as(usize, declared_riff) + 8 > input.len) {
        return error.TruncatedInput;
    }
    const riff_end: usize = @as(usize, declared_riff) + 8;

    // First pass: validate structure and see which metadata chunks survive.
    var has_icc = false;
    var has_alpha = false;
    var has_anim = false;
    var has_vp8x = false;
    var has_image = false;

    var scan: usize = 12;
    while (scan < riff_end) {
        if (riff_end - scan < 8) return error.TruncatedInput;
        const fourcc = input[scan .. scan + 4];
        const sz: usize = readU32LE(input[scan + 4 .. scan + 8]);
        const pad: usize = sz & 1;
        if (sz > riff_end - (scan + 8)) return error.TruncatedInput;
        if (scan + 8 + sz + pad > input.len) return error.TruncatedInput;

        if (std.mem.eql(u8, fourcc, "VP8X")) {
            if (sz != 10) return error.CorruptInput;
            has_vp8x = true;
        } else if (std.mem.eql(u8, fourcc, "VP8 ") or std.mem.eql(u8, fourcc, "VP8L")) {
            has_image = true;
        } else if (std.mem.eql(u8, fourcc, "ANMF")) {
            has_image = true;
        } else if (std.mem.eql(u8, fourcc, "ALPH")) {
            has_alpha = true;
        } else if (std.mem.eql(u8, fourcc, "ANIM")) {
            has_anim = true;
        } else if (std.mem.eql(u8, fourcc, "ICCP") and options.keep_icc) {
            has_icc = true;
        }

        scan += 8 + sz + pad;
    }
    if (!has_image and !has_vp8x) return error.CorruptInput;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, input.len);
    // Reserve RIFF + size placeholder + WEBP
    try out.appendSlice(allocator, "RIFF\x00\x00\x00\x00WEBP");

    var removed_blocks: u64 = 0;
    var removed_bytes: u64 = 0;

    var i: usize = 12;
    while (i < riff_end) {
        const fourcc = input[i .. i + 4];
        const sz: usize = readU32LE(input[i + 4 .. i + 8]);
        const pad: usize = sz & 1;
        const payload = input[i + 8 .. i + 8 + sz];
        const total = 8 + sz + pad;

        if (isKeptWebpChunk(fourcc, options.keep_icc)) {
            try out.appendSlice(allocator, fourcc);
            try writeU32LE(&out, allocator, @intCast(sz));
            if (std.mem.eql(u8, fourcc, "VP8X")) {
                var vp8x_buf: [10]u8 = undefined;
                @memcpy(&vp8x_buf, payload[0..10]);
                var flags = readU32LE(vp8x_buf[0..4]);
                // Clear EXIF (0x08), XMP (0x04), and sync ICCP (0x20)
                flags &= ~@as(u32, 0x08 | 0x04 | 0x20);
                if (has_icc) flags |= 0x20;
                if (has_alpha) flags |= 0x10;
                if (has_anim) flags |= 0x02;
                vp8x_buf[0] = @truncate(flags & 0xFF);
                vp8x_buf[1] = @truncate((flags >> 8) & 0xFF);
                vp8x_buf[2] = @truncate((flags >> 16) & 0xFF);
                vp8x_buf[3] = @truncate((flags >> 24) & 0xFF);
                try out.appendSlice(allocator, &vp8x_buf);
            } else {
                try out.appendSlice(allocator, payload);
            }
            if (pad == 1) try out.append(allocator, 0);
        } else {
            removed_blocks += 1;
            removed_bytes += total;
        }
        i += total;
    }

    const bytes = try out.toOwnedSlice(allocator);
    const riff_payload_size: u32 = @intCast(bytes.len - 8);
    bytes[4] = @truncate(riff_payload_size & 0xFF);
    bytes[5] = @truncate((riff_payload_size >> 8) & 0xFF);
    bytes[6] = @truncate((riff_payload_size >> 16) & 0xFF);
    bytes[7] = @truncate((riff_payload_size >> 24) & 0xFF);

    return .{
        .bytes = bytes,
        .summary = .{
            .bytes_before = input.len,
            .bytes_after = bytes.len,
            .removed_blocks = removed_blocks,
            .removed_bytes = removed_bytes,
        },
    };
}
