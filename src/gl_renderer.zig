const std = @import("std");
const state = @import("state.zig");
const metadata = @import("metadata.zig");
const decoder = @import("decoder.zig");

// =========================================================================
// Pure math helpers (tested directly without requiring an EGL/GL context)
// =========================================================================

pub const min_zoom: f64 = 0.05;
pub const max_zoom: f64 = 32.0;
pub const fallback_tile_size: u32 = 2048;

pub const TileRect = struct {
    x: u32,
    y: u32,
    w: u32,
    h: u32,
};

pub const ZoomState = struct {
    scale: f64 = 1.0,
    pan_x: f64 = 0.0,
    pan_y: f64 = 0.0,
};

/// 2x2 matrix transforming centered UV (u - 0.5, v - 0.5) in row-major order.
/// First applies user CW rotation (0..3), then inverse EXIF orientation (1..8)
/// so the image appears upright on screen with zero CPU pixel rotation.
pub fn orientationUvMatrix(exif_orientation: u8, user_rot_steps: u2) [4]f32 {
    const e: [4]f32 = switch (exif_orientation) {
        1 => .{ 1, 0, 0, 1 },
        2 => .{ -1, 0, 0, 1 },
        3 => .{ -1, 0, 0, -1 },
        4 => .{ 1, 0, 0, -1 },
        5 => .{ 0, 1, 1, 0 },
        6 => .{ 0, 1, -1, 0 },
        7 => .{ 0, -1, -1, 0 },
        8 => .{ 0, -1, 1, 0 },
        else => .{ 1, 0, 0, 1 },
    };
    const u: [4]f32 = switch (user_rot_steps) {
        0 => .{ 1, 0, 0, 1 },
        1 => .{ 0, 1, -1, 0 },
        2 => .{ -1, 0, 0, -1 },
        3 => .{ 0, -1, 1, 0 },
    };
    return .{
        e[0] * u[0] + e[1] * u[2],
        e[0] * u[1] + e[1] * u[3],
        e[2] * u[0] + e[3] * u[2],
        e[2] * u[1] + e[3] * u[3],
    };
}

pub fn isQuarterTurnSwapped(exif_orientation: u8, user_rot_steps: u2) bool {
    const exif_swap = exif_orientation >= 5 and exif_orientation <= 8;
    const user_swap = (user_rot_steps & 1) == 1;
    return exif_swap != user_swap;
}

pub fn transformUv(exif_orientation: u8, user_rot_steps: u2, u: f32, v: f32) [2]f32 {
    const m = orientationUvMatrix(exif_orientation, user_rot_steps);
    const dx = u - 0.5;
    const dy = v - 0.5;
    return .{
        m[0] * dx + m[1] * dy + 0.5,
        m[2] * dx + m[3] * dy + 0.5,
    };
}

/// Cursor-anchored zoom keeping the image-space point under (cursor_x, cursor_y) invariant.
pub fn zoomAnchored(
    cur: ZoomState,
    cursor_x: f64,
    cursor_y: f64,
    win_w: f64,
    win_h: f64,
    new_scale_raw: f64,
) ZoomState {
    const s1 = std.math.clamp(cur.scale, min_zoom, max_zoom);
    const s2 = std.math.clamp(new_scale_raw, min_zoom, max_zoom);
    const cx = cursor_x - win_w * 0.5;
    const cy = cursor_y - win_h * 0.5;
    const img_x = (cx - cur.pan_x) / s1;
    const img_y = (cy - cur.pan_y) / s1;
    return .{
        .scale = s2,
        .pan_x = cx - img_x * s2,
        .pan_y = cy - img_y * s2,
    };
}

pub fn computeFitScale(img_w: u32, img_h: u32, win_w: f64, win_h: f64, exif_ori: u8, user_rot: u2) f64 {
    if (img_w == 0 or img_h == 0 or win_w <= 0 or win_h <= 0) return 1.0;
    const swap = isQuarterTurnSwapped(exif_ori, user_rot);
    const dw: f64 = @floatFromInt(if (swap) img_h else img_w);
    const dh: f64 = @floatFromInt(if (swap) img_w else img_h);
    const s = @min(win_w / dw, win_h / dh);
    return std.math.clamp(s, min_zoom, max_zoom);
}

/// Partition an image into exact non-overlapping tiles <= tile_size.
pub fn splitTiles(allocator: std.mem.Allocator, img_w: u32, img_h: u32, tile_size: u32) ![]TileRect {
    if (img_w == 0 or img_h == 0 or tile_size == 0) {
        return try allocator.alloc(TileRect, 0);
    }
    const cols: u32 = (img_w + tile_size - 1) / tile_size;
    const rows: u32 = (img_h + tile_size - 1) / tile_size;
    const count = @as(usize, cols) * @as(usize, rows);
    var out = try allocator.alloc(TileRect, count);

    var idx: usize = 0;
    var y: u32 = 0;
    while (y < img_h) : (y += tile_size) {
        const th = @min(tile_size, img_h - y);
        var x: u32 = 0;
        while (x < img_w) : (x += tile_size) {
            const tw = @min(tile_size, img_w - x);
            out[idx] = .{ .x = x, .y = y, .w = tw, .h = th };
            idx += 1;
        }
    }
    return out;
}

// =========================================================================
// Embedded 5x7 ASCII glyph bitmap converted to an SDF texture at GL init
// =========================================================================

const glyph_w = 5;
const glyph_h = 7;
const cell_w = 16;
const cell_h = 20;
const atlas_cols = 16;
const atlas_rows = 6;
const atlas_w = atlas_cols * cell_w;
const atlas_h = atlas_rows * cell_h;

const font5x7: [95][5]u8 = .{
    .{ 0x00, 0x00, 0x00, 0x00, 0x00 }, .{ 0x00, 0x00, 0x5F, 0x00, 0x00 },
    .{ 0x00, 0x07, 0x00, 0x07, 0x00 }, .{ 0x14, 0x7F, 0x14, 0x7F, 0x14 },
    .{ 0x24, 0x2A, 0x7F, 0x2A, 0x12 }, .{ 0x23, 0x13, 0x08, 0x64, 0x62 },
    .{ 0x36, 0x49, 0x55, 0x22, 0x50 }, .{ 0x00, 0x05, 0x03, 0x00, 0x00 },
    .{ 0x00, 0x1C, 0x22, 0x41, 0x00 }, .{ 0x00, 0x41, 0x22, 0x1C, 0x00 },
    .{ 0x14, 0x08, 0x3E, 0x08, 0x14 }, .{ 0x08, 0x08, 0x3E, 0x08, 0x08 },
    .{ 0x00, 0x50, 0x30, 0x00, 0x00 }, .{ 0x08, 0x08, 0x08, 0x08, 0x08 },
    .{ 0x00, 0x60, 0x60, 0x00, 0x00 }, .{ 0x20, 0x10, 0x08, 0x04, 0x02 },
    .{ 0x3E, 0x51, 0x49, 0x45, 0x3E }, .{ 0x00, 0x42, 0x7F, 0x40, 0x00 },
    .{ 0x42, 0x61, 0x51, 0x49, 0x46 }, .{ 0x21, 0x41, 0x45, 0x4B, 0x31 },
    .{ 0x18, 0x14, 0x12, 0x7F, 0x10 }, .{ 0x27, 0x45, 0x45, 0x45, 0x39 },
    .{ 0x3C, 0x4A, 0x49, 0x49, 0x30 }, .{ 0x01, 0x71, 0x09, 0x05, 0x03 },
    .{ 0x36, 0x49, 0x49, 0x49, 0x36 }, .{ 0x06, 0x49, 0x49, 0x29, 0x1E },
    .{ 0x00, 0x36, 0x36, 0x00, 0x00 }, .{ 0x00, 0x56, 0x36, 0x00, 0x00 },
    .{ 0x08, 0x14, 0x22, 0x41, 0x00 }, .{ 0x14, 0x14, 0x14, 0x14, 0x14 },
    .{ 0x00, 0x41, 0x22, 0x14, 0x08 }, .{ 0x02, 0x01, 0x51, 0x09, 0x06 },
    .{ 0x32, 0x49, 0x79, 0x41, 0x3E }, .{ 0x7E, 0x11, 0x11, 0x11, 0x7E },
    .{ 0x7F, 0x49, 0x49, 0x49, 0x36 }, .{ 0x3E, 0x41, 0x41, 0x41, 0x22 },
    .{ 0x7F, 0x41, 0x41, 0x22, 0x1C }, .{ 0x7F, 0x49, 0x49, 0x49, 0x41 },
    .{ 0x7F, 0x09, 0x09, 0x09, 0x01 }, .{ 0x3E, 0x41, 0x49, 0x49, 0x7A },
    .{ 0x7F, 0x08, 0x08, 0x08, 0x7F }, .{ 0x00, 0x41, 0x7F, 0x41, 0x00 },
    .{ 0x20, 0x40, 0x41, 0x3F, 0x01 }, .{ 0x7F, 0x08, 0x14, 0x22, 0x41 },
    .{ 0x7F, 0x40, 0x40, 0x40, 0x40 }, .{ 0x7F, 0x02, 0x0C, 0x02, 0x7F },
    .{ 0x7F, 0x04, 0x08, 0x10, 0x7F }, .{ 0x3E, 0x41, 0x41, 0x41, 0x3E },
    .{ 0x7F, 0x09, 0x09, 0x09, 0x06 }, .{ 0x3E, 0x41, 0x51, 0x21, 0x5E },
    .{ 0x7F, 0x09, 0x19, 0x29, 0x46 }, .{ 0x46, 0x49, 0x49, 0x49, 0x31 },
    .{ 0x01, 0x01, 0x7F, 0x01, 0x01 }, .{ 0x3F, 0x40, 0x40, 0x40, 0x3F },
    .{ 0x1F, 0x20, 0x40, 0x20, 0x1F }, .{ 0x3F, 0x40, 0x38, 0x40, 0x3F },
    .{ 0x63, 0x14, 0x08, 0x14, 0x63 }, .{ 0x07, 0x08, 0x70, 0x08, 0x07 },
    .{ 0x61, 0x51, 0x49, 0x45, 0x43 }, .{ 0x00, 0x7F, 0x41, 0x41, 0x00 },
    .{ 0x02, 0x04, 0x08, 0x10, 0x20 }, .{ 0x00, 0x41, 0x41, 0x7F, 0x00 },
    .{ 0x04, 0x02, 0x01, 0x02, 0x04 }, .{ 0x40, 0x40, 0x40, 0x40, 0x40 },
    .{ 0x00, 0x01, 0x02, 0x04, 0x00 }, .{ 0x20, 0x54, 0x54, 0x54, 0x78 },
    .{ 0x7F, 0x48, 0x44, 0x44, 0x38 }, .{ 0x38, 0x44, 0x44, 0x44, 0x20 },
    .{ 0x38, 0x44, 0x44, 0x48, 0x7F }, .{ 0x38, 0x54, 0x54, 0x54, 0x18 },
    .{ 0x08, 0x7E, 0x09, 0x01, 0x02 }, .{ 0x0C, 0x52, 0x52, 0x52, 0x3E },
    .{ 0x7F, 0x08, 0x04, 0x04, 0x78 }, .{ 0x00, 0x44, 0x7D, 0x40, 0x00 },
    .{ 0x20, 0x40, 0x44, 0x3D, 0x00 }, .{ 0x7F, 0x10, 0x28, 0x44, 0x00 },
    .{ 0x00, 0x41, 0x7F, 0x40, 0x00 }, .{ 0x7C, 0x04, 0x18, 0x04, 0x78 },
    .{ 0x7C, 0x08, 0x04, 0x04, 0x78 }, .{ 0x38, 0x44, 0x44, 0x44, 0x38 },
    .{ 0x7C, 0x14, 0x14, 0x14, 0x08 }, .{ 0x08, 0x14, 0x14, 0x18, 0x7C },
    .{ 0x7C, 0x08, 0x04, 0x04, 0x08 }, .{ 0x48, 0x54, 0x54, 0x54, 0x20 },
    .{ 0x04, 0x3F, 0x44, 0x40, 0x20 }, .{ 0x3C, 0x40, 0x40, 0x20, 0x7C },
    .{ 0x1C, 0x20, 0x40, 0x20, 0x1C }, .{ 0x3C, 0x40, 0x30, 0x40, 0x3C },
    .{ 0x44, 0x28, 0x10, 0x28, 0x44 }, .{ 0x0C, 0x50, 0x50, 0x50, 0x3C },
    .{ 0x44, 0x64, 0x54, 0x4C, 0x44 }, .{ 0x00, 0x08, 0x36, 0x41, 0x00 },
    .{ 0x00, 0x00, 0x7F, 0x00, 0x00 }, .{ 0x00, 0x41, 0x36, 0x08, 0x00 },
    .{ 0x08, 0x04, 0x08, 0x10, 0x08 },
};

fn buildSdfFontAtlas(out: *[atlas_w * atlas_h]u8) void {
    const scale_px = 2;
    const pad_x = (cell_w - glyph_w * scale_px) / 2;
    const pad_y = (cell_h - glyph_h * scale_px) / 2;
    const spread: f32 = 3.0;

    @memset(out, 0);
    for (font5x7, 0..) |cols, gi| {
        const cx = (gi % atlas_cols) * cell_w;
        const cy = (gi / atlas_cols) * cell_h;

        var py: usize = 0;
        while (py < cell_h) : (py += 1) {
            var px: usize = 0;
            while (px < cell_w) : (px += 1) {
                const inside = blk: {
                    if (px < pad_x or py < pad_y) break :blk false;
                    const gx = (px - pad_x) / scale_px;
                    const gy = (py - pad_y) / scale_px;
                    if (gx >= glyph_w or gy >= glyph_h) break :blk false;
                    break :blk ((cols[gx] >> @intCast(gy)) & 1) != 0;
                };

                var best_d2: f32 = 1e9;
                const fx: f32 = @floatFromInt(px);
                const fy: f32 = @floatFromInt(py);
                var sy: usize = 0;
                while (sy < cell_h) : (sy += 1) {
                    var sx: usize = 0;
                    while (sx < cell_w) : (sx += 1) {
                        const s_in = blk: {
                            if (sx < pad_x or sy < pad_y) break :blk false;
                            const gx = (sx - pad_x) / scale_px;
                            const gy = (sy - pad_y) / scale_px;
                            if (gx >= glyph_w or gy >= glyph_h) break :blk false;
                            break :blk ((cols[gx] >> @intCast(gy)) & 1) != 0;
                        };
                        if (s_in != inside) {
                            const dx = fx - @as(f32, @floatFromInt(sx));
                            const dy = fy - @as(f32, @floatFromInt(sy));
                            const d2 = dx * dx + dy * dy;
                            if (d2 < best_d2) best_d2 = d2;
                        }
                    }
                }
                const dist = @sqrt(best_d2);
                const signed = if (inside) dist else -dist;
                const norm = std.math.clamp(0.5 + signed / (2.0 * spread), 0.0, 1.0);
                out[(cy + py) * atlas_w + (cx + px)] = @intFromFloat(@round(norm * 255.0));
            }
        }
    }
}

// =========================================================================
// Thin C shim interface for EGL + OpenGL ES 3.00
// =========================================================================

const LumenGl = opaque {};

const CTileRect = extern struct {
    x: u32,
    y: u32,
    w: u32,
    h: u32,
};

const UiVertex = extern struct {
    x: f32,
    y: f32,
    u: f32,
    v: f32,
    r: f32,
    g: f32,
    b: f32,
    a: f32,
};

extern fn lumen_gl_create(wl: *anyopaque, sdf_atlas: [*]const u8, atlas_w: u32, atlas_h: u32) ?*LumenGl;
extern fn lumen_gl_destroy(gl: *LumenGl) void;
extern fn lumen_gl_max_tex_size(gl: *LumenGl) u32;
extern fn lumen_gl_clear_tiles(gl: *LumenGl) void;
extern fn lumen_gl_upload_tile(gl: *LumenGl, pixels: [*]const u8, img_w: u32, img_h: u32, rect: CTileRect, is_tiled: c_int) c_int;
extern fn lumen_gl_render(
    gl: *LumenGl,
    win_w: i32,
    win_h: i32,
    scale_factor: f32,
    backdrop_mode: i32,
    img_w: u32,
    img_h: u32,
    pan_x: f32,
    pan_y: f32,
    zoom_scale: f32,
    uv_mat: *const [4]f32,
    rects: [*]const UiVertex,
    rect_count: usize,
    text_verts: [*]const UiVertex,
    text_count: usize,
) void;

pub const OverlayMode = enum {
    none,
    summary,
    inspector,
    strip_prompt,
};

pub const Rect = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,

    pub fn contains(self: Rect, px: f32, py: f32) bool {
        return px >= self.x and px < self.x + self.w and py >= self.y and py < self.y + self.h;
    }

    pub fn overlaps(self: Rect, other: Rect) bool {
        return self.x < other.x + other.w and other.x < self.x + self.w and
            self.y < other.y + other.h and other.y < self.y + self.h;
    }
};

pub const ButtonId = enum {
    prev,
    next,
    zoom_out,
    zoom_toggle,
    zoom_in,
    rot_left,
    rot_right,
    backdrop,
    info,
    strip,
    fullscreen,
    drawer_copy,
    drawer_close,
    prompt_strip,
    prompt_keep_icc,
    prompt_cancel,
};

pub const ButtonSpec = struct {
    id: ButtonId,
    rect: Rect,
    label: []const u8,
    tooltip: []const u8,
};

pub const toolbar_button_count = 11;

pub const UiLayout = struct {
    toolbar_rect: Rect,
    info_rect: Rect,
    toolbar_buttons: [toolbar_button_count]ButtonSpec,
    drawer_rect: Rect,
    drawer_header_rect: Rect,
    drawer_buttons: [2]ButtonSpec,
    prompt_rect: Rect,
    prompt_buttons: [3]ButtonSpec,

    pub fn hitTest(self: *const UiLayout, px: f32, py: f32, mode: OverlayMode, show_toolbar: bool) ?ButtonId {
        if (px < 0 or py < 0) return null;
        if (mode == .strip_prompt) {
            for (self.prompt_buttons) |b| {
                if (b.rect.contains(px, py)) return b.id;
            }
            return null;
        }
        if (mode == .inspector) {
            for (self.drawer_buttons) |b| {
                if (b.rect.contains(px, py)) return b.id;
            }
            if (self.drawer_rect.contains(px, py)) return null;
        }
        if (show_toolbar) {
            for (self.toolbar_buttons) |b| {
                if (b.rect.contains(px, py)) return b.id;
            }
        }
        return null;
    }

    pub fn isOverInteractiveUi(self: *const UiLayout, px: f32, py: f32, mode: OverlayMode, show_toolbar: bool) bool {
        if (px < 0 or py < 0) return false;
        if (mode == .strip_prompt and self.prompt_rect.contains(px, py)) return true;
        if (mode == .inspector and self.drawer_rect.contains(px, py)) return true;
        if (show_toolbar and self.toolbar_rect.contains(px, py)) return true;
        return false;
    }

    pub fn findButton(self: *const UiLayout, id: ButtonId) ?ButtonSpec {
        for (self.toolbar_buttons) |b| {
            if (b.id == id) return b;
        }
        for (self.drawer_buttons) |b| {
            if (b.id == id) return b;
        }
        for (self.prompt_buttons) |b| {
            if (b.id == id) return b;
        }
        return null;
    }
};

pub fn computeUiLayout(
    fw_raw: f32,
    fh_raw: f32,
    sf_raw: f32,
    fit_mode: bool,
    keep_icc: bool,
    backdrop: state.BackdropMode,
) UiLayout {
    const fw = @max(fw_raw, 1.0);
    const fh = @max(fh_raw, 1.0);
    const sf = @max(sf_raw, 0.5);

    const bar_margin = @min(12.0 * sf, fw * 0.02);
    const bar_w = @min(fw - bar_margin * 2.0, 1140.0 * sf);
    const bar_h = 44.0 * sf;
    const bar_x = (fw - bar_w) * 0.5;
    const bar_y = fh - bar_h - 14.0 * sf;
    const toolbar_rect = Rect{ .x = bar_x, .y = bar_y, .w = bar_w, .h = bar_h };

    const wide = bar_w >= 780.0 * sf;
    const pad_x = if (wide) 12.0 * sf else 8.0 * sf;
    const gap = if (wide) 4.0 * sf else 2.0 * sf;
    const btn_h = 30.0 * sf;
    const btn_y = bar_y + (bar_h - btn_h) * 0.5;
    const base_w = if (wide) 34.0 * sf else 24.0 * sf;
    const toggle_w = if (wide) 46.0 * sf else 34.0 * sf;

    var widths = [toolbar_button_count]f32{
        base_w, base_w, base_w, toggle_w, base_w,
        base_w, base_w, base_w, base_w, base_w, base_w,
    };
    var total_btns_w: f32 = gap * @as(f32, toolbar_button_count - 1);
    for (widths) |w| total_btns_w += w;

    // Shrink gracefully if viewport is extremely narrow (< 480 px)
    const max_btns_w = @max(110.0, bar_w - pad_x * 2.0 - 80.0 * sf);
    if (total_btns_w > max_btns_w) {
        const avail_w = @max(110.0, bar_w - pad_x * 2.0 - gap * @as(f32, toolbar_button_count - 1));
        const ratio = @min(1.0, avail_w / (total_btns_w - gap * @as(f32, toolbar_button_count - 1)));
        total_btns_w = gap * @as(f32, toolbar_button_count - 1);
        for (&widths) |*w| {
            w.* = @max(8.0, w.* * ratio);
            total_btns_w += w.*;
        }
    }

    const btns_start_x = bar_x + bar_w - pad_x - total_btns_w;
    const info_w = @max(0.0, btns_start_x - (bar_x + pad_x) - 8.0 * sf);
    const info_rect = Rect{ .x = bar_x + pad_x, .y = bar_y, .w = info_w, .h = bar_h };

    const bg_tip: []const u8 = switch (backdrop) {
        .dark => "Backdrop: dark",
        .light => "Backdrop: light",
        .checker => "Backdrop: checker",
    };

    const defs = [toolbar_button_count]struct { id: ButtonId, label: []const u8, tip: []const u8 }{
        .{ .id = .prev, .label = "<", .tip = "Prev" },
        .{ .id = .next, .label = ">", .tip = "Next" },
        .{ .id = .zoom_out, .label = "-", .tip = "Zoom out" },
        .{ .id = .zoom_toggle, .label = if (fit_mode) "1:1" else "Fit", .tip = if (fit_mode) "100% zoom" else "Fit window" },
        .{ .id = .zoom_in, .label = "+", .tip = "Zoom in" },
        .{ .id = .rot_left, .label = "L", .tip = "Rotate -90" },
        .{ .id = .rot_right, .label = "R", .tip = "Rotate +90" },
        .{ .id = .backdrop, .label = "Bg", .tip = bg_tip },
        .{ .id = .info, .label = "i", .tip = "Metadata" },
        .{ .id = .strip, .label = "S", .tip = "Strip meta" },
        .{ .id = .fullscreen, .label = "FS", .tip = "Fullscreen" },
    };

    var toolbar_buttons: [toolbar_button_count]ButtonSpec = undefined;
    var bx = btns_start_x;
    for (defs, 0..) |d, idx| {
        toolbar_buttons[idx] = .{
            .id = d.id,
            .rect = .{ .x = bx, .y = btn_y, .w = widths[idx], .h = btn_h },
            .label = d.label,
            .tooltip = d.tip,
        };
        bx += widths[idx] + gap;
    }

    // Metadata inspector drawer & header buttons
    const dw = @min(fw, @min(520.0 * sf, @max(320.0 * sf, fw * 0.65)));
    const dx = fw - dw;
    const dh_hdr = 46.0 * sf;
    const drawer_rect = Rect{ .x = dx, .y = 0, .w = dw, .h = fh };
    const drawer_header_rect = Rect{ .x = dx, .y = 0, .w = dw, .h = dh_hdr };
    const db_h = 28.0 * sf;
    const db_y = (dh_hdr - db_h) * 0.5;
    const close_w = 64.0 * sf;
    const copy_w = 56.0 * sf;
    const d_gap = 6.0 * sf;
    const close_x = dx + dw - 12.0 * sf - close_w;
    const copy_x = close_x - d_gap - copy_w;
    const drawer_buttons = [2]ButtonSpec{
        .{ .id = .drawer_copy, .rect = .{ .x = copy_x, .y = db_y, .w = copy_w, .h = db_h }, .label = "Copy", .tooltip = "Copy report" },
        .{ .id = .drawer_close, .rect = .{ .x = close_x, .y = db_y, .w = close_w, .h = db_h }, .label = "Close", .tooltip = "Close drawer" },
    };

    // Strip confirmation prompt & clickable buttons
    const pw = @min(fw - 32.0 * sf, 480.0 * sf);
    const ph = 116.0 * sf;
    const px = (fw - pw) * 0.5;
    const py = (fh - ph) * 0.5;
    const prompt_rect = Rect{ .x = px, .y = py, .w = pw, .h = ph };
    const p_pad = 16.0 * sf;
    const p_gap = 10.0 * sf;
    const pb_h = 34.0 * sf;
    const pb_y = py + ph - p_pad - pb_h;
    const inner_w = @max(120.0, pw - p_pad * 2.0 - p_gap * 2.0);
    const strip_w = inner_w * 0.28;
    const keep_w = inner_w * 0.44;
    const cancel_w = inner_w * 0.28;
    const prompt_buttons = [3]ButtonSpec{
        .{
            .id = .prompt_strip,
            .rect = .{ .x = px + p_pad, .y = pb_y, .w = strip_w, .h = pb_h },
            .label = "Strip",
            .tooltip = "Confirm strip",
        },
        .{
            .id = .prompt_keep_icc,
            .rect = .{ .x = px + p_pad + strip_w + p_gap, .y = pb_y, .w = keep_w, .h = pb_h },
            .label = if (keep_icc) "Keep ICC: ON" else "Keep ICC: OFF",
            .tooltip = "Toggle keep ICC",
        },
        .{
            .id = .prompt_cancel,
            .rect = .{ .x = px + p_pad + strip_w + p_gap + keep_w + p_gap, .y = pb_y, .w = cancel_w, .h = pb_h },
            .label = "Cancel",
            .tooltip = "Cancel",
        },
    };

    return .{
        .toolbar_rect = toolbar_rect,
        .info_rect = info_rect,
        .toolbar_buttons = toolbar_buttons,
        .drawer_rect = drawer_rect,
        .drawer_header_rect = drawer_header_rect,
        .drawer_buttons = drawer_buttons,
        .prompt_rect = prompt_rect,
        .prompt_buttons = prompt_buttons,
    };
}

pub const OverlayState = struct {
    osd_enabled: bool = true,
    osd_visible: bool = true,
    overlay_mode: OverlayMode = .none,
    fit_mode: bool = true,
    keep_icc: bool = true,
    backdrop: state.BackdropMode = .dark,
    hovered_btn: ?ButtonId = null,
    pressed_btn: ?ButtonId = null,
    toast_text: []const u8 = "",
    filename: []const u8 = "",
    index: usize = 0,
    total: usize = 0,
    width: u32 = 0,
    height: u32 = 0,
    zoom: f32 = 1.0,
    is_preview: bool = false,
    inspector_scroll_px: f32 = 0.0,
    meta: ?*const metadata.MetadataReport = null,
};

pub const GlRenderer = struct {
    allocator: std.mem.Allocator,
    handle: *LumenGl,
    max_tex_size: u32,
    img_w: u32 = 0,
    img_h: u32 = 0,
    exif_orientation: u8 = 1,
    ui_rects: std.ArrayList(UiVertex) = .empty,
    ui_text: std.ArrayList(UiVertex) = .empty,

    pub fn init(allocator: std.mem.Allocator, wl_handle: *anyopaque) !GlRenderer {
        var atlas: [atlas_w * atlas_h]u8 = undefined;
        buildSdfFontAtlas(&atlas);
        const h = lumen_gl_create(wl_handle, &atlas, atlas_w, atlas_h) orelse return error.GlInitFailed;
        return .{
            .allocator = allocator,
            .handle = h,
            .max_tex_size = lumen_gl_max_tex_size(h),
        };
    }

    pub fn deinit(self: *GlRenderer) void {
        self.ui_rects.deinit(self.allocator);
        self.ui_text.deinit(self.allocator);
        lumen_gl_destroy(self.handle);
    }

    pub fn uploadImage(self: *GlRenderer, img: decoder.DecodedImage) !void {
        lumen_gl_clear_tiles(self.handle);
        self.img_w = img.width;
        self.img_h = img.height;
        self.exif_orientation = img.orientation;

        const use_tiling = img.width > self.max_tex_size or img.height > self.max_tex_size;
        const tile_sz: u32 = if (use_tiling) fallback_tile_size else @max(img.width, img.height);
        const rects = try splitTiles(self.allocator, img.width, img.height, tile_sz);
        defer self.allocator.free(rects);

        for (rects) |rect| {
            if (lumen_gl_upload_tile(
                self.handle,
                img.pixels.ptr,
                img.width,
                img.height,
                .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = rect.h },
                if (use_tiling) 1 else 0,
            ) != 0) {
                return error.GlUploadFailed;
            }
        }
    }

    pub fn render(
        self: *GlRenderer,
        win_w: i32,
        win_h: i32,
        scale_factor: f32,
        backdrop: state.BackdropMode,
        zoom: ZoomState,
        user_rot: u2,
        overlay: OverlayState,
    ) void {
        const fw: f32 = @floatFromInt(@max(win_w, 1));
        const fh: f32 = @floatFromInt(@max(win_h, 1));
        const mat = orientationUvMatrix(self.exif_orientation, user_rot);

        self.ui_rects.clearRetainingCapacity();
        self.ui_text.clearRetainingCapacity();
        self.buildOverlayGeometry(fw, fh, scale_factor, overlay);

        lumen_gl_render(
            self.handle,
            win_w,
            win_h,
            scale_factor,
            @intFromEnum(backdrop),
            self.img_w,
            self.img_h,
            @floatCast(zoom.pan_x),
            @floatCast(zoom.pan_y),
            @floatCast(zoom.scale),
            &mat,
            self.ui_rects.items.ptr,
            self.ui_rects.items.len,
            self.ui_text.items.ptr,
            self.ui_text.items.len,
        );
    }

    fn pushRect(self: *GlRenderer, x: f32, y: f32, w: f32, h: f32, col: [4]f32) void {
        const v0 = UiVertex{ .x = x, .y = y, .u = 0, .v = 0, .r = col[0], .g = col[1], .b = col[2], .a = col[3] };
        const v1 = UiVertex{ .x = x + w, .y = y, .u = 0, .v = 0, .r = col[0], .g = col[1], .b = col[2], .a = col[3] };
        const v2 = UiVertex{ .x = x + w, .y = y + h, .u = 0, .v = 0, .r = col[0], .g = col[1], .b = col[2], .a = col[3] };
        const v3 = UiVertex{ .x = x, .y = y + h, .u = 0, .v = 0, .r = col[0], .g = col[1], .b = col[2], .a = col[3] };
        self.ui_rects.appendSlice(self.allocator, &.{ v0, v1, v2, v0, v2, v3 }) catch {};
    }

    fn pushText(self: *GlRenderer, x: f32, y: f32, text: []const u8, px_h: f32, col: [4]f32) void {
        const char_w = px_h * (@as(f32, cell_w) / @as(f32, cell_h)) * 0.72;
        const aw: f32 = @floatFromInt(atlas_w);
        const ah: f32 = @floatFromInt(atlas_h);
        var cx = x;
        for (text) |ch| {
            const code: usize = if (ch >= 32 and ch <= 126) ch - 32 else 0;
            const col_i = code % atlas_cols;
            const row_i = code / atlas_cols;
            const uv_u0 = @as(f32, @floatFromInt(col_i * cell_w)) / aw;
            const uv_v0 = @as(f32, @floatFromInt(row_i * cell_h)) / ah;
            const uv_u1 = @as(f32, @floatFromInt((col_i + 1) * cell_w)) / aw;
            const uv_v1 = @as(f32, @floatFromInt((row_i + 1) * cell_h)) / ah;
            const gw = px_h * (@as(f32, cell_w) / @as(f32, cell_h));
            const a = UiVertex{ .x = cx, .y = y, .u = uv_u0, .v = uv_v0, .r = col[0], .g = col[1], .b = col[2], .a = col[3] };
            const b = UiVertex{ .x = cx + gw, .y = y, .u = uv_u1, .v = uv_v0, .r = col[0], .g = col[1], .b = col[2], .a = col[3] };
            const d = UiVertex{ .x = cx + gw, .y = y + px_h, .u = uv_u1, .v = uv_v1, .r = col[0], .g = col[1], .b = col[2], .a = col[3] };
            const e = UiVertex{ .x = cx, .y = y + px_h, .u = uv_u0, .v = uv_v1, .r = col[0], .g = col[1], .b = col[2], .a = col[3] };
            self.ui_text.appendSlice(self.allocator, &.{ a, b, d, a, d, e }) catch {};
            cx += char_w;
        }
    }

    fn pushRoundedRect(self: *GlRenderer, x: f32, y: f32, w: f32, h: f32, radius_raw: f32, col: [4]f32) void {
        if (w <= 0 or h <= 0) return;
        const r = @min(radius_raw, @min(w, h) * 0.5);
        if (r <= 0.5) {
            self.pushRect(x, y, w, h, col);
            return;
        }
        // Center horizontal band + top/bottom bands
        self.pushRect(x, y + r, w, h - r * 2.0, col);
        self.pushRect(x + r, y, w - r * 2.0, r, col);
        self.pushRect(x + r, y + h - r, w - r * 2.0, r, col);

        // 4 smooth rounded corners (5 segments each)
        const segs: usize = 5;
        const corners = [4]struct { cx: f32, cy: f32, start: f32 }{
            .{ .cx = x + w - r, .cy = y + r, .start = -std.math.pi * 0.5 }, // top-right
            .{ .cx = x + w - r, .cy = y + h - r, .start = 0.0 }, // bottom-right
            .{ .cx = x + r, .cy = y + h - r, .start = std.math.pi * 0.5 }, // bottom-left
            .{ .cx = x + r, .cy = y + r, .start = std.math.pi }, // top-left
        };
        for (corners) |cn| {
            const center = UiVertex{ .x = cn.cx, .y = cn.cy, .u = 0, .v = 0, .r = col[0], .g = col[1], .b = col[2], .a = col[3] };
            var i: usize = 0;
            while (i < segs) : (i += 1) {
                const a0 = cn.start + (std.math.pi * 0.5) * (@as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(segs)));
                const a1 = cn.start + (std.math.pi * 0.5) * (@as(f32, @floatFromInt(i + 1)) / @as(f32, @floatFromInt(segs)));
                const p0 = UiVertex{ .x = cn.cx + @cos(a0) * r, .y = cn.cy + @sin(a0) * r, .u = 0, .v = 0, .r = col[0], .g = col[1], .b = col[2], .a = col[3] };
                const p1 = UiVertex{ .x = cn.cx + @cos(a1) * r, .y = cn.cy + @sin(a1) * r, .u = 0, .v = 0, .r = col[0], .g = col[1], .b = col[2], .a = col[3] };
                self.ui_rects.appendSlice(self.allocator, &.{ center, p0, p1 }) catch {};
            }
        }
    }

    fn textAdvance(px_h: f32) f32 {
        return px_h * (@as(f32, cell_w) / @as(f32, cell_h)) * 0.72;
    }

    fn pushButton(self: *GlRenderer, btn: ButtonSpec, font_px: f32, sf: f32, hovered: bool, pressed: bool, accent: bool) void {
        const bg: [4]f32 = if (pressed)
            (if (accent) .{ 0.85, 0.56, 0.14, 0.96 } else .{ 0.30, 0.38, 0.52, 0.96 })
        else if (hovered)
            (if (accent) .{ 0.96, 0.68, 0.22, 0.95 } else .{ 0.22, 0.26, 0.34, 0.95 })
        else
            (if (accent) .{ 0.72, 0.48, 0.12, 0.88 } else .{ 0.14, 0.16, 0.21, 0.90 });

        const brd: [4]f32 = if (hovered or pressed)
            .{ 0.55, 0.66, 0.86, 0.95 }
        else if (accent)
            .{ 0.98, 0.72, 0.25, 0.90 }
        else
            .{ 0.30, 0.34, 0.43, 0.85 };

        const fg: [4]f32 = if (accent and !pressed)
            .{ 0.06, 0.07, 0.09, 1.0 }
        else
            .{ 0.95, 0.96, 0.98, 1.0 };

        const rad = 6.0 * sf;
        self.pushRoundedRect(btn.rect.x - 1.0, btn.rect.y - 1.0, btn.rect.w + 2.0, btn.rect.h + 2.0, rad + 1.0, brd);
        self.pushRoundedRect(btn.rect.x, btn.rect.y, btn.rect.w, btn.rect.h, rad, bg);

        const lbl_px = @min(font_px * 0.92, btn.rect.h * 0.54);
        const adv = textAdvance(lbl_px);
        const tw = @as(f32, @floatFromInt(btn.label.len)) * adv;
        const tx = btn.rect.x + (btn.rect.w - tw) * 0.5;
        const ty = btn.rect.y + (btn.rect.h - lbl_px) * 0.5;
        self.pushText(tx, ty, btn.label, lbl_px, fg);
    }

    fn buildOverlayGeometry(self: *GlRenderer, fw: f32, fh: f32, sf: f32, ov: OverlayState) void {
        const white = [4]f32{ 0.95, 0.96, 0.98, 1.0 };
        const muted = [4]f32{ 0.68, 0.72, 0.78, 1.0 };
        const warn = [4]f32{ 0.98, 0.72, 0.25, 1.0 };
        const panel_bg = [4]f32{ 0.08, 0.09, 0.11, 0.90 };
        const header_bg = [4]f32{ 0.11, 0.12, 0.16, 0.96 };
        const border = [4]f32{ 0.28, 0.32, 0.40, 0.92 };
        const font_px = 14.0 * sf;
        const line_h = 20.0 * sf;

        const layout = computeUiLayout(fw, fh, sf, ov.fit_mode, ov.keep_icc, ov.backdrop);
        const show_bar = ov.toast_text.len > 0 or (ov.osd_enabled and ov.osd_visible);

        // Floating clickable bottom toolbar
        if (show_bar) {
            const br = layout.toolbar_rect;
            const rad = 10.0 * sf;
            self.pushRoundedRect(br.x - 1.0, br.y - 1.0, br.w + 2.0, br.h + 2.0, rad + 1.0, border);
            self.pushRoundedRect(br.x, br.y, br.w, br.h, rad, panel_bg);

            // Left info readout (filename, index, resolution, zoom — or active toast)
            var buf: [256]u8 = undefined;
            const full_txt = if (ov.toast_text.len > 0)
                ov.toast_text
            else if (ov.total > 0)
                std.fmt.bufPrint(&buf, "{s}  [{d}/{d}]  {d}x{d}  {d:.0}%{s}", .{
                    ov.filename,
                    ov.index + 1,
                    ov.total,
                    ov.width,
                    ov.height,
                    ov.zoom * 100.0,
                    if (ov.is_preview) " (preview)" else "",
                }) catch ""
            else
                "No supported images found";

            const adv = textAdvance(font_px * 0.92);
            const max_chars: usize = @intFromFloat(@max(0.0, layout.info_rect.w / @max(adv, 1.0)));
            const disp_txt = if (full_txt.len > max_chars and max_chars > 3)
                full_txt[0..max_chars]
            else if (max_chars >= full_txt.len)
                full_txt
            else
                "";
            if (disp_txt.len > 0) {
                self.pushText(
                    layout.info_rect.x,
                    br.y + (br.h - font_px * 0.92) * 0.5,
                    disp_txt,
                    font_px * 0.92,
                    if (ov.toast_text.len > 0) warn else white,
                );
            }

            // Right clickable toolbar buttons
            for (layout.toolbar_buttons) |btn| {
                const hovered = ov.hovered_btn == btn.id;
                const pressed = ov.pressed_btn == btn.id;
                const active = (btn.id == .info and ov.overlay_mode == .inspector) or
                    (btn.id == .strip and ov.overlay_mode == .strip_prompt);
                self.pushButton(btn, font_px, sf, hovered, pressed, active);
            }

            // Tooltip pill above hovered toolbar button
            if (ov.hovered_btn) |hid| {
                for (layout.toolbar_buttons) |btn| {
                    if (btn.id == hid and btn.tooltip.len > 0) {
                        const t_px = 12.0 * sf;
                        const t_adv = textAdvance(t_px);
                        const tw = @as(f32, @floatFromInt(btn.tooltip.len)) * t_adv + 18.0 * sf;
                        const th = 24.0 * sf;
                        var tx = btn.rect.x + (btn.rect.w - tw) * 0.5;
                        tx = std.math.clamp(tx, 6.0 * sf, @max(6.0 * sf, fw - tw - 6.0 * sf));
                        const ty = br.y - th - 8.0 * sf;
                        self.pushRoundedRect(tx - 1.0, ty - 1.0, tw + 2.0, th + 2.0, 6.0 * sf, border);
                        self.pushRoundedRect(tx, ty, tw, th, 5.0 * sf, header_bg);
                        self.pushText(tx + 9.0 * sf, ty + (th - t_px) * 0.5, btn.tooltip, t_px, white);
                        break;
                    }
                }
            }
        }

        if (ov.overlay_mode == .summary) {
            const cw = @min(460.0 * sf, fw - 32.0 * sf);
            const ch = 178.0 * sf;
            const x = 16.0 * sf;
            const y = 16.0 * sf;
            self.pushRoundedRect(x - 1, y - 1, cw + 2, ch + 2, 10.0 * sf, border);
            self.pushRoundedRect(x, y, cw, ch, 9.0 * sf, panel_bg);

            var cy = y + 14.0 * sf;
            var lb: [128]u8 = undefined;
            self.pushText(x + 14.0 * sf, cy, std.fmt.bufPrint(&lb, "{s}  ({d}/{d})", .{ ov.filename, if (ov.total > 0) ov.index + 1 else 0, ov.total }) catch "", font_px, white);
            cy += line_h;
            if (ov.meta) |m| {
                self.pushText(x + 14.0 * sf, cy, std.fmt.bufPrint(&lb, "{s}  {d}x{d} ({d:.2} MP)  {d} B  {d:.0}%", .{ m.format.name(), m.width, m.height, m.megapixels(), m.file_size, ov.zoom * 100.0 }) catch "", font_px, muted);
                cy += line_h;
                if (!m.make.isEmpty() or !m.model.isEmpty()) {
                    self.pushText(x + 14.0 * sf, cy, std.fmt.bufPrint(&lb, "{s} {s}", .{ m.make.slice(), m.model.slice() }) catch "", font_px, muted);
                    cy += line_h;
                }
                if (m.has_exposure_time or m.has_fnumber or m.has_iso) {
                    var eb: [48]u8 = undefined;
                    const es = if (m.has_exposure_time) metadata.formatExposureTime(&eb, m.exposure_time_num, m.exposure_time_den) else "-";
                    self.pushText(x + 14.0 * sf, cy, std.fmt.bufPrint(&lb, "{s}  f/{d:.1}  ISO {d}", .{ es, m.fnumber, m.iso }) catch "", font_px, muted);
                    cy += line_h;
                }
                self.pushText(x + 14.0 * sf, cy, std.fmt.bufPrint(&lb, "Metadata: {d} bytes", .{m.metadata_bytes_total}) catch "", font_px, white);
                cy += line_h;
                self.pushText(x + 14.0 * sf, cy, if (m.has_gps) "GPS: PRESENT (privacy-sensitive)" else "GPS: none", font_px, if (m.has_gps) warn else muted);
                cy += line_h;
                self.pushText(x + 14.0 * sf, cy, "Shift+I: details   Shift+S: strip   y: copy path", font_px * 0.85, muted);
            }
        }

        if (ov.overlay_mode == .inspector) {
            const dr = layout.drawer_rect;
            const hr = layout.drawer_header_rect;
            self.pushRect(dr.x - 1, 0, dr.w + 1, dr.h, border);
            self.pushRect(dr.x, 0, dr.w, dr.h, panel_bg);

            // Sticky header with Copy and Close buttons
            self.pushRect(hr.x, hr.y, hr.w, hr.h, header_bg);
            self.pushRect(hr.x, hr.y + hr.h - 1.0, hr.w, 1.0, border);
            self.pushText(hr.x + 16.0 * sf, (hr.h - font_px) * 0.5, "METADATA INSPECTOR", font_px, white);
            for (layout.drawer_buttons) |btn| {
                self.pushButton(btn, font_px, sf, ov.hovered_btn == btn.id, ov.pressed_btn == btn.id, false);
            }

            var cy = hr.h + 12.0 * sf - ov.inspector_scroll_px;
            const clip_top = hr.h + 4.0 * sf;
            if (ov.meta) |m| {
                var lb: [160]u8 = undefined;
                self.pushSectionLineClip(dr.x + 16.0 * sf, &cy, line_h, clip_top, fh, font_px, "[File & Image]", white);
                self.pushSectionLineClip(dr.x + 16.0 * sf, &cy, line_h, clip_top, fh, font_px, std.fmt.bufPrint(&lb, "File: {s}", .{m.filename.slice()}) catch "", muted);
                self.pushSectionLineClip(dr.x + 16.0 * sf, &cy, line_h, clip_top, fh, font_px, std.fmt.bufPrint(&lb, "Format: {s} ({s})", .{ m.format.name(), m.format.mimeType() }) catch "", muted);
                self.pushSectionLineClip(dr.x + 16.0 * sf, &cy, line_h, clip_top, fh, font_px, std.fmt.bufPrint(&lb, "Size: {d} bytes", .{m.file_size}) catch "", muted);
                self.pushSectionLineClip(dr.x + 16.0 * sf, &cy, line_h, clip_top, fh, font_px, std.fmt.bufPrint(&lb, "Dims: {d}x{d} ({d:.2} MP)", .{ m.width, m.height, m.megapixels() }) catch "", muted);
                self.pushSectionLineClip(dr.x + 16.0 * sf, &cy, line_h, clip_top, fh, font_px, std.fmt.bufPrint(&lb, "Depth/Ch/Alpha: {d}-bit / {d}ch / {s}", .{ m.bit_depth, m.channels, if (m.has_alpha) "yes" else "no" }) catch "", muted);
                self.pushSectionLineClip(dr.x + 16.0 * sf, &cy, line_h, clip_top, fh, font_px, std.fmt.bufPrint(&lb, "Meta Total: {d} bytes", .{m.metadata_bytes_total}) catch "", muted);

                cy += line_h * 0.4;
                self.pushSectionLineClip(dr.x + 16.0 * sf, &cy, line_h, clip_top, fh, font_px, "[Camera & Exposure]", white);
                if (!m.make.isEmpty()) self.pushSectionLineClip(dr.x + 16.0 * sf, &cy, line_h, clip_top, fh, font_px, std.fmt.bufPrint(&lb, "Make: {s}", .{m.make.slice()}) catch "", muted);
                if (!m.model.isEmpty()) self.pushSectionLineClip(dr.x + 16.0 * sf, &cy, line_h, clip_top, fh, font_px, std.fmt.bufPrint(&lb, "Model: {s}", .{m.model.slice()}) catch "", muted);
                if (!m.lens_model.isEmpty()) self.pushSectionLineClip(dr.x + 16.0 * sf, &cy, line_h, clip_top, fh, font_px, std.fmt.bufPrint(&lb, "Lens: {s}", .{m.lens_model.slice()}) catch "", muted);
                self.pushSectionLineClip(dr.x + 16.0 * sf, &cy, line_h, clip_top, fh, font_px, std.fmt.bufPrint(&lb, "Orientation: {d} ({s})", .{ m.orientation, metadata.orientationLabel(m.orientation) }) catch "", muted);
                if (!m.date_time_original.isEmpty()) self.pushSectionLineClip(dr.x + 16.0 * sf, &cy, line_h, clip_top, fh, font_px, std.fmt.bufPrint(&lb, "Date: {s}", .{m.date_time_original.slice()}) catch "", muted);
                if (m.has_exposure_time) {
                    var eb: [48]u8 = undefined;
                    self.pushSectionLineClip(dr.x + 16.0 * sf, &cy, line_h, clip_top, fh, font_px, std.fmt.bufPrint(&lb, "Shutter: {s}", .{metadata.formatExposureTime(&eb, m.exposure_time_num, m.exposure_time_den)}) catch "", muted);
                }
                if (m.has_fnumber) self.pushSectionLineClip(dr.x + 16.0 * sf, &cy, line_h, clip_top, fh, font_px, std.fmt.bufPrint(&lb, "Aperture: f/{d:.1}", .{m.fnumber}) catch "", muted);
                if (m.has_iso) self.pushSectionLineClip(dr.x + 16.0 * sf, &cy, line_h, clip_top, fh, font_px, std.fmt.bufPrint(&lb, "ISO: {d}", .{m.iso}) catch "", muted);
                if (m.has_focal_length) self.pushSectionLineClip(dr.x + 16.0 * sf, &cy, line_h, clip_top, fh, font_px, std.fmt.bufPrint(&lb, "Focal: {d:.1} mm", .{m.focal_length}) catch "", muted);

                cy += line_h * 0.4;
                self.pushSectionLineClip(dr.x + 16.0 * sf, &cy, line_h, clip_top, fh, font_px, "[GPS]", if (m.has_gps) warn else white);
                if (m.has_gps) {
                    self.pushSectionLineClip(dr.x + 16.0 * sf, &cy, line_h, clip_top, fh, font_px, "Status: PRESENT (privacy-sensitive)", warn);
                    if (m.has_gps_lat) self.pushSectionLineClip(dr.x + 16.0 * sf, &cy, line_h, clip_top, fh, font_px, std.fmt.bufPrint(&lb, "Lat: {d:.6}", .{m.gps_lat}) catch "", muted);
                    if (m.has_gps_lon) self.pushSectionLineClip(dr.x + 16.0 * sf, &cy, line_h, clip_top, fh, font_px, std.fmt.bufPrint(&lb, "Lon: {d:.6}", .{m.gps_lon}) catch "", muted);
                    if (m.has_gps_alt) self.pushSectionLineClip(dr.x + 16.0 * sf, &cy, line_h, clip_top, fh, font_px, std.fmt.bufPrint(&lb, "Alt: {d:.1} m", .{m.gps_alt_m}) catch "", muted);
                } else {
                    self.pushSectionLineClip(dr.x + 16.0 * sf, &cy, line_h, clip_top, fh, font_px, "Status: none", muted);
                }

                cy += line_h * 0.4;
                self.pushSectionLineClip(dr.x + 16.0 * sf, &cy, line_h, clip_top, fh, font_px, "[Extra Blocks]", white);
                self.pushSectionLineClip(dr.x + 16.0 * sf, &cy, line_h, clip_top, fh, font_px, std.fmt.bufPrint(&lb, "EXIF:{d}B  XMP:{d}B  IPTC:{d}B  ICC:{d}B", .{ m.exif_bytes, m.xmp_bytes, m.iptc_bytes, m.icc_bytes }) catch "", muted);
                self.pushSectionLineClip(dr.x + 16.0 * sf, &cy, line_h, clip_top, fh, font_px, std.fmt.bufPrint(&lb, "Text:{d}B  COM:{d}B", .{ m.text_bytes, m.com_bytes }) catch "", muted);
                for (m.raw_tags[0..m.raw_tag_count]) |*rt| {
                    self.pushSectionLineClip(dr.x + 16.0 * sf, &cy, line_h, clip_top, fh, font_px, std.fmt.bufPrint(&lb, "0x{X:0>4} ({s}): {s}", .{ rt.tag_id, @tagName(rt.ifd), rt.preview.slice() }) catch "", muted);
                }
            }
        }

        if (ov.overlay_mode == .strip_prompt) {
            const pr = layout.prompt_rect;
            var pb: [256]u8 = undefined;
            const msg = std.fmt.bufPrint(&pb, "Strip metadata from {s}?", .{ov.filename}) catch "Strip metadata?";
            self.pushRoundedRect(pr.x - 2, pr.y - 2, pr.w + 4, pr.h + 4, 12.0 * sf, warn);
            self.pushRoundedRect(pr.x, pr.y, pr.w, pr.h, 10.0 * sf, panel_bg);
            self.pushText(pr.x + 18.0 * sf, pr.y + 18.0 * sf, msg, font_px, white);
            self.pushText(pr.x + 18.0 * sf, pr.y + 40.0 * sf, "Lossless container strip (atomic rename)", font_px * 0.82, muted);
            for (layout.prompt_buttons) |btn| {
                const hovered = ov.hovered_btn == btn.id;
                const pressed = ov.pressed_btn == btn.id;
                self.pushButton(btn, font_px, sf, hovered, pressed, btn.id == .prompt_strip);
            }
        }
    }

    fn pushSectionLineClip(self: *GlRenderer, x: f32, cy: *f32, line_h: f32, clip_top: f32, fh: f32, font_px: f32, text: []const u8, col: [4]f32) void {
        if (cy.* >= clip_top and cy.* + line_h <= fh) {
            self.pushText(x, cy.*, text, font_px, col);
        }
        cy.* += line_h;
    }
};
