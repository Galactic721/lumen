const std = @import("std");

pub const ImageFormat = enum {
    unknown,
    jpeg,
    png,
    webp,
    avif,
    jxl,

    pub fn name(self: ImageFormat) []const u8 {
        return switch (self) {
            .unknown => "Unknown",
            .jpeg => "JPEG",
            .png => "PNG",
            .webp => "WebP",
            .avif => "AVIF",
            .jxl => "JPEG XL",
        };
    }

    pub fn mimeType(self: ImageFormat) []const u8 {
        return switch (self) {
            .unknown => "application/octet-stream",
            .jpeg => "image/jpeg",
            .png => "image/png",
            .webp => "image/webp",
            .avif => "image/avif",
            .jxl => "image/jxl",
        };
    }
};

pub fn FixedStr(comptime cap: usize) type {
    return struct {
        buf: [cap]u8 = undefined,
        len: usize = 0,

        const Self = @This();

        pub fn set(self: *Self, src: []const u8) void {
            const trimmed = trimAsciiNull(src);
            const n = @min(trimmed.len, cap);
            @memcpy(self.buf[0..n], trimmed[0..n]);
            self.len = n;
        }

        pub fn setSanitized(self: *Self, src: []const u8) void {
            var out: usize = 0;
            for (src) |c| {
                if (c == 0) break;
                if (out >= cap) break;
                if (c >= 0x20 and c <= 0x7E) {
                    self.buf[out] = c;
                } else {
                    self.buf[out] = '.';
                }
                out += 1;
            }
            while (out > 0 and self.buf[out - 1] == ' ') out -= 1;
            self.len = out;
        }

        pub fn slice(self: *const Self) []const u8 {
            return self.buf[0..self.len];
        }

        pub fn isEmpty(self: *const Self) bool {
            return self.len == 0;
        }

        pub fn clear(self: *Self) void {
            self.len = 0;
        }
    };
}

fn trimAsciiNull(src: []const u8) []const u8 {
    var end = src.len;
    for (src, 0..) |b, i| {
        if (b == 0) {
            end = i;
            break;
        }
    }
    return std.mem.trim(u8, src[0..end], " \t\r\n");
}

pub const RawTag = struct {
    ifd: enum(u8) { ifd0, exif, gps } = .ifd0,
    tag_id: u16 = 0,
    field_type: u16 = 0,
    count: u32 = 0,
    preview: FixedStr(48) = .{},
};

pub const TextBlockInfo = struct {
    kind: FixedStr(8) = .{},
    key: FixedStr(32) = .{},
    size_bytes: u32 = 0,
    preview: FixedStr(64) = .{},
};

pub const MetadataReport = struct {
    // File & Image
    filename: FixedStr(256) = .{},
    full_path: FixedStr(1024) = .{},
    format: ImageFormat = .unknown,
    file_size: u64 = 0,
    width: u32 = 0,
    height: u32 = 0,
    bit_depth: u8 = 0,
    channels: u8 = 0,
    has_alpha: bool = false,
    compression_info: FixedStr(48) = .{},
    metadata_bytes_total: u64 = 0,

    // Camera & Exposure (IFD0 + ExifIFD)
    make: FixedStr(64) = .{},
    model: FixedStr(64) = .{},
    lens_make: FixedStr(64) = .{},
    lens_model: FixedStr(96) = .{},
    software: FixedStr(64) = .{},
    artist: FixedStr(64) = .{},
    copyright: FixedStr(96) = .{},
    orientation: u8 = 1,
    has_orientation: bool = false,
    date_time_original: FixedStr(32) = .{},
    subsec_time_original: FixedStr(16) = .{},
    offset_time_original: FixedStr(16) = .{},
    exposure_time_num: u32 = 0,
    exposure_time_den: u32 = 0,
    has_exposure_time: bool = false,
    fnumber: f64 = 0.0,
    has_fnumber: bool = false,
    iso: u32 = 0,
    has_iso: bool = false,
    exposure_bias: f64 = 0.0,
    has_exposure_bias: bool = false,
    exposure_program: u16 = 0,
    has_exposure_program: bool = false,
    metering_mode: u16 = 0,
    has_metering_mode: bool = false,
    flash: u16 = 0,
    has_flash: bool = false,
    focal_length: f64 = 0.0,
    has_focal_length: bool = false,
    focal_length_35mm: u16 = 0,
    has_focal_length_35mm: bool = false,
    white_balance: u16 = 0,
    has_white_balance: bool = false,
    color_space: u16 = 0,
    has_color_space: bool = false,

    // GPS
    has_gps: bool = false,
    gps_lat: f64 = 0.0,
    has_gps_lat: bool = false,
    gps_lon: f64 = 0.0,
    has_gps_lon: bool = false,
    gps_alt_m: f64 = 0.0,
    has_gps_alt: bool = false,
    gps_timestamp: FixedStr(24) = .{},
    gps_datestamp: FixedStr(24) = .{},

    // Extra blocks
    exif_bytes: u64 = 0,
    xmp_bytes: u64 = 0,
    iptc_bytes: u64 = 0,
    icc_bytes: u64 = 0,
    text_bytes: u64 = 0,
    com_bytes: u64 = 0,
    other_meta_bytes: u64 = 0,

    text_blocks: [16]TextBlockInfo = undefined,
    text_block_count: usize = 0,

    raw_tags: [48]RawTag = undefined,
    raw_tag_count: usize = 0,

    pub fn megapixels(self: *const MetadataReport) f64 {
        return (@as(f64, @floatFromInt(self.width)) * @as(f64, @floatFromInt(self.height))) / 1_000_000.0;
    }

    pub fn hasAnyCameraInfo(self: *const MetadataReport) bool {
        return !self.make.isEmpty() or !self.model.isEmpty() or !self.lens_model.isEmpty() or
            self.has_exposure_time or self.has_fnumber or self.has_iso or self.has_focal_length or
            self.has_orientation or !self.date_time_original.isEmpty() or !self.software.isEmpty();
    }

    pub fn recomputeTotalMetadataBytes(self: *MetadataReport) void {
        self.metadata_bytes_total = self.exif_bytes + self.xmp_bytes + self.iptc_bytes +
            self.icc_bytes + self.text_bytes + self.com_bytes + self.other_meta_bytes;
    }

    fn addTextBlock(self: *MetadataReport, kind: []const u8, key: []const u8, size_bytes: u32, preview: []const u8) void {
        if (self.text_block_count >= self.text_blocks.len) return;
        var slot = &self.text_blocks[self.text_block_count];
        slot.* = .{};
        slot.kind.set(kind);
        slot.key.setSanitized(key);
        slot.size_bytes = size_bytes;
        slot.preview.setSanitized(preview);
        self.text_block_count += 1;
    }

    fn addRawTag(self: *MetadataReport, ifd: @TypeOf((RawTag{}).ifd), tag_id: u16, field_type: u16, count: u32, preview: []const u8) void {
        if (self.raw_tag_count >= self.raw_tags.len) return;
        var slot = &self.raw_tags[self.raw_tag_count];
        slot.* = .{
            .ifd = ifd,
            .tag_id = tag_id,
            .field_type = field_type,
            .count = count,
        };
        slot.preview.setSanitized(preview);
        self.raw_tag_count += 1;
    }
};

pub const FileInfo = struct {
    path: []const u8 = "",
    file_size: u64 = 0,
};

/// Magic-byte format detection. Never trusts file extensions.
pub fn sniffFormat(data: []const u8) ImageFormat {
    if (data.len >= 3 and data[0] == 0xFF and data[1] == 0xD8 and data[2] == 0xFF) {
        return .jpeg;
    }
    if (data.len >= 8 and std.mem.eql(u8, data[0..8], "\x89PNG\r\n\x1a\n")) {
        return .png;
    }
    if (data.len >= 12 and std.mem.eql(u8, data[0..4], "RIFF") and std.mem.eql(u8, data[8..12], "WEBP")) {
        return .webp;
    }
    if (data.len >= 12 and std.mem.eql(u8, data[4..8], "ftyp")) {
        const brand = data[8..12];
        if (std.mem.eql(u8, brand, "avif") or std.mem.eql(u8, brand, "avis") or
            std.mem.eql(u8, brand, "mif1") or std.mem.eql(u8, brand, "msf1"))
        {
            if (std.mem.eql(u8, brand, "avif") or std.mem.eql(u8, brand, "avis")) {
                return .avif;
            }
            // Scan compatible brands within the ftyp box (up to 64 bytes)
            const box_len = readU32BE(data[0..4]);
            const end = @min(data.len, @max(@as(usize, 12), @min(@as(usize, box_len), 64)));
            var i: usize = 16;
            while (i + 4 <= end) : (i += 4) {
                const cb = data[i .. i + 4];
                if (std.mem.eql(u8, cb, "avif") or std.mem.eql(u8, cb, "avis")) {
                    return .avif;
                }
            }
        }
    }
    if (data.len >= 2 and data[0] == 0xFF and data[1] == 0x0A) {
        return .jxl;
    }
    if (data.len >= 12 and std.mem.eql(u8, data[0..12], &[_]u8{ 0x00, 0x00, 0x00, 0x0C, 'J', 'X', 'L', ' ', 0x0D, 0x0A, 0x87, 0x0A })) {
        return .jxl;
    }
    return .unknown;
}

/// Zero-allocation metadata parser reading container headers and TIFF/EXIF IFDs.
pub fn parseInto(report: *MetadataReport, data: []const u8, info: FileInfo) void {
    report.* = .{};
    report.full_path.set(info.path);
    report.filename.set(std.fs.path.basename(info.path));
    report.file_size = if (info.file_size != 0) info.file_size else data.len;
    report.format = sniffFormat(data);

    switch (report.format) {
        .jpeg => parseJpeg(report, data),
        .png => parsePng(report, data),
        .webp => parseWebp(report, data),
        .avif => parseAvif(report, data),
        .jxl => parseJxl(report, data),
        .unknown => {},
    }
    report.recomputeTotalMetadataBytes();
}

/// Fast EXIF orientation reader from initial file bytes (e.g. first 64 KB). Always returns 1..8.
pub fn readExifOrientation(data: []const u8) u8 {
    var report: MetadataReport = .{};
    parseInto(&report, data, .{});
    if (report.orientation >= 1 and report.orientation <= 8) return report.orientation;
    return 1;
}

// ---------- Binary readers ----------

fn readU16BE(b: []const u8) u16 {
    return (@as(u16, b[0]) << 8) | @as(u16, b[1]);
}

fn readU16LE(b: []const u8) u16 {
    return (@as(u16, b[1]) << 8) | @as(u16, b[0]);
}

fn readU32BE(b: []const u8) u32 {
    return (@as(u32, b[0]) << 24) | (@as(u32, b[1]) << 16) | (@as(u32, b[2]) << 8) | @as(u32, b[3]);
}

fn readU32LE(b: []const u8) u32 {
    return (@as(u32, b[3]) << 24) | (@as(u32, b[2]) << 16) | (@as(u32, b[1]) << 8) | @as(u32, b[0]);
}

fn readU16(b: []const u8, le: bool) u16 {
    return if (le) readU16LE(b) else readU16BE(b);
}

fn readU32(b: []const u8, le: bool) u32 {
    return if (le) readU32LE(b) else readU32BE(b);
}

fn readI32(b: []const u8, le: bool) i32 {
    return @bitCast(readU32(b, le));
}

fn readU24LE(b: []const u8) u32 {
    return @as(u32, b[0]) | (@as(u32, b[1]) << 8) | (@as(u32, b[2]) << 16);
}

// ---------- JPEG ----------

fn parseJpeg(report: *MetadataReport, data: []const u8) void {
    report.compression_info.set("JPEG");
    if (data.len < 4) return;
    var i: usize = 2;
    while (i + 1 < data.len) {
        if (data[i] != 0xFF) {
            i += 1;
            continue;
        }
        while (i < data.len and data[i] == 0xFF) i += 1;
        if (i >= data.len) break;
        const marker = data[i];
        i += 1;

        if (marker == 0xD8 or marker == 0xD9 or (marker >= 0xD0 and marker <= 0xD7) or marker == 0x01) {
            if (marker == 0xD9) break;
            continue;
        }
        if (marker == 0xDA) {
            // SOS reached: image header/metadata segments are before scan payload.
            break;
        }
        if (i + 2 > data.len) break;
        const seg_len: usize = readU16BE(data[i .. i + 2]);
        if (seg_len < 2 or i + seg_len > data.len) break;
        const payload = data[i + 2 .. i + seg_len];
        i += seg_len;

        switch (marker) {
            0xC0, 0xC1, 0xC2, 0xC3, 0xC5, 0xC6, 0xC7, 0xC9, 0xCA, 0xCB, 0xCD, 0xCE, 0xCF => {
                if (payload.len >= 6) {
                    report.bit_depth = payload[0];
                    report.height = readU16BE(payload[1..3]);
                    report.width = readU16BE(payload[3..5]);
                    report.channels = payload[5];
                    report.has_alpha = false;
                    if (marker == 0xC2) {
                        report.compression_info.set("JPEG Progressive");
                    } else if (payload[5] == 3 and payload.len >= 15) {
                        const sf_y = payload[7];
                        const h_y = sf_y >> 4;
                        const v_y = sf_y & 0x0F;
                        if (h_y == 2 and v_y == 2) {
                            report.compression_info.set("JPEG 4:2:0");
                        } else if (h_y == 2 and v_y == 1) {
                            report.compression_info.set("JPEG 4:2:2");
                        } else if (h_y == 1 and v_y == 1) {
                            report.compression_info.set("JPEG 4:4:4");
                        } else if (h_y == 1 and v_y == 2) {
                            report.compression_info.set("JPEG 4:4:0");
                        }
                    } else if (payload[5] == 1) {
                        report.compression_info.set("JPEG Grayscale");
                    }
                }
            },
            0xE1 => {
                if (payload.len >= 6 and std.mem.eql(u8, payload[0..6], "Exif\x00\x00")) {
                    report.exif_bytes += payload.len + 4;
                    parseTiff(report, payload[6..]);
                } else if (payload.len >= 29 and std.mem.eql(u8, payload[0..29], "http://ns.adobe.com/xap/1.0/\x00")) {
                    report.xmp_bytes += payload.len + 4;
                } else {
                    report.other_meta_bytes += payload.len + 4;
                }
            },
            0xE2 => {
                if (payload.len >= 12 and std.mem.eql(u8, payload[0..12], "ICC_PROFILE\x00")) {
                    report.icc_bytes += payload.len + 4;
                } else {
                    report.other_meta_bytes += payload.len + 4;
                }
            },
            0xED => {
                report.iptc_bytes += payload.len + 4;
            },
            0xE3...0xEC, 0xEE, 0xEF => {
                if (marker == 0xEE and payload.len >= 5 and std.mem.eql(u8, payload[0..5], "Adobe")) {
                    report.other_meta_bytes += payload.len + 4;
                } else {
                    report.other_meta_bytes += payload.len + 4;
                }
            },
            0xFE => {
                report.com_bytes += payload.len + 4;
                report.addTextBlock("COM", "comment", @intCast(@min(payload.len, std.math.maxInt(u32))), payload);
            },
            else => {},
        }
    }
}

// ---------- PNG ----------

fn parsePng(report: *MetadataReport, data: []const u8) void {
    report.compression_info.set("PNG Deflate");
    if (data.len < 8) return;
    var i: usize = 8;
    while (i + 12 <= data.len) {
        const chunk_len: usize = readU32BE(data[i .. i + 4]);
        const ctype = data[i + 4 .. i + 8];
        if (chunk_len > data.len - (i + 12)) break;
        const payload = data[i + 8 .. i + 8 + chunk_len];
        const total_chunk = chunk_len + 12;
        i += total_chunk;

        if (std.mem.eql(u8, ctype, "IHDR") and payload.len >= 13) {
            report.width = readU32BE(payload[0..4]);
            report.height = readU32BE(payload[4..8]);
            report.bit_depth = payload[8];
            const color_type = payload[9];
            switch (color_type) {
                0 => {
                    report.channels = 1;
                    report.compression_info.set("PNG Grayscale");
                },
                2 => {
                    report.channels = 3;
                    report.compression_info.set("PNG RGB");
                },
                3 => {
                    report.channels = 1;
                    report.compression_info.set("PNG Indexed");
                },
                4 => {
                    report.channels = 2;
                    report.has_alpha = true;
                    report.compression_info.set("PNG Gray+Alpha");
                },
                6 => {
                    report.channels = 4;
                    report.has_alpha = true;
                    report.compression_info.set("PNG RGBA");
                },
                else => {},
            }
        } else if (std.mem.eql(u8, ctype, "tRNS")) {
            report.has_alpha = true;
        } else if (std.mem.eql(u8, ctype, "eXIf")) {
            report.exif_bytes += total_chunk;
            parseTiff(report, payload);
        } else if (std.mem.eql(u8, ctype, "iCCP")) {
            report.icc_bytes += total_chunk;
        } else if (std.mem.eql(u8, ctype, "tEXt")) {
            report.text_bytes += total_chunk;
            const nul = std.mem.indexOfScalar(u8, payload, 0) orelse payload.len;
            const key = payload[0..nul];
            const val = if (nul < payload.len) payload[nul + 1 ..] else "";
            report.addTextBlock("tEXt", key, @intCast(@min(chunk_len, std.math.maxInt(u32))), val);
        } else if (std.mem.eql(u8, ctype, "zTXt")) {
            report.text_bytes += total_chunk;
            const nul = std.mem.indexOfScalar(u8, payload, 0) orelse payload.len;
            report.addTextBlock("zTXt", payload[0..nul], @intCast(@min(chunk_len, std.math.maxInt(u32))), "<compressed>");
        } else if (std.mem.eql(u8, ctype, "iTXt")) {
            const nul = std.mem.indexOfScalar(u8, payload, 0) orelse payload.len;
            const key = payload[0..nul];
            if (std.mem.eql(u8, key, "XML:com.adobe.xmp")) {
                report.xmp_bytes += total_chunk;
            } else {
                report.text_bytes += total_chunk;
                var val_start = nul + 1;
                if (val_start + 2 <= payload.len) {
                    const comp_flag = payload[val_start];
                    val_start += 2;
                    if (std.mem.indexOfScalarPos(u8, payload, val_start, 0)) |lang_end| {
                        val_start = lang_end + 1;
                        if (std.mem.indexOfScalarPos(u8, payload, val_start, 0)) |tk_end| {
                            val_start = tk_end + 1;
                        }
                    }
                    const preview = if (comp_flag == 0 and val_start < payload.len) payload[val_start..] else "<compressed>";
                    report.addTextBlock("iTXt", key, @intCast(@min(chunk_len, std.math.maxInt(u32))), preview);
                }
            }
        } else if (std.mem.eql(u8, ctype, "tIME")) {
            report.other_meta_bytes += total_chunk;
        } else if (std.mem.eql(u8, ctype, "IEND")) {
            break;
        }
    }
}

// ---------- WebP ----------

fn parseWebp(report: *MetadataReport, data: []const u8) void {
    report.compression_info.set("WebP");
    if (data.len < 12) return;
    var i: usize = 12;
    while (i + 8 <= data.len) {
        const fourcc = data[i .. i + 4];
        const sz: usize = readU32LE(data[i + 4 .. i + 8]);
        const padded = sz + (sz & 1);
        if (sz > data.len - (i + 8)) break;
        const payload = data[i + 8 .. i + 8 + sz];
        const total = @min(data.len - i, 8 + padded);
        i += total;

        if (std.mem.eql(u8, fourcc, "VP8X") and payload.len >= 10) {
            const flags = readU32LE(payload[0..4]);
            report.has_alpha = (flags & 0x10) != 0;
            report.width = readU24LE(payload[4..7]) + 1;
            report.height = readU24LE(payload[7..10]) + 1;
            report.bit_depth = 8;
            report.channels = if (report.has_alpha) 4 else 3;
        } else if (std.mem.eql(u8, fourcc, "VP8L") and payload.len >= 5 and payload[0] == 0x2F) {
            const bits = readU32LE(payload[1..5]);
            if (report.width == 0) report.width = (bits & 0x3FFF) + 1;
            if (report.height == 0) report.height = ((bits >> 14) & 0x3FFF) + 1;
            if (((bits >> 28) & 1) != 0) report.has_alpha = true;
            report.bit_depth = 8;
            report.channels = if (report.has_alpha) 4 else 3;
            report.compression_info.set("WebP Lossless");
        } else if (std.mem.eql(u8, fourcc, "VP8 ") and payload.len >= 10) {
            if (payload[3] == 0x9D and payload[4] == 0x01 and payload[5] == 0x2A) {
                if (report.width == 0) report.width = readU16LE(payload[6..8]) & 0x3FFF;
                if (report.height == 0) report.height = readU16LE(payload[8..10]) & 0x3FFF;
            }
            report.bit_depth = 8;
            if (report.channels == 0) report.channels = 3;
            report.compression_info.set("WebP Lossy");
        } else if (std.mem.eql(u8, fourcc, "EXIF")) {
            report.exif_bytes += total;
            const tiff = if (payload.len >= 6 and std.mem.eql(u8, payload[0..6], "Exif\x00\x00")) payload[6..] else payload;
            parseTiff(report, tiff);
        } else if (std.mem.eql(u8, fourcc, "XMP ")) {
            report.xmp_bytes += total;
        } else if (std.mem.eql(u8, fourcc, "ICCP")) {
            report.icc_bytes += total;
        }
    }
}

// ---------- AVIF (ISOBMFF basic probe) ----------

fn parseAvif(report: *MetadataReport, data: []const u8) void {
    report.compression_info.set("AVIF (AV1)");
    report.bit_depth = 8;
    report.channels = 3;
    // Scan for `ispe` box (Image Spatial Extents) for dimensions.
    if (std.mem.indexOf(u8, data, "ispe")) |pos| {
        if (pos + 16 <= data.len) {
            report.width = readU32BE(data[pos + 8 .. pos + 12]);
            report.height = readU32BE(data[pos + 12 .. pos + 16]);
        }
    }
    if (std.mem.indexOf(u8, data, "Exif\x00\x00")) |pos| {
        parseTiff(report, data[pos + 6 ..]);
    }
}

// ---------- JXL (basic probe) ----------

fn parseJxl(report: *MetadataReport, data: []const u8) void {
    report.compression_info.set("JPEG XL");
    report.bit_depth = 8;
    report.channels = 3;
    if (std.mem.indexOf(u8, data, "Exif")) |pos| {
        if (pos + 10 < data.len and (std.mem.eql(u8, data[pos + 6 .. pos + 8], "II") or std.mem.eql(u8, data[pos + 6 .. pos + 8], "MM"))) {
            parseTiff(report, data[pos + 6 ..]);
        }
    }
}

// ---------- TIFF / EXIF IFD parser (zero-alloc, cycle-safe) ----------

const FieldMeta = struct {
    tag_id: u16,
    field_type: u16,
    count: u32,
    value_field: [4]u8,
};

fn fieldTypeSize(ft: u16) usize {
    return switch (ft) {
        1, 2, 6, 7 => 1,
        3, 8 => 2,
        4, 9, 11 => 4,
        5, 10, 12 => 8,
        else => 0,
    };
}

fn getFieldSlice(tiff: []const u8, f: FieldMeta, le: bool) ?[]const u8 {
    const unit = fieldTypeSize(f.field_type);
    if (unit == 0) return null;
    const total = std.math.mul(usize, @as(usize, f.count), unit) catch return null;
    if (total == 0) return null;
    if (total <= 4) {
        return null; // Caller should read inline from f.value_field[0..total]
    }
    const off: usize = readU32(&f.value_field, le);
    if (off >= tiff.len or total > tiff.len - off) return null;
    return tiff[off .. off + total];
}

fn readAsciiField(tiff: []const u8, f: FieldMeta, le: bool, out: anytype) void {
    const total = f.count;
    if (total == 0) return;
    if (total <= 4) {
        out.set(f.value_field[0..total]);
    } else if (getFieldSlice(tiff, f, le)) |s| {
        out.set(s);
    }
}

fn readU16Value(tiff: []const u8, f: FieldMeta, le: bool) ?u16 {
    if (f.count < 1) return null;
    if (f.field_type == 3) {
        return readU16(f.value_field[0..2], le);
    }
    if (f.field_type == 4) {
        const v = readU32(&f.value_field, le);
        return if (v <= 65535) @intCast(v) else null;
    }
    if (f.field_type == 1) {
        return f.value_field[0];
    }
    _ = tiff;
    return null;
}

fn readRationalPair(tiff: []const u8, f: FieldMeta, le: bool, idx: usize) ?struct { num: u32, den: u32 } {
    if (f.field_type != 5 or idx >= f.count) return null;
    const s = getFieldSlice(tiff, f, le) orelse return null;
    const base = idx * 8;
    if (base + 8 > s.len) return null;
    const num = readU32(s[base .. base + 4], le);
    const den = readU32(s[base + 4 .. base + 8], le);
    if (den == 0) return null;
    return .{ .num = num, .den = den };
}

fn readSRational(tiff: []const u8, f: FieldMeta, le: bool) ?f64 {
    if (f.field_type != 10 or f.count < 1) return null;
    const s = getFieldSlice(tiff, f, le) orelse return null;
    if (s.len < 8) return null;
    const num = readI32(s[0..4], le);
    const den = readI32(s[4..8], le);
    if (den == 0) return null;
    return @as(f64, @floatFromInt(num)) / @as(f64, @floatFromInt(den));
}

fn formatRawPreview(tiff: []const u8, f: FieldMeta, le: bool, buf: *[48]u8) []const u8 {
    if (f.field_type == 2) {
        if (f.count <= 4) {
            const n = @min(@as(usize, f.count), 4);
            return trimAsciiNull(f.value_field[0..n]);
        }
        if (getFieldSlice(tiff, f, le)) |s| return trimAsciiNull(s);
        return "<oob>";
    }
    if (f.field_type == 3 and f.count == 1) {
        return std.fmt.bufPrint(buf, "{d}", .{readU16(f.value_field[0..2], le)}) catch "";
    }
    if (f.field_type == 4 and f.count == 1) {
        return std.fmt.bufPrint(buf, "{d}", .{readU32(&f.value_field, le)}) catch "";
    }
    if (f.field_type == 1 and f.count <= 4) {
        var len: usize = 0;
        var k: usize = 0;
        while (k < f.count) : (k += 1) {
            const sep = if (k > 0) " " else "";
            const part = std.fmt.bufPrint(buf[len..], "{s}0x{X:0>2}", .{ sep, f.value_field[k] }) catch break;
            len += part.len;
        }
        return buf[0..len];
    }
    if (f.field_type == 5 and f.count == 1) {
        if (readRationalPair(tiff, f, le, 0)) |r| {
            return std.fmt.bufPrint(buf, "{d}/{d}", .{ r.num, r.den }) catch "";
        }
    }
    if (f.count <= 4 and fieldTypeSize(f.field_type) == 1) {
        return f.value_field[0..@as(usize, f.count)];
    }
    if (getFieldSlice(tiff, f, le)) |s| {
        const take = @min(s.len, 12);
        var len: usize = 0;
        for (s[0..take], 0..) |b, k| {
            const sep = if (k > 0) " " else "";
            const part = std.fmt.bufPrint(buf[len..], "{s}{X:0>2}", .{ sep, b }) catch break;
            len += part.len;
        }
        return buf[0..len];
    }
    return "<oob>";
}

const VisitedIfds = struct {
    offsets: [16]u32 = undefined,
    len: usize = 0,

    fn mark(self: *VisitedIfds, off: u32) bool {
        for (self.offsets[0..self.len]) |v| {
            if (v == off) return false; // cycle detected
        }
        if (self.len >= self.offsets.len) return false;
        self.offsets[self.len] = off;
        self.len += 1;
        return true;
    }
};

fn parseTiff(report: *MetadataReport, tiff: []const u8) void {
    if (tiff.len < 8) return;
    const le: bool = if (tiff[0] == 'I' and tiff[1] == 'I')
        true
    else if (tiff[0] == 'M' and tiff[1] == 'M')
        false
    else
        return;

    const magic = readU16(tiff[2..4], le);
    if (magic != 42) return;
    const ifd0_off = readU32(tiff[4..8], le);
    var visited: VisitedIfds = .{};
    parseIfd0(report, tiff, ifd0_off, le, &visited);
}

fn parseIfd0(report: *MetadataReport, tiff: []const u8, offset: u32, le: bool, visited: *VisitedIfds) void {
    if (offset < 8 or offset >= tiff.len or tiff.len - offset < 2) return;
    if (!visited.mark(offset)) return;

    const count = readU16(tiff[offset .. offset + 2], le);
    const max_entries = @min(@as(usize, count), 256);
    var pos: usize = offset + 2;
    var exif_off: ?u32 = null;
    var gps_off: ?u32 = null;

    var idx: usize = 0;
    while (idx < max_entries and pos + 12 <= tiff.len) : (idx += 1) {
        var vf: [4]u8 = undefined;
        @memcpy(&vf, tiff[pos + 8 .. pos + 12]);
        const f = FieldMeta{
            .tag_id = readU16(tiff[pos .. pos + 2], le),
            .field_type = readU16(tiff[pos + 2 .. pos + 4], le),
            .count = readU32(tiff[pos + 4 .. pos + 8], le),
            .value_field = vf,
        };
        pos += 12;

        switch (f.tag_id) {
            0x010F => readAsciiField(tiff, f, le, &report.make),
            0x0110 => readAsciiField(tiff, f, le, &report.model),
            0x0112 => {
                if (readU16Value(tiff, f, le)) |ori| {
                    if (ori >= 1 and ori <= 8) {
                        report.orientation = @intCast(ori);
                        report.has_orientation = true;
                    }
                }
            },
            0x0131 => readAsciiField(tiff, f, le, &report.software),
            0x013B => readAsciiField(tiff, f, le, &report.artist),
            0x8298 => readAsciiField(tiff, f, le, &report.copyright),
            0x8769 => {
                if (f.field_type == 4 and f.count == 1) {
                    exif_off = readU32(&f.value_field, le);
                }
            },
            0x8825 => {
                if (f.field_type == 4 and f.count == 1) {
                    gps_off = readU32(&f.value_field, le);
                }
            },
            else => {
                var pbuf: [48]u8 = undefined;
                report.addRawTag(.ifd0, f.tag_id, f.field_type, f.count, formatRawPreview(tiff, f, le, &pbuf));
            },
        }
    }

    if (exif_off) |eo| parseExifIfd(report, tiff, eo, le, visited);
    if (gps_off) |go| parseGpsIfd(report, tiff, go, le, visited);
}

fn parseExifIfd(report: *MetadataReport, tiff: []const u8, offset: u32, le: bool, visited: *VisitedIfds) void {
    if (offset < 8 or offset >= tiff.len or tiff.len - offset < 2) return;
    if (!visited.mark(offset)) return;

    const count = readU16(tiff[offset .. offset + 2], le);
    const max_entries = @min(@as(usize, count), 256);
    var pos: usize = offset + 2;

    var idx: usize = 0;
    while (idx < max_entries and pos + 12 <= tiff.len) : (idx += 1) {
        var vf: [4]u8 = undefined;
        @memcpy(&vf, tiff[pos + 8 .. pos + 12]);
        const f = FieldMeta{
            .tag_id = readU16(tiff[pos .. pos + 2], le),
            .field_type = readU16(tiff[pos + 2 .. pos + 4], le),
            .count = readU32(tiff[pos + 4 .. pos + 8], le),
            .value_field = vf,
        };
        pos += 12;

        switch (f.tag_id) {
            0x829A => {
                if (readRationalPair(tiff, f, le, 0)) |r| {
                    report.exposure_time_num = r.num;
                    report.exposure_time_den = r.den;
                    report.has_exposure_time = true;
                }
            },
            0x829D => {
                if (readRationalPair(tiff, f, le, 0)) |r| {
                    report.fnumber = @as(f64, @floatFromInt(r.num)) / @as(f64, @floatFromInt(r.den));
                    report.has_fnumber = true;
                }
            },
            0x8822 => {
                if (readU16Value(tiff, f, le)) |v| {
                    report.exposure_program = v;
                    report.has_exposure_program = true;
                }
            },
            0x8827 => {
                if (readU16Value(tiff, f, le)) |v| {
                    report.iso = v;
                    report.has_iso = true;
                }
            },
            0x9003 => readAsciiField(tiff, f, le, &report.date_time_original),
            0x9011 => readAsciiField(tiff, f, le, &report.offset_time_original),
            0x9291 => readAsciiField(tiff, f, le, &report.subsec_time_original),
            0x9204 => {
                if (readSRational(tiff, f, le)) |v| {
                    report.exposure_bias = v;
                    report.has_exposure_bias = true;
                }
            },
            0x9207 => {
                if (readU16Value(tiff, f, le)) |v| {
                    report.metering_mode = v;
                    report.has_metering_mode = true;
                }
            },
            0x9209 => {
                if (readU16Value(tiff, f, le)) |v| {
                    report.flash = v;
                    report.has_flash = true;
                }
            },
            0x920A => {
                if (readRationalPair(tiff, f, le, 0)) |r| {
                    report.focal_length = @as(f64, @floatFromInt(r.num)) / @as(f64, @floatFromInt(r.den));
                    report.has_focal_length = true;
                }
            },
            0xA001 => {
                if (readU16Value(tiff, f, le)) |v| {
                    report.color_space = v;
                    report.has_color_space = true;
                }
            },
            0xA403 => {
                if (readU16Value(tiff, f, le)) |v| {
                    report.white_balance = v;
                    report.has_white_balance = true;
                }
            },
            0xA405 => {
                if (readU16Value(tiff, f, le)) |v| {
                    report.focal_length_35mm = v;
                    report.has_focal_length_35mm = true;
                }
            },
            0xA433 => readAsciiField(tiff, f, le, &report.lens_make),
            0xA434 => readAsciiField(tiff, f, le, &report.lens_model),
            else => {
                var pbuf: [48]u8 = undefined;
                report.addRawTag(.exif, f.tag_id, f.field_type, f.count, formatRawPreview(tiff, f, le, &pbuf));
            },
        }
    }
}

fn parseGpsIfd(report: *MetadataReport, tiff: []const u8, offset: u32, le: bool, visited: *VisitedIfds) void {
    if (offset < 8 or offset >= tiff.len or tiff.len - offset < 2) return;
    if (!visited.mark(offset)) return;

    report.has_gps = true;
    const count = readU16(tiff[offset .. offset + 2], le);
    const max_entries = @min(@as(usize, count), 64);
    var pos: usize = offset + 2;

    var lat_ref: u8 = 'N';
    var lon_ref: u8 = 'E';
    var alt_ref: u8 = 0;
    var lat_dms: ?f64 = null;
    var lon_dms: ?f64 = null;
    var alt_val: ?f64 = null;

    var idx: usize = 0;
    while (idx < max_entries and pos + 12 <= tiff.len) : (idx += 1) {
        var vf: [4]u8 = undefined;
        @memcpy(&vf, tiff[pos + 8 .. pos + 12]);
        const f = FieldMeta{
            .tag_id = readU16(tiff[pos .. pos + 2], le),
            .field_type = readU16(tiff[pos + 2 .. pos + 4], le),
            .count = readU32(tiff[pos + 4 .. pos + 8], le),
            .value_field = vf,
        };
        pos += 12;

        switch (f.tag_id) {
            0x0001 => {
                if (f.count >= 1) lat_ref = f.value_field[0];
            },
            0x0002 => {
                const d = readRationalPair(tiff, f, le, 0) orelse continue;
                const m = readRationalPair(tiff, f, le, 1) orelse continue;
                const s = readRationalPair(tiff, f, le, 2) orelse continue;
                lat_dms = (@as(f64, @floatFromInt(d.num)) / @as(f64, @floatFromInt(d.den))) +
                    (@as(f64, @floatFromInt(m.num)) / @as(f64, @floatFromInt(m.den))) / 60.0 +
                    (@as(f64, @floatFromInt(s.num)) / @as(f64, @floatFromInt(s.den))) / 3600.0;
            },
            0x0003 => {
                if (f.count >= 1) lon_ref = f.value_field[0];
            },
            0x0004 => {
                const d = readRationalPair(tiff, f, le, 0) orelse continue;
                const m = readRationalPair(tiff, f, le, 1) orelse continue;
                const s = readRationalPair(tiff, f, le, 2) orelse continue;
                lon_dms = (@as(f64, @floatFromInt(d.num)) / @as(f64, @floatFromInt(d.den))) +
                    (@as(f64, @floatFromInt(m.num)) / @as(f64, @floatFromInt(m.den))) / 60.0 +
                    (@as(f64, @floatFromInt(s.num)) / @as(f64, @floatFromInt(s.den))) / 3600.0;
            },
            0x0005 => {
                if (f.count >= 1) alt_ref = f.value_field[0];
            },
            0x0006 => {
                if (readRationalPair(tiff, f, le, 0)) |r| {
                    alt_val = @as(f64, @floatFromInt(r.num)) / @as(f64, @floatFromInt(r.den));
                }
            },
            0x0007 => {
                if (readRationalPair(tiff, f, le, 0)) |hh| {
                    if (readRationalPair(tiff, f, le, 1)) |mm| {
                        if (readRationalPair(tiff, f, le, 2)) |ss| {
                            var tbuf: [24]u8 = undefined;
                            const ts = std.fmt.bufPrint(&tbuf, "{d:0>2}:{d:0>2}:{d:0>2} UTC", .{
                                hh.num / hh.den,
                                mm.num / mm.den,
                                ss.num / ss.den,
                            }) catch "";
                            report.gps_timestamp.set(ts);
                        }
                    }
                }
            },
            0x001D => readAsciiField(tiff, f, le, &report.gps_datestamp),
            else => {
                var pbuf: [48]u8 = undefined;
                report.addRawTag(.gps, f.tag_id, f.field_type, f.count, formatRawPreview(tiff, f, le, &pbuf));
            },
        }
    }

    if (lat_dms) |lat| {
        report.gps_lat = if (lat_ref == 'S' or lat_ref == 's') -lat else lat;
        report.has_gps_lat = true;
    }
    if (lon_dms) |lon| {
        report.gps_lon = if (lon_ref == 'W' or lon_ref == 'w') -lon else lon;
        report.has_gps_lon = true;
    }
    if (alt_val) |alt| {
        report.gps_alt_m = if (alt_ref == 1) -alt else alt;
        report.has_gps_alt = true;
    }
}

// ---------- Formatting helpers ----------

pub fn orientationLabel(ori: u8) []const u8 {
    return switch (ori) {
        1 => "Normal (0°)",
        2 => "Mirror Horizontal",
        3 => "Rotate 180°",
        4 => "Mirror Vertical",
        5 => "Mirror Horizontal + Rotate 270°",
        6 => "Rotate 90° CW",
        7 => "Mirror Horizontal + Rotate 90°",
        8 => "Rotate 270° CW",
        else => "Unknown",
    };
}

pub fn formatExposureTime(buf: []u8, num: u32, den: u32) []const u8 {
    if (num == 0 or den == 0) return "0 s";
    const dec = @as(f64, @floatFromInt(num)) / @as(f64, @floatFromInt(den));
    if (num < den) {
        const inv = @as(f64, @floatFromInt(den)) / @as(f64, @floatFromInt(num));
        return std.fmt.bufPrint(buf, "1/{d:.0} s ({d:.5} s)", .{ inv, dec }) catch "";
    }
    return std.fmt.bufPrint(buf, "{d}/{d} s ({d:.3} s)", .{ num, den, dec }) catch "";
}

pub fn exposureProgramLabel(v: u16) []const u8 {
    return switch (v) {
        0 => "Not defined",
        1 => "Manual",
        2 => "Normal program",
        3 => "Aperture priority",
        4 => "Shutter priority",
        5 => "Creative program",
        6 => "Action program",
        7 => "Portrait mode",
        8 => "Landscape mode",
        else => "Other",
    };
}

pub fn meteringModeLabel(v: u16) []const u8 {
    return switch (v) {
        0 => "Unknown",
        1 => "Average",
        2 => "Center-weighted",
        3 => "Spot",
        4 => "Multi-spot",
        5 => "Pattern",
        6 => "Partial",
        else => "Other",
    };
}

pub fn whiteBalanceLabel(v: u16) []const u8 {
    return if (v == 0) "Auto" else "Manual";
}

pub fn colorSpaceLabel(v: u16) []const u8 {
    return switch (v) {
        1 => "sRGB",
        0xFFFF => "Uncalibrated",
        else => "Other",
    };
}

pub fn formatReport(report: *const MetadataReport, writer: *std.Io.Writer) !void {
    try writer.writeAll("=== File & Image ===\n");
    try writer.print("Filename: {s}\n", .{report.filename.slice()});
    try writer.print("Path: {s}\n", .{report.full_path.slice()});
    try writer.print("Format: {s}\n", .{report.format.name()});
    try writer.print("MIME Type: {s}\n", .{report.format.mimeType()});
    try writer.print("File Size: {d} bytes\n", .{report.file_size});
    try writer.print("Dimensions: {d}x{d} ({d:.2} MP)\n", .{ report.width, report.height, report.megapixels() });
    try writer.print("Bit Depth: {d}-bit\n", .{report.bit_depth});
    try writer.print("Channels: {d}\n", .{report.channels});
    try writer.print("Alpha: {s}\n", .{if (report.has_alpha) "yes" else "no"});
    if (!report.compression_info.isEmpty()) {
        try writer.print("Compression: {s}\n", .{report.compression_info.slice()});
    }
    try writer.print("Metadata Bytes Total: {d} bytes\n", .{report.metadata_bytes_total});

    try writer.writeAll("\n=== Camera & Exposure ===\n");
    if (!report.make.isEmpty()) try writer.print("Make: {s}\n", .{report.make.slice()});
    if (!report.model.isEmpty()) try writer.print("Model: {s}\n", .{report.model.slice()});
    if (!report.lens_make.isEmpty()) try writer.print("LensMake: {s}\n", .{report.lens_make.slice()});
    if (!report.lens_model.isEmpty()) try writer.print("LensModel: {s}\n", .{report.lens_model.slice()});
    if (!report.software.isEmpty()) try writer.print("Software: {s}\n", .{report.software.slice()});
    if (!report.artist.isEmpty()) try writer.print("Artist: {s}\n", .{report.artist.slice()});
    if (!report.copyright.isEmpty()) try writer.print("Copyright: {s}\n", .{report.copyright.slice()});
    try writer.print("Orientation: {d} ({s})\n", .{ report.orientation, orientationLabel(report.orientation) });
    if (!report.date_time_original.isEmpty()) try writer.print("DateTimeOriginal: {s}\n", .{report.date_time_original.slice()});
    if (!report.subsec_time_original.isEmpty()) try writer.print("SubSecTimeOriginal: {s}\n", .{report.subsec_time_original.slice()});
    if (!report.offset_time_original.isEmpty()) try writer.print("OffsetTimeOriginal: {s}\n", .{report.offset_time_original.slice()});
    if (report.has_exposure_time) {
        var ebuf: [64]u8 = undefined;
        try writer.print("ExposureTime: {s}\n", .{formatExposureTime(&ebuf, report.exposure_time_num, report.exposure_time_den)});
    }
    if (report.has_fnumber) try writer.print("FNumber: f/{d:.1}\n", .{report.fnumber});
    if (report.has_iso) try writer.print("ISO: {d}\n", .{report.iso});
    if (report.has_exposure_bias) try writer.print("ExposureBiasValue: {d:.2} EV\n", .{report.exposure_bias});
    if (report.has_exposure_program) try writer.print("ExposureProgram: {s}\n", .{exposureProgramLabel(report.exposure_program)});
    if (report.has_metering_mode) try writer.print("MeteringMode: {s}\n", .{meteringModeLabel(report.metering_mode)});
    if (report.has_flash) try writer.print("Flash: 0x{X:0>2} ({s})\n", .{ report.flash, if ((report.flash & 1) != 0) "fired" else "did not fire" });
    if (report.has_focal_length) try writer.print("FocalLength: {d:.1} mm\n", .{report.focal_length});
    if (report.has_focal_length_35mm) try writer.print("FocalLengthIn35mmFilm: {d} mm\n", .{report.focal_length_35mm});
    if (report.has_white_balance) try writer.print("WhiteBalance: {s}\n", .{whiteBalanceLabel(report.white_balance)});
    if (report.has_color_space) try writer.print("ColorSpace: {s}\n", .{colorSpaceLabel(report.color_space)});

    try writer.writeAll("\n=== GPS ===\n");
    if (report.has_gps) {
        try writer.writeAll("GPS Status: PRESENT (privacy-sensitive)\n");
        if (report.has_gps_lat) try writer.print("Latitude: {d:.6} deg ({s})\n", .{ report.gps_lat, if (report.gps_lat >= 0) "N" else "S" });
        if (report.has_gps_lon) try writer.print("Longitude: {d:.6} deg ({s})\n", .{ report.gps_lon, if (report.gps_lon >= 0) "E" else "W" });
        if (report.has_gps_alt) try writer.print("Altitude: {d:.1} m\n", .{report.gps_alt_m});
        if (!report.gps_timestamp.isEmpty()) try writer.print("GPS Timestamp: {s}\n", .{report.gps_timestamp.slice()});
        if (!report.gps_datestamp.isEmpty()) try writer.print("GPS DateStamp: {s}\n", .{report.gps_datestamp.slice()});
    } else {
        try writer.writeAll("GPS Status: none\n");
    }

    try writer.writeAll("\n=== Extra Blocks ===\n");
    if (report.exif_bytes > 0) try writer.print("EXIF: {d} bytes\n", .{report.exif_bytes}) else try writer.writeAll("EXIF: none\n");
    if (report.xmp_bytes > 0) try writer.print("XMP: {d} bytes\n", .{report.xmp_bytes}) else try writer.writeAll("XMP: none\n");
    if (report.iptc_bytes > 0) try writer.print("IPTC: {d} bytes\n", .{report.iptc_bytes}) else try writer.writeAll("IPTC: none\n");
    if (report.icc_bytes > 0) try writer.print("ICC Profile: {d} bytes\n", .{report.icc_bytes}) else try writer.writeAll("ICC Profile: none\n");
    if (report.text_bytes > 0) try writer.print("Text Chunks: {d} bytes\n", .{report.text_bytes}) else try writer.writeAll("Text Chunks: none\n");
    if (report.com_bytes > 0) try writer.print("JPEG COM: {d} bytes\n", .{report.com_bytes}) else try writer.writeAll("JPEG COM: none\n");

    if (report.text_block_count > 0) {
        for (report.text_blocks[0..report.text_block_count]) |*tb| {
            try writer.print("  [{s}] {s} ({d} B): {s}\n", .{ tb.kind.slice(), tb.key.slice(), tb.size_bytes, tb.preview.slice() });
        }
    }

    if (report.raw_tag_count > 0) {
        try writer.writeAll("\n=== Raw / Unknown Tags ===\n");
        for (report.raw_tags[0..report.raw_tag_count]) |*rt| {
            try writer.print("  [{s}] 0x{X:0>4} (type={d}, count={d}): {s}\n", .{
                @tagName(rt.ifd),
                rt.tag_id,
                rt.field_type,
                rt.count,
                rt.preview.slice(),
            });
        }
    }
}
