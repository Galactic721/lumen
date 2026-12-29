const std = @import("std");
const build_options = @import("build_options");
const state = @import("state.zig");
const metadata = @import("metadata.zig");
const metadata_strip = @import("metadata_strip.zig");
const decoder = @import("decoder.zig");
const dir_scan = @import("dir_scan.zig");
const cache_mod = @import("cache.zig");
const gl = @import("gl_renderer.zig");
const wayland = @import("wayland.zig");

const CliMode = enum {
    view,
    metadata,
    strip,
    benchmark,
    version,
    help,
};

const CliConfig = struct {
    mode: CliMode = .view,
    path: ?[]const u8 = null,
    sort_override: ?state.SortMode = null,
    backdrop_override: ?state.BackdropMode = null,
    keep_icc: bool = true,
    keep_orientation: bool = false,
    output_path: ?[]const u8 = null,
    bench_iterations: u32 = 10,
};

const keysym = struct {
    const Escape = 0xff1b;
    const Return = 0xff0d;
    const BackSpace = 0xff08;
    const Home = 0xff50;
    const Left = 0xff51;
    const Right = 0xff53;
    const End = 0xff57;
    const Page_Up = 0xff55;
    const Page_Down = 0xff56;
    const F11 = 0xffc8;
    const space = 0x0020;
    const @"0" = 0x0030;
    const @"1" = 0x0031;
    const b = 0x0062;
    const c = 0x0063;
    const f = 0x0066;
    const i = 0x0069;
    const I = 0x0049;
    const j = 0x006a;
    const k = 0x006b;
    const K = 0x004b;
    const o = 0x006f;
    const q = 0x0071;
    const r = 0x0072;
    const R = 0x0052;
    const S = 0x0053;
    const y = 0x0079;
};

fn nowMs() i64 {
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
}

fn nowNs() i128 {
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i128, ts.sec) * 1_000_000_000 + @as(i128, ts.nsec);
}

fn parseArgs(args: []const [:0]const u8) !CliConfig {
    var cfg: CliConfig = .{};
    var idx: usize = 1;
    while (idx < args.len) : (idx += 1) {
        const a: []const u8 = args[idx];
        if (std.mem.eql(u8, a, "--version") or std.mem.eql(u8, a, "-v")) {
            cfg.mode = .version;
            return cfg;
        } else if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            cfg.mode = .help;
            return cfg;
        } else if (std.mem.eql(u8, a, "--metadata")) {
            cfg.mode = .metadata;
        } else if (std.mem.eql(u8, a, "--strip-metadata")) {
            cfg.mode = .strip;
        } else if (std.mem.eql(u8, a, "--keep-icc")) {
            cfg.keep_icc = true;
        } else if (std.mem.eql(u8, a, "--no-keep-icc")) {
            cfg.keep_icc = false;
        } else if (std.mem.eql(u8, a, "--keep-orientation")) {
            cfg.keep_orientation = true;
        } else if (std.mem.eql(u8, a, "--output") or std.mem.eql(u8, a, "-o")) {
            idx += 1;
            if (idx >= args.len) return error.MissingOutputPath;
            cfg.output_path = args[idx];
        } else if (std.mem.eql(u8, a, "--sort")) {
            idx += 1;
            if (idx >= args.len) return error.MissingSortValue;
            cfg.sort_override = state.SortMode.parse(args[idx]) orelse return error.InvalidSortMode;
        } else if (std.mem.eql(u8, a, "--backdrop")) {
            idx += 1;
            if (idx >= args.len) return error.MissingBackdropValue;
            const bv: []const u8 = args[idx];
            if (std.mem.eql(u8, bv, "dark")) {
                cfg.backdrop_override = .dark;
            } else if (std.mem.eql(u8, bv, "light")) {
                cfg.backdrop_override = .light;
            } else if (std.mem.eql(u8, bv, "checker")) {
                cfg.backdrop_override = .checker;
            } else {
                return error.InvalidBackdropMode;
            }
        } else if (std.mem.eql(u8, a, "--benchmark")) {
            cfg.mode = .benchmark;
            if (idx + 1 >= args.len) return error.MissingBenchmarkPath;
            idx += 1;
            cfg.path = args[idx];
            if (idx + 1 < args.len) {
                cfg.bench_iterations = std.fmt.parseInt(u32, args[idx + 1], 10) catch 10;
                if (cfg.bench_iterations == 0) cfg.bench_iterations = 1;
                idx += 1;
            }
        } else if (a.len > 0 and a[0] == '-') {
            return error.UnknownFlag;
        } else {
            cfg.path = a;
        }
    }
    return cfg;
}

fn printHelp(w: *std.Io.Writer) !void {
    try w.writeAll(
        \\lumen - Ultra-fast native Wayland + OpenGL ES 3.0 image viewer
        \\
        \\Usage:
        \\  lumen [options] <path>
        \\  lumen --metadata <path>
        \\  lumen --strip-metadata [--keep-icc | --no-keep-icc] [--keep-orientation] [--output <out>] <path>
        \\  lumen --benchmark <path> <iterations>
        \\
        \\Options:
        \\  --sort name|mtime|size         Sort order for sibling discovery
        \\  --backdrop dark|light|checker  Initial backdrop mode
        \\  --metadata                     Print detailed metadata sections and exit 0
        \\  --strip-metadata               Losslessly strip container metadata and exit 0
        \\  --keep-icc                     Preserve ICC color profile when stripping (default)
        \\  --no-keep-icc                  Also remove ICC color profile when stripping
        \\  --keep-orientation             Preserve only EXIF orientation (tag 0x0112) in JPEG
        \\  --output <path>                Write stripped output to path instead of atomic overwrite
        \\  --benchmark <path> <iters>     Print median/p95 probe & decode times in ms and exit 0
        \\  --version                      Print version and exit 0
        \\  --help                         Show this help and exit 0
        \\
    );
}

fn runMetadataCli(allocator: std.mem.Allocator, io: std.Io, path: []const u8, w: *std.Io.Writer) !void {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_only });
    defer file.close(io);
    const st = try file.stat(io);
    const read_len: usize = @intCast(@min(st.size, 16 * 1024 * 1024));
    const buf = try allocator.alloc(u8, read_len);
    defer allocator.free(buf);
    const got = try file.readPositionalAll(io, buf, 0);

    var report: metadata.MetadataReport = .{};
    metadata.parseInto(&report, buf[0..got], .{ .path = path, .file_size = st.size });
    try metadata.formatReport(&report, w);
}

fn runStripCli(allocator: std.mem.Allocator, io: std.Io, cfg: CliConfig, w: *std.Io.Writer) !void {
    const path = cfg.path orelse return error.MissingInputPath;
    const summary = try metadata_strip.stripFile(allocator, io, path, cfg.output_path, .{
        .keep_icc = cfg.keep_icc,
        .keep_orientation = cfg.keep_orientation,
    });
    try w.print("bytes_before={d} bytes_after={d} removed_blocks={d} removed_bytes={d}\n", .{
        summary.bytes_before,
        summary.bytes_after,
        summary.removed_blocks,
        summary.removed_bytes,
    });
}

fn percentileMs(samples: []f64, pct: f64) f64 {
    if (samples.len == 0) return 0.0;
    std.mem.sort(f64, samples, {}, std.sort.asc(f64));
    const rank = pct * @as(f64, @floatFromInt(samples.len - 1));
    const idx: usize = @intFromFloat(@round(rank));
    return samples[@min(idx, samples.len - 1)];
}

fn runBenchmarkCli(allocator: std.mem.Allocator, io: std.Io, path: []const u8, iterations: u32, w: *std.Io.Writer) !void {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_only });
    defer file.close(io);
    const st = try file.stat(io);
    const data = try allocator.alloc(u8, @intCast(st.size));
    defer allocator.free(data);
    const got = try file.readPositionalAll(io, data, 0);
    const slice = data[0..got];
    const hdr_slice = slice[0..@min(slice.len, 65536)];

    const probe_ms = try allocator.alloc(f64, iterations);
    defer allocator.free(probe_ms);
    const decode_ms = try allocator.alloc(f64, iterations);
    defer allocator.free(decode_ms);

    var dims_w: u32 = 0;
    var dims_h: u32 = 0;
    var fmt: metadata.ImageFormat = .unknown;

    var i: u32 = 0;
    while (i < iterations) : (i += 1) {
        const t0 = nowNs();
        const hdr = try decoder.probeHeader(hdr_slice);
        const t1 = nowNs();
        probe_ms[i] = @as(f64, @floatFromInt(t1 - t0)) / 1_000_000.0;
        dims_w = hdr.width;
        dims_h = hdr.height;
        fmt = hdr.format;

        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const t2 = nowNs();
        _ = try decoder.decodeRgba(arena.allocator(), slice, .{ .num = 1, .den = 1 }, false);
        const t3 = nowNs();
        decode_ms[i] = @as(f64, @floatFromInt(t3 - t2)) / 1_000_000.0;
    }

    try w.print(
        "format={s} dims={d}x{d} bytes={d} iterations={d}\n" ++
            "header_probe_ms: median={d:.3} p95={d:.3}\n" ++
            "full_decode_ms:  median={d:.3} p95={d:.3}\n",
        .{
            fmt.name(),
            dims_w,
            dims_h,
            st.size,
            iterations,
            percentileMs(probe_ms, 0.50),
            percentileMs(probe_ms, 0.95),
            percentileMs(decode_ms, 0.50),
            percentileMs(decode_ms, 0.95),
        },
    );
}

const StripTaskCtx = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    cache: *cache_mod.RingCache,
    dir_index: usize,
    path: []u8,
    options: metadata_strip.StripOptions,
};

fn stripWorkerThread(ctx: *StripTaskCtx) void {
    defer {
        ctx.allocator.free(ctx.path);
        ctx.allocator.destroy(ctx);
    }
    var buf: [160]u8 = undefined;
    if (metadata_strip.stripFile(ctx.allocator, ctx.io, ctx.path, null, ctx.options)) |summary| {
        const msg = std.fmt.bufPrint(&buf, "Stripped {d} blocks ({d} bytes saved)", .{
            summary.removed_blocks,
            summary.removed_bytes,
        }) catch "Metadata stripped";
        ctx.cache.setStripToast(ctx.dir_index, msg);
    } else |err| {
        const msg = std.fmt.bufPrint(&buf, "Strip failed: {s}", .{@errorName(err)}) catch "Strip failed";
        ctx.cache.setStripToast(ctx.dir_index, msg);
    }
}

fn scheduleWindow(
    cache: *cache_mod.RingCache,
    list: *const dir_scan.DirList,
    idx: usize,
    win_w: u32,
    win_h: u32,
) void {
    const n = list.len();
    if (n == 0) return;
    const gen = cache.bumpGeneration(idx);

    const cur = list.items.items[idx];
    cache.enqueue(.{
        .generation = gen,
        .dir_index = idx,
        .path = cur.path,
        .kind = .decode_preview,
        .target_w = win_w,
        .target_h = win_h,
        .is_current = true,
    }) catch {};
    cache.enqueue(.{
        .generation = gen,
        .dir_index = idx,
        .path = cur.path,
        .kind = .decode_full,
        .target_w = win_w,
        .target_h = win_h,
        .is_current = true,
    }) catch {};

    // Prefetch prev, next, next+1
    if (n > 1) {
        const next_idx = (idx + 1) % n;
        cache.enqueue(.{
            .generation = gen,
            .dir_index = next_idx,
            .path = list.items.items[next_idx].path,
            .kind = .decode_full,
            .target_w = win_w,
            .target_h = win_h,
        }) catch {};
    }
    if (n > 2) {
        const prev_idx = (idx + n - 1) % n;
        cache.enqueue(.{
            .generation = gen,
            .dir_index = prev_idx,
            .path = list.items.items[prev_idx].path,
            .kind = .decode_full,
            .target_w = win_w,
            .target_h = win_h,
        }) catch {};
        const next2_idx = (idx + 2) % n;
        if (next2_idx != prev_idx) {
            cache.enqueue(.{
                .generation = gen,
                .dir_index = next2_idx,
                .path = list.items.items[next2_idx].path,
                .kind = .decode_full,
                .target_w = win_w,
                .target_h = win_h,
            }) catch {};
        }
    }
}

fn readInitialMetadata(io: std.Io, path: []const u8, out: *metadata.MetadataReport) void {
    const file = std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_only }) catch {
        out.* = .{};
        return;
    };
    defer file.close(io);
    const st = file.stat(io) catch {
        out.* = .{};
        return;
    };
    var hdr: [65536]u8 = undefined;
    const n = file.readPositionalAll(io, &hdr, 0) catch 0;
    metadata.parseInto(out, hdr[0..n], .{ .path = path, .file_size = st.size });
}

fn pathExistsDir(io: std.Io, p: []const u8) bool {
    const st = std.Io.Dir.cwd().statFile(io, p, .{}) catch return false;
    return st.kind == .directory;
}

fn parseUserDirsPictures(allocator: std.mem.Allocator, io: std.Io, env_map: *std.process.Environ.Map) ?[]u8 {
    const home = env_map.get("HOME") orelse "";
    const cfg_dir = if (env_map.get("XDG_CONFIG_HOME")) |xc|
        (if (xc.len > 0) allocator.dupe(u8, xc) catch return null else if (home.len > 0) std.fs.path.join(allocator, &.{ home, ".config" }) catch return null else return null)
    else if (home.len > 0)
        std.fs.path.join(allocator, &.{ home, ".config" }) catch return null
    else
        return null;
    defer allocator.free(cfg_dir);

    const user_dirs_path = std.fs.path.join(allocator, &.{ cfg_dir, "user-dirs.dirs" }) catch return null;
    defer allocator.free(user_dirs_path);

    const file = std.Io.Dir.cwd().openFile(io, user_dirs_path, .{ .mode = .read_only }) catch return null;
    defer file.close(io);
    var buf: [8192]u8 = undefined;
    const n = file.readPositionalAll(io, &buf, 0) catch return null;
    const content = buf[0..n];

    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (!std.mem.startsWith(u8, line, "XDG_PICTURES_DIR=")) continue;
        var val = std.mem.trim(u8, line["XDG_PICTURES_DIR=".len..], " \t");
        if (val.len >= 2 and val[0] == '"' and val[val.len - 1] == '"') {
            val = val[1 .. val.len - 1];
        }
        if (std.mem.startsWith(u8, val, "$HOME/")) {
            if (home.len == 0) continue;
            return std.fs.path.join(allocator, &.{ home, val["$HOME/".len..] }) catch return null;
        } else if (std.mem.eql(u8, val, "$HOME")) {
            if (home.len == 0) continue;
            return allocator.dupe(u8, home) catch return null;
        } else if (val.len > 0) {
            return allocator.dupe(u8, val) catch return null;
        }
    }
    return null;
}

fn resolveDefaultTargetPath(allocator: std.mem.Allocator, io: std.Io, env_map: *std.process.Environ.Map) ![]u8 {
    if (env_map.get("XDG_PICTURES_DIR")) |p| {
        if (p.len > 0 and pathExistsDir(io, p)) return allocator.dupe(u8, p);
    }
    if (parseUserDirsPictures(allocator, io, env_map)) |p| {
        if (pathExistsDir(io, p)) return p;
        allocator.free(p);
    }
    if (env_map.get("HOME")) |home| {
        if (home.len > 0) {
            const pics = try std.fs.path.join(allocator, &.{ home, "Pictures" });
            if (pathExistsDir(io, pics)) return pics;
            allocator.free(pics);
        }
    }
    return allocator.dupe(u8, ".");
}

fn runViewer(allocator: std.mem.Allocator, io: std.Io, env_map: *std.process.Environ.Map, cfg: CliConfig) !void {
    const owned_default_path: ?[]u8 = if (cfg.path == null) try resolveDefaultTargetPath(allocator, io, env_map) else null;
    defer if (owned_default_path) |p| allocator.free(p);
    const target_path = cfg.path orelse owned_default_path.?;

    const state_path = try state.resolveStatePath(allocator, env_map);
    defer allocator.free(state_path);
    var app_state = state.load(allocator, io, state_path);
    if (cfg.sort_override) |s| app_state.sort_mode = s;
    if (cfg.backdrop_override) |b| app_state.backdrop = b;

    var scan_list = dir_scan.DirList.init(allocator);
    var current_idx: usize = 0;
    if (dir_scan.scanSiblings(allocator, io, target_path, app_state.sort_mode)) |scan| {
        scan_list = scan.list;
        current_idx = scan.initial_index;
    } else |err| {
        // When explicitly passed a missing path, still report error; for zero-arg launch, open empty-state window.
        if (cfg.path != null) return err;
    }
    defer scan_list.deinit();

    const has_images = scan_list.len() > 0;
    var active_meta: metadata.MetadataReport = .{};
    // Header-only (< 64 KB) read BEFORE mapping Wayland window for instant launch.
    if (has_images) {
        readInitialMetadata(io, scan_list.items.items[current_idx].path, &active_meta);
    }

    var title_buf: [320]u8 = undefined;
    const init_title: [:0]const u8 = if (has_images)
        std.fmt.bufPrintSentinel(&title_buf, "lumen — {s}", .{scan_list.items.items[current_idx].name}, 0) catch "lumen"
    else
        "lumen";

    var wl = try wayland.WaylandClient.init(allocator, app_state.window_width, app_state.window_height, init_title);
    defer wl.deinit();

    var renderer = try gl.GlRenderer.init(allocator, wl.rawHandle());
    defer renderer.deinit();

    // Non-blocking eventfd wake pipe for worker completion notifications.
    const efd_raw = std.os.linux.eventfd(0, std.os.linux.EFD.NONBLOCK | std.os.linux.EFD.CLOEXEC);
    const wake_fd: std.posix.fd_t = @intCast(efd_raw);
    defer _ = std.os.linux.close(wake_fd);

    var cache = cache_mod.RingCache.init(allocator, io, cache_mod.default_byte_budget, wake_fd);
    try cache.startWorkers(2);
    defer cache.deinit();

    var zoom = gl.ZoomState{
        .scale = if (has_images)
            gl.computeFitScale(
                active_meta.width,
                active_meta.height,
                @floatFromInt(wl.bufferWidth()),
                @floatFromInt(wl.bufferHeight()),
                active_meta.orientation,
                0,
            )
        else
            1.0,
        .pan_x = 0,
        .pan_y = 0,
    };
    var fit_mode = true;
    var user_rot: u2 = 0;
    var overlay_mode: gl.OverlayMode = .none;
    var inspector_scroll: f32 = 0;
    var last_activity_ms: i64 = nowMs();
    var toast_buf: [160]u8 = undefined;
    var toast_len: usize = 0;
    var toast_until_ms: i64 = 0;
    var dirty = true;
    var running = true;
    var strip_keep_icc = app_state.keep_icc_on_strip;
    var hovered_btn: ?gl.ButtonId = null;
    var pressed_btn: ?gl.ButtonId = null;
    var ui_drag_blocked = false;
    var hover_in_toolbar = false;
    var bar_currently_visible = true;

    if (has_images) {
        scheduleWindow(&cache, &scan_list, current_idx, @intCast(wl.bufferWidth()), @intCast(wl.bufferHeight()));
    }

    while (running) {
        const t_now = nowMs();

        // Check completed strip toast & refresh slot/metadata
        var sb: [160]u8 = undefined;
        if (cache.takeStripToast(&sb)) |t| {
            @memcpy(toast_buf[0..t.msg.len], t.msg);
            toast_len = t.msg.len;
            toast_until_ms = t_now + 2800;
            cache.invalidateIndex(t.dir_index);
            if (t.dir_index == current_idx and scan_list.len() > 0) {
                readInitialMetadata(io, scan_list.items.items[current_idx].path, &active_meta);
                scheduleWindow(&cache, &scan_list, current_idx, @intCast(wl.bufferWidth()), @intCast(wl.bufferHeight()));
            }
            dirty = true;
        }

        // Upload ready image slot if available (preview or full)
        cache.mutex.lockUncancelable(io);
        if (cache.getSlot(current_idx)) |slot| {
            if (!slot.uploaded) {
                if (slot.image) |img| {
                    renderer.uploadImage(img) catch {};
                    active_meta = slot.meta;
                    slot.uploaded = true;
                    if (fit_mode) {
                        zoom.scale = gl.computeFitScale(
                            img.width,
                            img.height,
                            @floatFromInt(wl.bufferWidth()),
                            @floatFromInt(wl.bufferHeight()),
                            img.orientation,
                            user_rot,
                        );
                        zoom.pan_x = 0;
                        zoom.pan_y = 0;
                    }
                    dirty = true;
                }
            }
        }
        cache.mutex.unlock(io);

        // Process Wayland events
        wl.pumpKeyRepeat(t_now);
        for (wl.events.items) |ev| {
            switch (ev) {
                .close => running = false,
                .resize => {
                    wl.syncEglSize();
                    if (fit_mode and renderer.img_w > 0) {
                        zoom.scale = gl.computeFitScale(renderer.img_w, renderer.img_h, @floatFromInt(wl.bufferWidth()), @floatFromInt(wl.bufferHeight()), renderer.exif_orientation, user_rot);
                        zoom.pan_x = 0;
                        zoom.pan_y = 0;
                    }
                    dirty = true;
                },
                .pointer_move => |pm| {
                    const layout = gl.computeUiLayout(
                        @floatFromInt(wl.bufferWidth()),
                        @floatFromInt(wl.bufferHeight()),
                        wl.scale_factor,
                        fit_mode,
                        strip_keep_icc,
                        app_state.backdrop,
                    );
                    const new_hover = layout.hitTest(pm.cursor_x, pm.cursor_y, overlay_mode, bar_currently_visible or hover_in_toolbar);
                    const new_in_bar = pm.cursor_x >= 0 and pm.cursor_y >= 0 and layout.toolbar_rect.contains(pm.cursor_x, pm.cursor_y);
                    if (new_hover != hovered_btn or new_in_bar != hover_in_toolbar) {
                        hovered_btn = new_hover;
                        hover_in_toolbar = new_in_bar;
                        dirty = true;
                    }
                    if (new_in_bar or new_hover != null) {
                        last_activity_ms = t_now;
                    }
                },
                .pointer_button => |pb| {
                    if (pb.button != 272) continue;
                    const layout = gl.computeUiLayout(
                        @floatFromInt(wl.bufferWidth()),
                        @floatFromInt(wl.bufferHeight()),
                        wl.scale_factor,
                        fit_mode,
                        strip_keep_icc,
                        app_state.backdrop,
                    );
                    const show_bar = bar_currently_visible or hover_in_toolbar or (t_now < toast_until_ms) or !has_images;
                    const hit = layout.hitTest(pb.cursor_x, pb.cursor_y, overlay_mode, show_bar);
                    const over_ui = layout.isOverInteractiveUi(pb.cursor_x, pb.cursor_y, overlay_mode, show_bar);
                    if (pb.pressed) {
                        ui_drag_blocked = over_ui;
                        if (hit) |btn| {
                            pressed_btn = btn;
                            last_activity_ms = t_now;
                            dirty = true;
                        } else if (over_ui) {
                            pressed_btn = null;
                            last_activity_ms = t_now;
                            dirty = true;
                        } else {
                            pressed_btn = null;
                        }
                    } else {
                        const was_pressed = pressed_btn;
                        pressed_btn = null;
                        ui_drag_blocked = false;
                        dirty = true;
                        if (was_pressed != null and was_pressed == hit) {
                            const btn = was_pressed.?;
                            last_activity_ms = t_now;
                            const bw_f: f64 = @floatFromInt(wl.bufferWidth());
                            const bh_f: f64 = @floatFromInt(wl.bufferHeight());
                            switch (btn) {
                                .prev => if (scan_list.len() > 0) {
                                    current_idx = (current_idx + scan_list.len() - 1) % scan_list.len();
                                    user_rot = 0;
                                    fit_mode = true;
                                    inspector_scroll = 0;
                                    readInitialMetadata(io, scan_list.items.items[current_idx].path, &active_meta);
                                    const tstr = std.fmt.bufPrintSentinel(&title_buf, "lumen — {s}", .{scan_list.items.items[current_idx].name}, 0) catch "lumen";
                                    wl.setTitle(tstr);
                                    scheduleWindow(&cache, &scan_list, current_idx, @intCast(wl.bufferWidth()), @intCast(wl.bufferHeight()));
                                },
                                .next => if (scan_list.len() > 0) {
                                    current_idx = (current_idx + 1) % scan_list.len();
                                    user_rot = 0;
                                    fit_mode = true;
                                    inspector_scroll = 0;
                                    readInitialMetadata(io, scan_list.items.items[current_idx].path, &active_meta);
                                    const tstr = std.fmt.bufPrintSentinel(&title_buf, "lumen — {s}", .{scan_list.items.items[current_idx].name}, 0) catch "lumen";
                                    wl.setTitle(tstr);
                                    scheduleWindow(&cache, &scan_list, current_idx, @intCast(wl.bufferWidth()), @intCast(wl.bufferHeight()));
                                },
                                .zoom_out => {
                                    zoom = gl.zoomAnchored(zoom, bw_f * 0.5, bh_f * 0.5, bw_f, bh_f, zoom.scale / 1.2);
                                    fit_mode = false;
                                },
                                .zoom_in => {
                                    zoom = gl.zoomAnchored(zoom, bw_f * 0.5, bh_f * 0.5, bw_f, bh_f, zoom.scale * 1.2);
                                    fit_mode = false;
                                },
                                .zoom_toggle => {
                                    if (fit_mode) {
                                        fit_mode = false;
                                        zoom = gl.zoomAnchored(zoom, bw_f * 0.5, bh_f * 0.5, bw_f, bh_f, 1.0);
                                    } else {
                                        fit_mode = true;
                                        zoom.scale = gl.computeFitScale(renderer.img_w, renderer.img_h, bw_f, bh_f, renderer.exif_orientation, user_rot);
                                        zoom.pan_x = 0;
                                        zoom.pan_y = 0;
                                    }
                                },
                                .rot_left => {
                                    user_rot = user_rot -% 1;
                                    if (fit_mode) {
                                        zoom.scale = gl.computeFitScale(renderer.img_w, renderer.img_h, bw_f, bh_f, renderer.exif_orientation, user_rot);
                                    }
                                },
                                .rot_right => {
                                    user_rot = user_rot +% 1;
                                    if (fit_mode) {
                                        zoom.scale = gl.computeFitScale(renderer.img_w, renderer.img_h, bw_f, bh_f, renderer.exif_orientation, user_rot);
                                    }
                                },
                                .backdrop => app_state.backdrop = app_state.backdrop.next(),
                                .info => {
                                    inspector_scroll = 0;
                                    overlay_mode = if (overlay_mode == .inspector) .none else .inspector;
                                },
                                .strip => if (scan_list.len() > 0) {
                                    strip_keep_icc = app_state.keep_icc_on_strip;
                                    overlay_mode = .strip_prompt;
                                },
                                .fullscreen => wl.toggleFullscreen(),
                                .drawer_copy => {
                                    var aw: std.Io.Writer.Allocating = .init(allocator);
                                    metadata.formatReport(&active_meta, &aw.writer) catch {};
                                    if (aw.toOwnedSlice()) |txt| {
                                        wl.copyClipboard(txt);
                                        allocator.free(txt);
                                        const m = "Copied metadata report to clipboard";
                                        @memcpy(toast_buf[0..m.len], m);
                                        toast_len = m.len;
                                        toast_until_ms = t_now + 1800;
                                    } else |_| {}
                                    aw.deinit();
                                },
                                .drawer_close => overlay_mode = .none,
                                .prompt_strip => {
                                    overlay_mode = .none;
                                    if (scan_list.len() > 0) {
                                        if (allocator.create(StripTaskCtx)) |ctx| {
                                            if (allocator.dupe(u8, scan_list.items.items[current_idx].path)) |pdup| {
                                                ctx.* = .{
                                                    .allocator = allocator,
                                                    .io = io,
                                                    .cache = &cache,
                                                    .dir_index = current_idx,
                                                    .path = pdup,
                                                    .options = .{ .keep_icc = strip_keep_icc, .keep_orientation = false },
                                                };
                                                if (std.Thread.spawn(.{}, stripWorkerThread, .{ctx})) |thr| {
                                                    thr.detach();
                                                } else |_| {
                                                    allocator.free(pdup);
                                                    allocator.destroy(ctx);
                                                }
                                            } else |_| {
                                                allocator.destroy(ctx);
                                            }
                                        } else |_| {}
                                    }
                                },
                                .prompt_keep_icc => {
                                    strip_keep_icc = !strip_keep_icc;
                                    app_state.keep_icc_on_strip = strip_keep_icc;
                                    const m = if (strip_keep_icc) "Strip mode: keep ICC ON" else "Strip mode: keep ICC OFF";
                                    @memcpy(toast_buf[0..m.len], m);
                                    toast_len = m.len;
                                    toast_until_ms = t_now + 1800;
                                },
                                .prompt_cancel => overlay_mode = .none,
                            }
                        }
                    }
                },
                .drag_pan => |dp| {
                    if (ui_drag_blocked or pressed_btn != null) continue;
                    zoom.pan_x += dp.dx;
                    zoom.pan_y += dp.dy;
                    fit_mode = false;
                    last_activity_ms = t_now;
                    dirty = true;
                },
                .scroll => |sc| {
                    const layout = gl.computeUiLayout(
                        @floatFromInt(wl.bufferWidth()),
                        @floatFromInt(wl.bufferHeight()),
                        wl.scale_factor,
                        fit_mode,
                        strip_keep_icc,
                        app_state.backdrop,
                    );
                    if (overlay_mode == .strip_prompt and layout.prompt_rect.contains(sc.cursor_x, sc.cursor_y)) {
                        continue;
                    }
                    if (bar_currently_visible and layout.toolbar_rect.contains(sc.cursor_x, sc.cursor_y)) {
                        continue;
                    }
                    if (overlay_mode == .inspector) {
                        inspector_scroll = @max(0.0, inspector_scroll + sc.dy * 2.5);
                    } else {
                        const factor: f32 = if (sc.dy < 0) 1.15 else (1.0 / 1.15);
                        zoom = gl.zoomAnchored(zoom, sc.cursor_x, sc.cursor_y, @floatFromInt(wl.bufferWidth()), @floatFromInt(wl.bufferHeight()), zoom.scale * factor);
                        fit_mode = false;
                    }
                    last_activity_ms = t_now;
                    dirty = true;
                },
                .pinch_zoom => |pz| {
                    zoom = gl.zoomAnchored(zoom, pz.cursor_x, pz.cursor_y, @floatFromInt(wl.bufferWidth()), @floatFromInt(wl.bufferHeight()), zoom.scale * pz.scale_delta);
                    fit_mode = false;
                    last_activity_ms = t_now;
                    dirty = true;
                },
                .key => |kp| {
                    last_activity_ms = t_now;
                    dirty = true;

                    if (overlay_mode == .strip_prompt) {
                        switch (kp.keysym) {
                            keysym.Escape => overlay_mode = .none,
                            keysym.k, keysym.K => {
                                strip_keep_icc = !strip_keep_icc;
                                app_state.keep_icc_on_strip = strip_keep_icc;
                                const m = if (strip_keep_icc) "Strip mode: keep ICC ON" else "Strip mode: keep ICC OFF";
                                @memcpy(toast_buf[0..m.len], m);
                                toast_len = m.len;
                                toast_until_ms = t_now + 1800;
                            },
                            keysym.Return => {
                                overlay_mode = .none;
                                if (scan_list.len() == 0) continue;
                                if (allocator.create(StripTaskCtx)) |ctx| {
                                    if (allocator.dupe(u8, scan_list.items.items[current_idx].path)) |pdup| {
                                        ctx.* = .{
                                            .allocator = allocator,
                                            .io = io,
                                            .cache = &cache,
                                            .dir_index = current_idx,
                                            .path = pdup,
                                            .options = .{ .keep_icc = strip_keep_icc, .keep_orientation = false },
                                        };
                                        if (std.Thread.spawn(.{}, stripWorkerThread, .{ctx})) |thr| {
                                            thr.detach();
                                        } else |_| {
                                            allocator.free(pdup);
                                            allocator.destroy(ctx);
                                        }
                                    } else |_| {
                                        allocator.destroy(ctx);
                                    }
                                } else |_| {}
                            },
                            else => {},
                        }
                        continue;
                    }

                    if (overlay_mode == .inspector and kp.keysym == keysym.c) {
                        var aw: std.Io.Writer.Allocating = .init(allocator);
                        metadata.formatReport(&active_meta, &aw.writer) catch {};
                        if (aw.toOwnedSlice()) |txt| {
                            wl.copyClipboard(txt);
                            allocator.free(txt);
                            const m = "Copied metadata report to clipboard";
                            @memcpy(toast_buf[0..m.len], m);
                            toast_len = m.len;
                            toast_until_ms = t_now + 1800;
                        } else |_| {}
                        aw.deinit();
                        continue;
                    }

                    switch (kp.keysym) {
                        keysym.q => running = false,
                        keysym.Escape => {
                            if (overlay_mode != .none) {
                                overlay_mode = .none;
                            } else {
                                running = false;
                            }
                        },
                        keysym.Right, keysym.space, keysym.j => {
                            if (scan_list.len() == 0) continue;
                            current_idx = (current_idx + 1) % scan_list.len();
                            user_rot = 0;
                            fit_mode = true;
                            inspector_scroll = 0;
                            readInitialMetadata(io, scan_list.items.items[current_idx].path, &active_meta);
                            const tstr = std.fmt.bufPrintSentinel(&title_buf, "lumen — {s}", .{scan_list.items.items[current_idx].name}, 0) catch "lumen";
                            wl.setTitle(tstr);
                            scheduleWindow(&cache, &scan_list, current_idx, @intCast(wl.bufferWidth()), @intCast(wl.bufferHeight()));
                        },
                        keysym.Left, keysym.BackSpace, keysym.k => {
                            if (scan_list.len() == 0) continue;
                            current_idx = (current_idx + scan_list.len() - 1) % scan_list.len();
                            user_rot = 0;
                            fit_mode = true;
                            inspector_scroll = 0;
                            readInitialMetadata(io, scan_list.items.items[current_idx].path, &active_meta);
                            const tstr = std.fmt.bufPrintSentinel(&title_buf, "lumen — {s}", .{scan_list.items.items[current_idx].name}, 0) catch "lumen";
                            wl.setTitle(tstr);
                            scheduleWindow(&cache, &scan_list, current_idx, @intCast(wl.bufferWidth()), @intCast(wl.bufferHeight()));
                        },
                        keysym.Home => {
                            if (scan_list.len() == 0) continue;
                            current_idx = 0;
                            user_rot = 0;
                            fit_mode = true;
                            inspector_scroll = 0;
                            readInitialMetadata(io, scan_list.items.items[current_idx].path, &active_meta);
                            scheduleWindow(&cache, &scan_list, current_idx, @intCast(wl.bufferWidth()), @intCast(wl.bufferHeight()));
                        },
                        keysym.End => {
                            if (scan_list.len() == 0) continue;
                            current_idx = scan_list.len() - 1;
                            user_rot = 0;
                            fit_mode = true;
                            inspector_scroll = 0;
                            readInitialMetadata(io, scan_list.items.items[current_idx].path, &active_meta);
                            scheduleWindow(&cache, &scan_list, current_idx, @intCast(wl.bufferWidth()), @intCast(wl.bufferHeight()));
                        },
                        keysym.@"1" => {
                            fit_mode = false;
                            zoom = gl.zoomAnchored(zoom, wl.cursor_x, wl.cursor_y, @floatFromInt(wl.bufferWidth()), @floatFromInt(wl.bufferHeight()), 1.0);
                        },
                        keysym.@"0", keysym.f => {
                            fit_mode = true;
                            zoom.scale = gl.computeFitScale(renderer.img_w, renderer.img_h, @floatFromInt(wl.bufferWidth()), @floatFromInt(wl.bufferHeight()), renderer.exif_orientation, user_rot);
                            zoom.pan_x = 0;
                            zoom.pan_y = 0;
                        },
                        keysym.r => {
                            user_rot = user_rot +% 1;
                            if (fit_mode) {
                                zoom.scale = gl.computeFitScale(renderer.img_w, renderer.img_h, @floatFromInt(wl.bufferWidth()), @floatFromInt(wl.bufferHeight()), renderer.exif_orientation, user_rot);
                            }
                        },
                        keysym.R => {
                            user_rot = user_rot -% 1;
                            if (fit_mode) {
                                zoom.scale = gl.computeFitScale(renderer.img_w, renderer.img_h, @floatFromInt(wl.bufferWidth()), @floatFromInt(wl.bufferHeight()), renderer.exif_orientation, user_rot);
                            }
                        },
                        keysym.b => app_state.backdrop = app_state.backdrop.next(),
                        keysym.o => app_state.osd_enabled = !app_state.osd_enabled,
                        keysym.i => overlay_mode = if (overlay_mode == .summary) .none else .summary,
                        keysym.I => {
                            inspector_scroll = 0;
                            overlay_mode = if (overlay_mode == .inspector) .none else .inspector;
                        },
                        keysym.S => {
                            if (scan_list.len() == 0) continue;
                            strip_keep_icc = app_state.keep_icc_on_strip;
                            overlay_mode = .strip_prompt;
                        },
                        keysym.F11 => wl.toggleFullscreen(),
                        keysym.Page_Down => if (overlay_mode == .inspector) {
                            inspector_scroll += 160.0;
                        },
                        keysym.Page_Up => if (overlay_mode == .inspector) {
                            inspector_scroll = @max(0.0, inspector_scroll - 160.0);
                        },
                        keysym.y => {
                            if (scan_list.len() == 0) continue;
                            wl.copyClipboard(scan_list.items.items[current_idx].path);
                            const m = "Copied file path to clipboard";
                            @memcpy(toast_buf[0..m.len], m);
                            toast_len = m.len;
                            toast_until_ms = t_now + 1800;
                        },
                        else => {},
                    }
                },
            }
        }
        wl.events.clearRetainingCapacity();

        const osd_visible = !has_images or hover_in_toolbar or (t_now - last_activity_ms) < 1800;
        bar_currently_visible = (t_now < toast_until_ms) or (app_state.osd_enabled and osd_visible);
        const active_toast = if (t_now < toast_until_ms)
            toast_buf[0..toast_len]
        else if (scan_list.len() == 0)
            "No supported images found"
        else
            "";

        if (dirty or (app_state.osd_enabled and osd_visible)) {
            renderer.render(
                wl.bufferWidth(),
                wl.bufferHeight(),
                wl.scale_factor,
                app_state.backdrop,
                zoom,
                user_rot,
                .{
                    .osd_enabled = app_state.osd_enabled,
                    .osd_visible = osd_visible,
                    .overlay_mode = overlay_mode,
                    .fit_mode = fit_mode,
                    .keep_icc = strip_keep_icc,
                    .backdrop = app_state.backdrop,
                    .hovered_btn = hovered_btn,
                    .pressed_btn = pressed_btn,
                    .toast_text = active_toast,
                    .filename = if (scan_list.len() > 0) scan_list.items.items[current_idx].name else "",
                    .index = current_idx,
                    .total = scan_list.len(),
                    .width = if (renderer.img_w > 0) renderer.img_w else active_meta.width,
                    .height = if (renderer.img_h > 0) renderer.img_h else active_meta.height,
                    .zoom = @floatCast(zoom.scale),
                    .is_preview = if (scan_list.len() > 0) (if (cache.getSlot(current_idx)) |s| s.is_preview else false) else false,
                    .inspector_scroll_px = inspector_scroll,
                    .meta = if (scan_list.len() > 0) &active_meta else null,
                },
            );
            dirty = false;
        }

        if (!running) break;

        wl.flush();
        var timeout_ms: i32 = 250;
        if (wl.nextRepeatTimeoutMs(t_now)) |rt| timeout_ms = @min(timeout_ms, rt);
        if (osd_visible) {
            const rem = 1800 - (t_now - last_activity_ms);
            if (rem > 0) timeout_ms = @min(timeout_ms, @as(i32, @intCast(@min(rem + 10, 250))));
        }

        var fds = [_]std.os.linux.pollfd{
            .{ .fd = wl.fd(), .events = std.os.linux.POLL.IN, .revents = 0 },
            .{ .fd = wake_fd, .events = std.os.linux.POLL.IN, .revents = 0 },
        };
        const prc = std.os.linux.poll(&fds, fds.len, timeout_ms);
        if (@as(isize, @bitCast(prc)) > 0) {
            if ((fds[0].revents & std.os.linux.POLL.IN) != 0) {
                try wl.dispatch(true);
            }
            if ((fds[0].revents & (std.os.linux.POLL.ERR | std.os.linux.POLL.HUP)) != 0) {
                running = false;
            }
            if ((fds[1].revents & std.os.linux.POLL.IN) != 0) {
                var drain: u64 = 0;
                _ = std.os.linux.read(wake_fd, std.mem.asBytes(&drain), 8);
                dirty = true;
            }
        } else {
            try wl.dispatch(false);
        }
    }

    app_state.window_width = @intCast(@max(wl.width, 320));
    app_state.window_height = @intCast(@max(wl.height, 240));
    state.save(allocator, io, state_path, app_state) catch {};
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var out_buf: [4096]u8 = undefined;
    var stdout_w = std.Io.File.stdout().writer(io, &out_buf);
    const out = &stdout_w.interface;

    const cfg = parseArgs(args) catch |err| {
        var err_buf: [512]u8 = undefined;
        var stderr_w = std.Io.File.stderr().writer(io, &err_buf);
        try stderr_w.interface.print("lumen: {s}\n", .{@errorName(err)});
        try printHelp(&stderr_w.interface);
        try stderr_w.interface.flush();
        std.process.exit(2);
    };

    switch (cfg.mode) {
        .version => {
            try out.print("lumen {s}\n", .{build_options.version});
            try out.flush();
        },
        .help => {
            try printHelp(out);
            try out.flush();
        },
        .metadata => {
            const p = cfg.path orelse {
                try out.writeAll("lumen: missing path for --metadata\n");
                try out.flush();
                std.process.exit(2);
            };
            try runMetadataCli(allocator, io, p, out);
            try out.flush();
        },
        .strip => {
            try runStripCli(allocator, io, cfg, out);
            try out.flush();
        },
        .benchmark => {
            const p = cfg.path orelse {
                try out.writeAll("lumen: missing path for --benchmark\n");
                try out.flush();
                std.process.exit(2);
            };
            try runBenchmarkCli(allocator, io, p, cfg.bench_iterations, out);
            try out.flush();
        },
        .view => {
            try runViewer(allocator, io, init.environ_map, cfg);
        },
    }
}
