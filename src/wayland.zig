const std = @import("std");

const LumenWl = opaque {};

const WlCallbacks = extern struct {
    ctx: ?*anyopaque,
    on_resize: ?*const fn (?*anyopaque, i32, i32) callconv(.c) void,
    on_close: ?*const fn (?*anyopaque) callconv(.c) void,
    on_key: ?*const fn (?*anyopaque, u32, c_int, c_int, c_int) callconv(.c) void,
    on_scroll: ?*const fn (?*anyopaque, f32, f32, f32) callconv(.c) void,
    on_drag_pan: ?*const fn (?*anyopaque, f32, f32) callconv(.c) void,
    on_pinch_zoom: ?*const fn (?*anyopaque, f32, f32, f32) callconv(.c) void,
    on_pointer_pos: ?*const fn (?*anyopaque, f32, f32) callconv(.c) void,
    on_pointer_button: ?*const fn (?*anyopaque, u32, c_int, f32, f32) callconv(.c) void,
    on_repeat_info: ?*const fn (?*anyopaque, i32, i32) callconv(.c) void,
};

extern fn lumen_wl_create(width: u32, height: u32, title: [*:0]const u8, cbs: WlCallbacks) ?*LumenWl;
extern fn lumen_wl_destroy(wl: *LumenWl) void;
extern fn lumen_wl_fd(wl: *LumenWl) std.posix.fd_t;
extern fn lumen_wl_buffer_width(wl: *LumenWl) i32;
extern fn lumen_wl_buffer_height(wl: *LumenWl) i32;
extern fn lumen_wl_width(wl: *LumenWl) i32;
extern fn lumen_wl_height(wl: *LumenWl) i32;
extern fn lumen_wl_scale(wl: *LumenWl) f32;
extern fn lumen_wl_sync_egl_size(wl: *LumenWl) void;
extern fn lumen_wl_set_title(wl: *LumenWl, title: [*:0]const u8) void;
extern fn lumen_wl_toggle_fullscreen(wl: *LumenWl) void;
extern fn lumen_wl_copy_clipboard(wl: *LumenWl, data: [*]const u8, len: usize) void;
extern fn lumen_wl_flush(wl: *LumenWl) void;
extern fn lumen_wl_dispatch(wl: *LumenWl, has_input: c_int) c_int;

pub const Event = union(enum) {
    resize: struct { width: i32, height: i32 },
    close,
    key: struct { keysym: u32, mods_shift: bool },
    scroll: struct { dy: f32, cursor_x: f32, cursor_y: f32 },
    drag_pan: struct { dx: f32, dy: f32 },
    pinch_zoom: struct { scale_delta: f32, cursor_x: f32, cursor_y: f32 },
    pointer_move: struct { cursor_x: f32, cursor_y: f32 },
    pointer_button: struct { button: u32, pressed: bool, cursor_x: f32, cursor_y: f32 },
};

pub const WaylandClient = struct {
    allocator: std.mem.Allocator,
    handle: *LumenWl,

    width: i32 = 1280,
    height: i32 = 800,
    scale_factor: f32 = 1.0,
    cursor_x: f32 = 640.0,
    cursor_y: f32 = 400.0,

    repeat_rate_hz: i32 = 25,
    repeat_delay_ms: i32 = 400,
    repeat_keysym: ?u32 = null,
    repeat_shift: bool = false,
    repeat_next_ms: i64 = 0,

    events: std.ArrayList(Event) = .empty,

    pub fn init(allocator: std.mem.Allocator, width: u32, height: u32, title: [:0]const u8) !*WaylandClient {
        const self = try allocator.create(WaylandClient);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .handle = undefined,
        };
        const cbs = WlCallbacks{
            .ctx = self,
            .on_resize = cbResize,
            .on_close = cbClose,
            .on_key = cbKey,
            .on_scroll = cbScroll,
            .on_drag_pan = cbDragPan,
            .on_pinch_zoom = cbPinchZoom,
            .on_pointer_pos = cbPointerPos,
            .on_pointer_button = cbPointerButton,
            .on_repeat_info = cbRepeatInfo,
        };
        self.handle = lumen_wl_create(width, height, title.ptr, cbs) orelse return error.WaylandInitFailed;
        self.width = lumen_wl_width(self.handle);
        self.height = lumen_wl_height(self.handle);
        self.scale_factor = lumen_wl_scale(self.handle);
        return self;
    }

    pub fn deinit(self: *WaylandClient) void {
        self.events.deinit(self.allocator);
        lumen_wl_destroy(self.handle);
        self.allocator.destroy(self);
    }

    pub fn rawHandle(self: *WaylandClient) *anyopaque {
        return @ptrCast(self.handle);
    }

    pub fn fd(self: *WaylandClient) std.posix.fd_t {
        return lumen_wl_fd(self.handle);
    }

    pub fn bufferWidth(self: *WaylandClient) i32 {
        return lumen_wl_buffer_width(self.handle);
    }

    pub fn bufferHeight(self: *WaylandClient) i32 {
        return lumen_wl_buffer_height(self.handle);
    }

    pub fn syncEglSize(self: *WaylandClient) void {
        lumen_wl_sync_egl_size(self.handle);
        self.width = lumen_wl_width(self.handle);
        self.height = lumen_wl_height(self.handle);
        self.scale_factor = lumen_wl_scale(self.handle);
    }

    pub fn setTitle(self: *WaylandClient, title: [:0]const u8) void {
        lumen_wl_set_title(self.handle, title.ptr);
    }

    pub fn toggleFullscreen(self: *WaylandClient) void {
        lumen_wl_toggle_fullscreen(self.handle);
    }

    pub fn copyClipboard(self: *WaylandClient, text: []const u8) void {
        lumen_wl_copy_clipboard(self.handle, text.ptr, text.len);
    }

    pub fn flush(self: *WaylandClient) void {
        lumen_wl_flush(self.handle);
    }

    pub fn dispatch(self: *WaylandClient, has_input: bool) !void {
        if (lumen_wl_dispatch(self.handle, if (has_input) 1 else 0) < 0) return error.WaylandDispatchFailed;
    }

    pub fn pumpKeyRepeat(self: *WaylandClient, now_ms: i64) void {
        if (self.repeat_rate_hz <= 0) return;
        if (self.repeat_keysym) |sym| {
            if (now_ms >= self.repeat_next_ms) {
                self.events.append(self.allocator, .{ .key = .{ .keysym = sym, .mods_shift = self.repeat_shift } }) catch {};
                const interval_ms: i64 = @max(1, @divTrunc(1000, self.repeat_rate_hz));
                self.repeat_next_ms = now_ms + interval_ms;
            }
        }
    }

    pub fn nextRepeatTimeoutMs(self: *WaylandClient, now_ms: i64) ?i32 {
        if (self.repeat_keysym == null or self.repeat_rate_hz <= 0) return null;
        const diff = self.repeat_next_ms - now_ms;
        return @intCast(@max(@as(i64, 1), @min(diff, 1000)));
    }
};

fn nowMsMonotonic() i64 {
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
}

fn cbResize(ctx: ?*anyopaque, w: i32, h: i32) callconv(.c) void {
    const self: *WaylandClient = @ptrCast(@alignCast(ctx.?));
    self.width = w;
    self.height = h;
    self.events.append(self.allocator, .{ .resize = .{ .width = w, .height = h } }) catch {};
}

fn cbClose(ctx: ?*anyopaque) callconv(.c) void {
    const self: *WaylandClient = @ptrCast(@alignCast(ctx.?));
    self.events.append(self.allocator, .close) catch {};
}

fn cbKey(ctx: ?*anyopaque, sym: u32, shift: c_int, pressed: c_int, repeats: c_int) callconv(.c) void {
    const self: *WaylandClient = @ptrCast(@alignCast(ctx.?));
    if (sym == 0) {
        self.repeat_keysym = null;
        return;
    }
    if (pressed != 0) {
        self.events.append(self.allocator, .{ .key = .{ .keysym = sym, .mods_shift = shift != 0 } }) catch {};
        if (repeats != 0) {
            self.repeat_keysym = sym;
            self.repeat_shift = shift != 0;
            self.repeat_next_ms = nowMsMonotonic() + self.repeat_delay_ms;
        }
    } else if (self.repeat_keysym == sym) {
        self.repeat_keysym = null;
    }
}

fn cbScroll(ctx: ?*anyopaque, dy: f32, cx: f32, cy: f32) callconv(.c) void {
    const self: *WaylandClient = @ptrCast(@alignCast(ctx.?));
    self.events.append(self.allocator, .{ .scroll = .{ .dy = dy, .cursor_x = cx, .cursor_y = cy } }) catch {};
}

fn cbDragPan(ctx: ?*anyopaque, dx: f32, dy: f32) callconv(.c) void {
    const self: *WaylandClient = @ptrCast(@alignCast(ctx.?));
    self.events.append(self.allocator, .{ .drag_pan = .{ .dx = dx, .dy = dy } }) catch {};
}

fn cbPinchZoom(ctx: ?*anyopaque, sd: f32, cx: f32, cy: f32) callconv(.c) void {
    const self: *WaylandClient = @ptrCast(@alignCast(ctx.?));
    self.events.append(self.allocator, .{ .pinch_zoom = .{ .scale_delta = sd, .cursor_x = cx, .cursor_y = cy } }) catch {};
}

fn cbPointerPos(ctx: ?*anyopaque, cx: f32, cy: f32) callconv(.c) void {
    const self: *WaylandClient = @ptrCast(@alignCast(ctx.?));
    self.cursor_x = cx;
    self.cursor_y = cy;
    self.events.append(self.allocator, .{ .pointer_move = .{ .cursor_x = cx, .cursor_y = cy } }) catch {};
}

fn cbPointerButton(ctx: ?*anyopaque, button: u32, pressed: c_int, cx: f32, cy: f32) callconv(.c) void {
    const self: *WaylandClient = @ptrCast(@alignCast(ctx.?));
    self.events.append(self.allocator, .{ .pointer_button = .{
        .button = button,
        .pressed = pressed != 0,
        .cursor_x = cx,
        .cursor_y = cy,
    } }) catch {};
}

fn cbRepeatInfo(ctx: ?*anyopaque, rate: i32, delay: i32) callconv(.c) void {
    const self: *WaylandClient = @ptrCast(@alignCast(ctx.?));
    self.repeat_rate_hz = rate;
    self.repeat_delay_ms = delay;
}
