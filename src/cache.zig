const std = @import("std");
const decoder = @import("decoder.zig");
const metadata = @import("metadata.zig");

pub const slot_count: usize = 4; // prev, current, next, next + 1
pub const default_byte_budget: usize = 512 * 1024 * 1024; // 512 MiB

pub const JobKind = enum {
    decode_preview,
    decode_full,
    metadata_only,
};

pub const DecodeJob = struct {
    generation: u64,
    dir_index: usize,
    path: []const u8,
    kind: JobKind,
    target_w: u32 = 1280,
    target_h: u32 = 800,
    is_current: bool = false,
};

pub const SlotData = struct {
    arena: std.heap.ArenaAllocator,
    occupied: bool = false,
    dir_index: usize = 0,
    generation: u64 = 0,
    bytes_used: usize = 0,
    image: ?decoder.DecodedImage = null,
    meta: metadata.MetadataReport = .{},
    uploaded: bool = false,
    is_preview: bool = false,

    pub fn init(backing: std.mem.Allocator) SlotData {
        return .{ .arena = std.heap.ArenaAllocator.init(backing) };
    }

    pub fn deinit(self: *SlotData) void {
        self.arena.deinit();
    }

    /// O(1) slot reset / eviction.
    pub fn reset(self: *SlotData) void {
        _ = self.arena.reset(.retain_capacity);
        self.occupied = false;
        self.dir_index = 0;
        self.generation = 0;
        self.bytes_used = 0;
        self.image = null;
        self.meta = .{};
        self.uploaded = false;
        self.is_preview = false;
    }

    /// Release retained pages completely (used when byte budget is exceeded).
    pub fn resetFreeAll(self: *SlotData) void {
        _ = self.arena.reset(.free_all);
        self.occupied = false;
        self.dir_index = 0;
        self.generation = 0;
        self.bytes_used = 0;
        self.image = null;
        self.meta = .{};
        self.uploaded = false;
        self.is_preview = false;
    }
};

pub const CustomDecodeResult = struct {
    image: decoder.DecodedImage,
    meta: metadata.MetadataReport,
};

pub const RingCache = struct {
    backing: std.mem.Allocator,
    io: std.Io,
    byte_budget: usize,

    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,

    active_generation: std.atomic.Value(u64) = .init(0),
    shutdown: std.atomic.Value(bool) = .init(false),
    wake_eventfd: ?std.posix.fd_t = null,

    slots: [slot_count]SlotData,
    total_bytes: usize = 0,
    current_dir_index: usize = 0,

    queue: std.ArrayList(DecodeJob) = .empty,
    workers: std.ArrayList(std.Thread) = .empty,

    /// Optional decode hook for unit tests without touching disk.
    custom_decode_fn: ?*const fn (ctx: ?*anyopaque, allocator: std.mem.Allocator, job: DecodeJob) ?CustomDecodeResult = null,
    custom_decode_ctx: ?*anyopaque = null,

    /// Optional strip completion notification
    strip_toast_buf: [160]u8 = undefined,
    strip_toast_len: usize = 0,
    strip_dirty_index: ?usize = null,

    pub fn init(backing: std.mem.Allocator, io: std.Io, byte_budget: usize, wake_eventfd: ?std.posix.fd_t) RingCache {
        return .{
            .backing = backing,
            .io = io,
            .byte_budget = if (byte_budget == 0) default_byte_budget else byte_budget,
            .wake_eventfd = wake_eventfd,
            .slots = .{
                SlotData.init(backing),
                SlotData.init(backing),
                SlotData.init(backing),
                SlotData.init(backing),
            },
        };
    }

    pub fn startWorkers(self: *RingCache, count: usize) !void {
        const n = @max(@as(usize, 1), @min(count, 8));
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const t = try std.Thread.spawn(.{}, workerMain, .{self});
            try self.workers.append(self.backing, t);
        }
    }

    pub fn deinit(self: *RingCache) void {
        self.shutdown.store(true, .release);
        self.mutex.lockUncancelable(self.io);
        self.cond.broadcast(self.io);
        self.mutex.unlock(self.io);

        for (self.workers.items) |t| t.join();
        self.workers.deinit(self.backing);

        self.mutex.lockUncancelable(self.io);
        for (self.queue.items) |job| self.backing.free(@constCast(job.path));
        self.queue.deinit(self.backing);
        for (&self.slots) |*s| s.deinit();
        self.total_bytes = 0;
        self.mutex.unlock(self.io);
    }

    pub fn bumpGeneration(self: *RingCache, new_current_index: usize) u64 {
        const gen = self.active_generation.fetchAdd(1, .acq_rel) + 1;
        self.mutex.lockUncancelable(self.io);
        self.current_dir_index = new_current_index;
        // Drop queued jobs belonging to older generations immediately.
        var keep_idx: usize = 0;
        for (self.queue.items) |job| {
            if (job.generation >= gen) {
                self.queue.items[keep_idx] = job;
                keep_idx += 1;
            } else {
                self.backing.free(@constCast(job.path));
            }
        }
        self.queue.shrinkRetainingCapacity(keep_idx);
        self.mutex.unlock(self.io);
        return gen;
    }

    pub fn enqueue(self: *RingCache, job: DecodeJob) !void {
        const path_dup = try self.backing.dupe(u8, job.path);
        errdefer self.backing.free(path_dup);

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        var owned = job;
        owned.path = path_dup;
        // Current image jumps to the front of the queue (LIFO-ish priority for responsiveness).
        if (owned.is_current) {
            try self.queue.insert(self.backing, 0, owned);
        } else {
            try self.queue.append(self.backing, owned);
        }
        self.cond.signal(self.io);
    }

    pub fn getSlot(self: *RingCache, dir_index: usize) ?*SlotData {
        for (&self.slots) |*s| {
            if (s.occupied and s.dir_index == dir_index) return s;
        }
        return null;
    }

    pub fn invalidateIndex(self: *RingCache, dir_index: usize) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (&self.slots) |*s| {
            if (s.occupied and s.dir_index == dir_index) {
                if (self.total_bytes >= s.bytes_used) self.total_bytes -= s.bytes_used else self.total_bytes = 0;
                s.reset();
            }
        }
    }

    pub fn setStripToast(self: *RingCache, dir_index: usize, msg: []const u8) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const n = @min(msg.len, self.strip_toast_buf.len);
        @memcpy(self.strip_toast_buf[0..n], msg[0..n]);
        self.strip_toast_len = n;
        self.strip_dirty_index = dir_index;
        self.signalWake();
    }

    pub fn takeStripToast(self: *RingCache, out_buf: *[160]u8) ?struct { dir_index: usize, msg: []const u8 } {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.strip_dirty_index) |di| {
            const n = self.strip_toast_len;
            @memcpy(out_buf[0..n], self.strip_toast_buf[0..n]);
            self.strip_dirty_index = null;
            self.strip_toast_len = 0;
            return .{ .dir_index = di, .msg = out_buf[0..n] };
        }
        return null;
    }

    fn signalWake(self: *RingCache) void {
        if (self.wake_eventfd) |fd| {
            const val: u64 = 1;
            _ = std.os.linux.write(fd, std.mem.asBytes(&val), 8);
        }
    }

    fn chooseVictimSlot(self: *RingCache, dir_index: usize) *SlotData {
        // Reuse existing slot for the same index first.
        for (&self.slots) |*s| {
            if (s.occupied and s.dir_index == dir_index) return s;
        }
        // Prefer an empty slot.
        for (&self.slots) |*s| {
            if (!s.occupied) return s;
        }
        // Evict the slot farthest from current_dir_index (never evict current if avoidable).
        var victim: *SlotData = &self.slots[0];
        var best_score: usize = 0;
        for (&self.slots) |*s| {
            const dist = if (s.dir_index >= self.current_dir_index)
                s.dir_index - self.current_dir_index
            else
                self.current_dir_index - s.dir_index;
            if (s.dir_index != self.current_dir_index and dist >= best_score) {
                best_score = dist;
                victim = s;
            }
        }
        return victim;
    }

    fn commitResult(
        self: *RingCache,
        job: DecodeJob,
        temp_arena: *std.heap.ArenaAllocator,
        img: decoder.DecodedImage,
        meta: metadata.MetadataReport,
    ) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        // Stale generation check before committing to slot (never overwrite active slot!).
        const active_gen = self.active_generation.load(.acquire);
        if (job.generation < active_gen) {
            temp_arena.deinit();
            return;
        }

        const new_bytes = img.byteSize();
        // If single image exceeds byte budget, reject cleanly rather than exceeding budget.
        if (new_bytes > self.byte_budget) {
            temp_arena.deinit();
            return;
        }

        const victim = self.chooseVictimSlot(job.dir_index);
        if (victim.occupied) {
            if (self.total_bytes >= victim.bytes_used) self.total_bytes -= victim.bytes_used else self.total_bytes = 0;
        }

        // Evict oldest non-current slots until we fit strictly within byte_budget.
        while (self.total_bytes + new_bytes > self.byte_budget) {
            var evicted_any = false;
            for (&self.slots) |*s| {
                if (s != victim and s.occupied and s.dir_index != self.current_dir_index) {
                    if (self.total_bytes >= s.bytes_used) self.total_bytes -= s.bytes_used else self.total_bytes = 0;
                    s.resetFreeAll();
                    evicted_any = true;
                    break;
                }
            }
            if (!evicted_any) break;
        }

        if (self.total_bytes + new_bytes > self.byte_budget) {
            temp_arena.deinit();
            return;
        }

        // Swap arena ownership in O(1) — zero pixel memcpy!
        victim.arena.deinit();
        victim.arena = temp_arena.*;
        victim.occupied = true;
        victim.dir_index = job.dir_index;
        victim.generation = job.generation;
        victim.bytes_used = new_bytes;
        victim.image = img;
        victim.meta = meta;
        victim.uploaded = false;
        victim.is_preview = img.is_preview;
        self.total_bytes += new_bytes;
        self.signalWake();
    }

    fn workerMain(self: *RingCache) void {
        while (true) {
            self.mutex.lockUncancelable(self.io);
            while (self.queue.items.len == 0 and !self.shutdown.load(.acquire)) {
                self.cond.waitUncancelable(self.io, &self.mutex);
            }
            if (self.shutdown.load(.acquire)) {
                self.mutex.unlock(self.io);
                return;
            }
            const job = self.queue.orderedRemove(0);
            self.mutex.unlock(self.io);
            defer self.backing.free(@constCast(job.path));

            // Drop stale generation before doing any I/O.
            if (job.generation < self.active_generation.load(.acquire)) continue;

            if (self.custom_decode_fn) |fn_ptr| {
                var arena = std.heap.ArenaAllocator.init(self.backing);
                if (fn_ptr(self.custom_decode_ctx, arena.allocator(), job)) |res| {
                    if (job.generation < self.active_generation.load(.acquire)) {
                        arena.deinit();
                        continue;
                    }
                    self.commitResult(job, &arena, res.image, res.meta);
                } else {
                    arena.deinit();
                }
                continue;
            }

            const file = std.Io.Dir.cwd().openFile(self.io, job.path, .{ .mode = .read_only }) catch continue;
            const st = file.stat(self.io) catch {
                file.close(self.io);
                continue;
            };
            const file_bytes = self.backing.alloc(u8, @intCast(st.size)) catch {
                file.close(self.io);
                continue;
            };
            defer self.backing.free(file_bytes);

            const got = file.readPositionalAll(self.io, file_bytes, 0) catch {
                file.close(self.io);
                continue;
            };
            file.close(self.io);
            const data = file_bytes[0..got];

            if (job.generation < self.active_generation.load(.acquire)) continue;

            var meta: metadata.MetadataReport = .{};
            metadata.parseInto(&meta, data, .{ .path = job.path, .file_size = st.size });

            const scale = if (job.kind == .decode_preview)
                decoder.choosePreviewScale(meta.width, meta.height, job.target_w, job.target_h)
            else
                decoder.ScaleFactor{ .num = 1, .den = 1 };

            var arena = std.heap.ArenaAllocator.init(self.backing);
            const img = decoder.decodeRgba(arena.allocator(), data, scale, job.kind == .decode_preview) catch {
                arena.deinit();
                continue;
            };

            if (job.generation < self.active_generation.load(.acquire)) {
                arena.deinit();
                continue;
            }
            self.commitResult(job, &arena, img, meta);
        }
    }
};
