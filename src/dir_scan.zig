const std = @import("std");
const state = @import("state.zig");
const metadata = @import("metadata.zig");

pub const SortMode = state.SortMode;

pub const DirEntry = struct {
    path: []u8, // full path (owned by DirList allocator)
    name: []u8, // basename slice pointing into `path`
    size: u64,
    mtime_ns: i128,
};

pub const DirList = struct {
    allocator: std.mem.Allocator,
    items: std.ArrayList(DirEntry) = .empty,

    pub fn init(allocator: std.mem.Allocator) DirList {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *DirList) void {
        for (self.items.items) |entry| {
            self.allocator.free(entry.path);
        }
        self.items.deinit(self.allocator);
    }

    pub fn len(self: *const DirList) usize {
        return self.items.items.len;
    }

    pub fn findPath(self: *const DirList, target_path: []const u8) ?usize {
        for (self.items.items, 0..) |entry, i| {
            if (std.mem.eql(u8, entry.path, target_path)) return i;
        }
        const target_base = std.fs.path.basename(target_path);
        for (self.items.items, 0..) |entry, i| {
            if (std.mem.eql(u8, entry.name, target_base)) return i;
        }
        return null;
    }

    pub fn sort(self: *DirList, mode: SortMode) void {
        const Ctx = struct { mode: SortMode };
        std.mem.sort(DirEntry, self.items.items, Ctx{ .mode = mode }, struct {
            fn lessThan(ctx: Ctx, a: DirEntry, b: DirEntry) bool {
                return switch (ctx.mode) {
                    .natural_name => naturalLessThan(a.name, b.name),
                    .mtime => if (a.mtime_ns != b.mtime_ns) a.mtime_ns < b.mtime_ns else naturalLessThan(a.name, b.name),
                    .size => if (a.size != b.size) a.size < b.size else naturalLessThan(a.name, b.name),
                };
            }
        }.lessThan);
    }
};

/// Natural numeric order comparison (e.g. "img2.jpg" < "img10.jpg", Unicode codepoint aware).
pub fn naturalCompare(a: []const u8, b: []const u8) std.math.Order {
    var ia: usize = 0;
    var ib: usize = 0;

    while (ia < a.len and ib < b.len) {
        const ca = a[ia];
        const cb = b[ib];

        if (std.ascii.isDigit(ca) and std.ascii.isDigit(cb)) {
            const start_a = ia;
            const start_b = ib;
            while (ia < a.len and a[ia] == '0') ia += 1;
            while (ib < b.len and b[ib] == '0') ib += 1;
            const sig_a = ia;
            const sig_b = ib;
            while (ia < a.len and std.ascii.isDigit(a[ia])) ia += 1;
            while (ib < b.len and std.ascii.isDigit(b[ib])) ib += 1;
            const len_a = ia - sig_a;
            const len_b = ib - sig_b;
            if (len_a != len_b) {
                return std.math.order(len_a, len_b);
            }
            const ord = std.mem.order(u8, a[sig_a..ia], b[sig_b..ib]);
            if (ord != .eq) return ord;
            // Tie-break numeric runs with leading zeros by raw run length (e.g. "01" vs "1").
            const raw_a = ia - start_a;
            const raw_b = ib - start_b;
            if (raw_a != raw_b) return std.math.order(raw_a, raw_b);
            continue;
        }

        // Decode UTF-8 codepoints for Unicode-safe case-insensitive comparison.
        const step_a = std.unicode.utf8ByteSequenceLength(ca) catch 1;
        const step_b = std.unicode.utf8ByteSequenceLength(cb) catch 1;
        const end_a = @min(ia + step_a, a.len);
        const end_b = @min(ib + step_b, b.len);

        const cp_a: u21 = if (step_a == 1)
            std.ascii.toLower(ca)
        else
            std.unicode.utf8Decode(a[ia..end_a]) catch ca;
        const cp_b: u21 = if (step_b == 1)
            std.ascii.toLower(cb)
        else
            std.unicode.utf8Decode(b[ib..end_b]) catch cb;

        if (cp_a != cp_b) return std.math.order(cp_a, cp_b);
        ia = end_a;
        ib = end_b;
    }

    if (ia != a.len) return .gt;
    if (ib != b.len) return .lt;
    // Exact case-sensitive deterministic tie-break.
    return std.mem.order(u8, a, b);
}

pub fn naturalLessThan(a: []const u8, b: []const u8) bool {
    return naturalCompare(a, b) == .lt;
}

fn sniffFileHeader(io: std.Io, full_path: []const u8) metadata.ImageFormat {
    const file = std.Io.Dir.cwd().openFile(io, full_path, .{ .mode = .read_only }) catch return .unknown;
    defer file.close(io);
    var hdr: [64]u8 = undefined;
    const n = file.readPositionalAll(io, &hdr, 0) catch return .unknown;
    return metadata.sniffFormat(hdr[0..n]);
}

/// Discover sibling images in the directory containing `target_path` (or `target_path` itself if it's a dir).
/// Filters dotfiles, protects against symlink loops via inode tracking, and sorts by `mode`.
pub fn scanSiblings(
    allocator: std.mem.Allocator,
    io: std.Io,
    target_path: []const u8,
    mode: SortMode,
) !struct { list: DirList, initial_index: usize } {
    var list = DirList.init(allocator);
    errdefer list.deinit();

    var is_dir = false;
    const st = std.Io.Dir.cwd().statFile(io, target_path, .{}) catch |err| switch (err) {
        else => return err,
    };
    if (st.kind == .directory) is_dir = true;

    const dir_path = if (is_dir) target_path else (std.fs.path.dirname(target_path) orelse ".");
    var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
    defer dir.close(io);

    var visited_inodes: std.AutoHashMap(u64, void) = .init(allocator);
    defer visited_inodes.deinit();

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.name.len == 0 or entry.name[0] == '.') continue; // skip dotfiles
        if (entry.kind != .file and entry.kind != .sym_link) continue;

        const full_path = try std.fs.path.join(allocator, &.{ dir_path, entry.name });
        errdefer allocator.free(full_path);

        // Follow symlinks safely while preventing loops/duplicates via inode tracking.
        const est = dir.statFile(io, entry.name, .{}) catch {
            allocator.free(full_path);
            continue;
        };
        if (est.kind != .file) {
            allocator.free(full_path);
            continue;
        }
        const inode_key: u64 = @intCast(est.inode);
        if (entry.kind == .sym_link) {
            if (visited_inodes.contains(inode_key)) {
                allocator.free(full_path);
                continue;
            }
        }

        // Magic-byte sniffing — never trust extensions alone.
        const fmt = sniffFileHeader(io, full_path);
        if (fmt == .unknown) {
            allocator.free(full_path);
            continue;
        }

        try visited_inodes.put(inode_key, {});
        const base = std.fs.path.basename(full_path);
        try list.items.append(allocator, .{
            .path = full_path,
            .name = @constCast(base),
            .size = est.size,
            .mtime_ns = est.mtime.nanoseconds,
        });
    }

    list.sort(mode);

    const initial_index: usize = if (is_dir or list.len() == 0)
        0
    else
        list.findPath(target_path) orelse 0;

    return .{ .list = list, .initial_index = initial_index };
}
