const std = @import("std");

pub const BackdropMode = enum {
    dark,
    light,
    checker,

    pub fn next(self: BackdropMode) BackdropMode {
        return switch (self) {
            .dark => .light,
            .light => .checker,
            .checker => .dark,
        };
    }

    pub fn label(self: BackdropMode) []const u8 {
        return switch (self) {
            .dark => "dark",
            .light => "light",
            .checker => "checker",
        };
    }
};

pub const SortMode = enum {
    natural_name,
    mtime,
    size,

    pub fn parse(s: []const u8) ?SortMode {
        if (std.mem.eql(u8, s, "name") or std.mem.eql(u8, s, "natural_name")) return .natural_name;
        if (std.mem.eql(u8, s, "mtime")) return .mtime;
        if (std.mem.eql(u8, s, "size")) return .size;
        return null;
    }

    pub fn label(self: SortMode) []const u8 {
        return switch (self) {
            .natural_name => "name",
            .mtime => "mtime",
            .size => "size",
        };
    }
};

pub const AppState = struct {
    backdrop: BackdropMode = .dark,
    sort_mode: SortMode = .natural_name,
    osd_enabled: bool = true,
    keep_icc_on_strip: bool = true,
    window_width: u32 = 1280,
    window_height: u32 = 800,
};

/// Serialize AppState to JSON bytes. Caller owns returned slice.
pub fn serialize(allocator: std.mem.Allocator, state: AppState) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    try std.json.Stringify.value(state, .{ .whitespace = .indent_2 }, &aw.writer);
    try aw.writer.writeByte('\n');
    return aw.toOwnedSlice();
}

/// Deserialize JSON into AppState, recovering cleanly to defaults on corrupt or partial JSON.
pub fn deserialize(allocator: std.mem.Allocator, json_bytes: []const u8) AppState {
    const parsed = std.json.parseFromSlice(AppState, allocator, json_bytes, .{
        .ignore_unknown_fields = true,
    }) catch return .{};
    defer parsed.deinit();
    var s = parsed.value;
    if (s.window_width < 320 or s.window_width > 16384) s.window_width = 1280;
    if (s.window_height < 240 or s.window_height > 16384) s.window_height = 800;
    return s;
}

pub fn resolveStatePath(allocator: std.mem.Allocator, env_map: *std.process.Environ.Map) ![]u8 {
    if (env_map.get("XDG_STATE_HOME")) |xdg| {
        if (xdg.len > 0) {
            return std.fs.path.join(allocator, &.{ xdg, "lumen", "state.json" });
        }
    }
    if (env_map.get("HOME")) |home| {
        if (home.len > 0) {
            return std.fs.path.join(allocator, &.{ home, ".local", "state", "lumen", "state.json" });
        }
    }
    return allocator.dupe(u8, "/tmp/lumen-state.json");
}

pub fn load(allocator: std.mem.Allocator, io: std.Io, path: []const u8) AppState {
    const file = std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_only }) catch return .{};
    defer file.close(io);
    const stat = file.stat(io) catch return .{};
    if (stat.size == 0 or stat.size > 64 * 1024) return .{};
    const buf = allocator.alloc(u8, @intCast(stat.size)) catch return .{};
    defer allocator.free(buf);
    const got = file.readPositionalAll(io, buf, 0) catch return .{};
    return deserialize(allocator, buf[0..got]);
}

pub fn save(allocator: std.mem.Allocator, io: std.Io, path: []const u8, state: AppState) !void {
    if (std.fs.path.dirname(path)) |dir| {
        try std.Io.Dir.cwd().createDirPath(io, dir);
    }
    const json_bytes = try serialize(allocator, state);
    defer allocator.free(json_bytes);

    const parent = std.fs.path.dirname(path) orelse ".";
    const base = std.fs.path.basename(path);
    const tmp_name = try std.fmt.allocPrint(allocator, ".{s}.tmp", .{base});
    defer allocator.free(tmp_name);
    const tmp_path = try std.fs.path.join(allocator, &.{ parent, tmp_name });
    defer allocator.free(tmp_path);

    const f = try std.Io.Dir.cwd().createFile(io, tmp_path, .{ .truncate = true });
    errdefer {
        f.close(io);
        std.Io.Dir.cwd().deleteFile(io, tmp_path) catch {};
    }
    try f.writeStreamingAll(io, json_bytes);
    try f.sync(io);
    f.close(io);
    try std.Io.Dir.rename(std.Io.Dir.cwd(), tmp_path, std.Io.Dir.cwd(), path, io);
}
