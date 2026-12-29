const std = @import("std");
const build_options = @import("build_options");
const metadata = @import("metadata.zig");

pub const ImageFormat = metadata.ImageFormat;

pub const HeaderInfo = struct {
    format: ImageFormat = .unknown,
    width: u32 = 0,
    height: u32 = 0,
    orientation: u8 = 1,
    channels: u8 = 4,
    bit_depth: u8 = 8,
    has_alpha: bool = false,
};

pub const ScaleFactor = struct {
    num: i32 = 1,
    den: i32 = 1,
};

pub const DecodedImage = struct {
    pixels: []u8, // tightly packed RGBA8 (width * height * 4)
    width: u32,
    height: u32,
    orig_width: u32,
    orig_height: u32,
    orientation: u8,
    format: ImageFormat,
    is_preview: bool,
    has_alpha: bool,

    pub fn byteSize(self: DecodedImage) usize {
        return self.pixels.len;
    }
};

pub const DecodeError = error{
    UnsupportedFormat,
    CorruptImage,
    TruncatedImage,
    BufferTooSmall,
    OutOfMemory,
};

pub const sniffFormat = metadata.sniffFormat;

/// Choose fast preview DCT scaling factor for large JPEGs (>= 2000 px on either edge).
pub fn choosePreviewScale(width: u32, height: u32, target_w: u32, target_h: u32) ScaleFactor {
    const max_dim = @max(width, height);
    if (max_dim < 2000) return .{ .num = 1, .den = 1 };

    const tw: f64 = @floatFromInt(@max(target_w, 320));
    const th: f64 = @floatFromInt(@max(target_h, 240));
    const rw = tw / @as(f64, @floatFromInt(@max(width, 1)));
    const rh = th / @as(f64, @floatFromInt(@max(height, 1)));
    const desired = @max(rw, rh);

    if (desired <= 0.125) return .{ .num = 1, .den = 8 };
    if (desired <= 0.25) return .{ .num = 1, .den = 4 };
    if (desired <= 0.5) return .{ .num = 1, .den = 2 };
    return .{ .num = 1, .den = 2 };
}

const c = if (!build_options.mock_decoders) struct {
    pub const LumenImageHeader = extern struct {
        width: u32,
        height: u32,
        channels: u8,
        bit_depth: u8,
        has_alpha: u8,
        subsampling: u8,
    };
    extern fn lumen_jpeg_probe(data: [*]const u8, len: usize, out: *LumenImageHeader) c_int;
    extern fn lumen_jpeg_scaled_dims(data: [*]const u8, len: usize, target_num: c_int, target_den: c_int, out_w: *u32, out_h: *u32) c_int;
    extern fn lumen_jpeg_decode_rgba(data: [*]const u8, len: usize, target_num: c_int, target_den: c_int, fast_dct: c_int, out_rgba: [*]u8, out_cap: usize, out_w: *u32, out_h: *u32) c_int;
    extern fn lumen_png_probe(data: [*]const u8, len: usize, out: *LumenImageHeader) c_int;
    extern fn lumen_png_decode_rgba(data: [*]const u8, len: usize, out_rgba: [*]u8, out_cap: usize, out_w: *u32, out_h: *u32) c_int;
    extern fn lumen_webp_probe(data: [*]const u8, len: usize, out: *LumenImageHeader) c_int;
    extern fn lumen_webp_decode_rgba(data: [*]const u8, len: usize, out_rgba: [*]u8, out_cap: usize, out_w: *u32, out_h: *u32) c_int;
} else struct {};

/// Fast header-only probe from initial file bytes (e.g. first 64 KB).
pub fn probeHeader(data: []const u8) DecodeError!HeaderInfo {
    const fmt = sniffFormat(data);
    if (fmt == .unknown) return error.UnsupportedFormat;

    var report: metadata.MetadataReport = .{};
    metadata.parseInto(&report, data, .{});

    var info = HeaderInfo{
        .format = fmt,
        .width = report.width,
        .height = report.height,
        .orientation = if (report.orientation >= 1 and report.orientation <= 8) report.orientation else 1,
        .channels = if (report.channels > 0) report.channels else 4,
        .bit_depth = if (report.bit_depth > 0) report.bit_depth else 8,
        .has_alpha = report.has_alpha,
    };

    if (!build_options.mock_decoders and (info.width == 0 or info.height == 0)) {
        var ch: c.LumenImageHeader = undefined;
        const rc: c_int = switch (fmt) {
            .jpeg => c.lumen_jpeg_probe(data.ptr, data.len, &ch),
            .png => c.lumen_png_probe(data.ptr, data.len, &ch),
            .webp => c.lumen_webp_probe(data.ptr, data.len, &ch),
            else => -1,
        };
        if (rc == 0) {
            info.width = ch.width;
            info.height = ch.height;
            info.channels = ch.channels;
            info.bit_depth = ch.bit_depth;
            info.has_alpha = ch.has_alpha != 0;
        }
    }

    if (build_options.mock_decoders and (info.width == 0 or info.height == 0)) {
        info.width = 16;
        info.height = 16;
    }

    if (info.width == 0 or info.height == 0) return error.TruncatedImage;
    return info;
}

/// Decode image bytes into tightly-packed RGBA8 allocated from `allocator` (typically a slot ArenaAllocator).
pub fn decodeRgba(
    allocator: std.mem.Allocator,
    data: []const u8,
    scale: ScaleFactor,
    fast_dct: bool,
) DecodeError!DecodedImage {
    const fmt = sniffFormat(data);
    if (fmt == .unknown) return error.UnsupportedFormat;

    var report: metadata.MetadataReport = .{};
    metadata.parseInto(&report, data, .{});
    const ori: u8 = if (report.orientation >= 1 and report.orientation <= 8) report.orientation else 1;

    if (build_options.mock_decoders) {
        return decodeMock(allocator, fmt, report, ori, scale);
    }

    return switch (fmt) {
        .jpeg => decodeJpegReal(allocator, data, ori, scale, fast_dct),
        .png => decodePngReal(allocator, data, ori, report.has_alpha),
        .webp => decodeWebpReal(allocator, data, ori, report.has_alpha),
        .avif, .jxl => error.UnsupportedFormat,
        .unknown => error.UnsupportedFormat,
    };
}

fn decodeJpegReal(
    allocator: std.mem.Allocator,
    data: []const u8,
    orientation: u8,
    scale: ScaleFactor,
    fast_dct: bool,
) DecodeError!DecodedImage {
    var hdr: c.LumenImageHeader = undefined;
    if (c.lumen_jpeg_probe(data.ptr, data.len, &hdr) != 0) return error.CorruptImage;

    var sw: u32 = 0;
    var sh: u32 = 0;
    if (c.lumen_jpeg_scaled_dims(data.ptr, data.len, scale.num, scale.den, &sw, &sh) != 0) {
        return error.CorruptImage;
    }
    const byte_count = std.math.mul(usize, std.math.mul(usize, sw, sh) catch return error.BufferTooSmall, 4) catch return error.BufferTooSmall;
    const pixels = try allocator.alloc(u8, byte_count);
    errdefer allocator.free(pixels);

    var out_w: u32 = 0;
    var out_h: u32 = 0;
    if (c.lumen_jpeg_decode_rgba(data.ptr, data.len, scale.num, scale.den, if (fast_dct) 1 else 0, pixels.ptr, pixels.len, &out_w, &out_h) != 0) {
        return error.CorruptImage;
    }
    return .{
        .pixels = pixels[0 .. @as(usize, out_w) * @as(usize, out_h) * 4],
        .width = out_w,
        .height = out_h,
        .orig_width = hdr.width,
        .orig_height = hdr.height,
        .orientation = orientation,
        .format = .jpeg,
        .is_preview = scale.num < scale.den,
        .has_alpha = false,
    };
}

fn decodePngReal(
    allocator: std.mem.Allocator,
    data: []const u8,
    orientation: u8,
    has_alpha: bool,
) DecodeError!DecodedImage {
    var hdr: c.LumenImageHeader = undefined;
    if (c.lumen_png_probe(data.ptr, data.len, &hdr) != 0) return error.CorruptImage;
    const byte_count = std.math.mul(usize, std.math.mul(usize, hdr.width, hdr.height) catch return error.BufferTooSmall, 4) catch return error.BufferTooSmall;
    const pixels = try allocator.alloc(u8, byte_count);
    errdefer allocator.free(pixels);

    var out_w: u32 = 0;
    var out_h: u32 = 0;
    if (c.lumen_png_decode_rgba(data.ptr, data.len, pixels.ptr, pixels.len, &out_w, &out_h) != 0) {
        return error.CorruptImage;
    }
    return .{
        .pixels = pixels,
        .width = out_w,
        .height = out_h,
        .orig_width = hdr.width,
        .orig_height = hdr.height,
        .orientation = orientation,
        .format = .png,
        .is_preview = false,
        .has_alpha = has_alpha or hdr.has_alpha != 0,
    };
}

fn decodeWebpReal(
    allocator: std.mem.Allocator,
    data: []const u8,
    orientation: u8,
    has_alpha: bool,
) DecodeError!DecodedImage {
    var hdr: c.LumenImageHeader = undefined;
    if (c.lumen_webp_probe(data.ptr, data.len, &hdr) != 0) return error.CorruptImage;
    const byte_count = std.math.mul(usize, std.math.mul(usize, hdr.width, hdr.height) catch return error.BufferTooSmall, 4) catch return error.BufferTooSmall;
    const pixels = try allocator.alloc(u8, byte_count);
    errdefer allocator.free(pixels);

    var out_w: u32 = 0;
    var out_h: u32 = 0;
    if (c.lumen_webp_decode_rgba(data.ptr, data.len, pixels.ptr, pixels.len, &out_w, &out_h) != 0) {
        return error.CorruptImage;
    }
    return .{
        .pixels = pixels,
        .width = out_w,
        .height = out_h,
        .orig_width = hdr.width,
        .orig_height = hdr.height,
        .orientation = orientation,
        .format = .webp,
        .is_preview = false,
        .has_alpha = has_alpha or hdr.has_alpha != 0,
    };
}

fn decodeMock(
    allocator: std.mem.Allocator,
    fmt: ImageFormat,
    report: metadata.MetadataReport,
    orientation: u8,
    scale: ScaleFactor,
) DecodeError!DecodedImage {
    const orig_w: u32 = if (report.width > 0) @min(report.width, 4096) else 64;
    const orig_h: u32 = if (report.height > 0) @min(report.height, 4096) else 64;
    const num: u32 = @intCast(@max(scale.num, 1));
    const den: u32 = @intCast(@max(scale.den, 1));
    const w: u32 = @max(1, (orig_w * num + den - 1) / den);
    const h: u32 = @max(1, (orig_h * num + den - 1) / den);
    const byte_count = std.math.mul(usize, std.math.mul(usize, w, h) catch return error.BufferTooSmall, 4) catch return error.BufferTooSmall;
    const pixels = try allocator.alloc(u8, byte_count);

    var y: u32 = 0;
    while (y < h) : (y += 1) {
        var x: u32 = 0;
        while (x < w) : (x += 1) {
            const idx = (@as(usize, y) * @as(usize, w) + @as(usize, x)) * 4;
            pixels[idx + 0] = @truncate((x * 255) / @max(w, 1));
            pixels[idx + 1] = @truncate((y * 255) / @max(h, 1));
            pixels[idx + 2] = @truncate(((x ^ y) * 13) & 0xFF);
            pixels[idx + 3] = if (report.has_alpha and ((x / 8 + y / 8) & 1) == 1) 180 else 255;
        }
    }
    return .{
        .pixels = pixels,
        .width = w,
        .height = h,
        .orig_width = orig_w,
        .orig_height = orig_h,
        .orientation = orientation,
        .format = fmt,
        .is_preview = num < den,
        .has_alpha = report.has_alpha,
    };
}
