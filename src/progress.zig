const std = @import("std");
const Io = std.Io;

const bar_width = 24;
const render_interval_ns: i96 = 100_000_000;

/// Wget-style progress bar drawn on stderr while a file is downloaded.
/// Renders only when `enabled` (interactive terminal); otherwise all methods
/// are no-ops.
pub const Bar = struct {
    io: Io,
    enabled: bool,
    label: []const u8,
    total: ?u64,
    done: u64 = 0,
    started_ns: i96,
    last_render_ns: i96 = 0,
    last_len: usize = 0,

    pub fn init(io: Io, enabled: bool, label: []const u8, total: ?u64) Bar {
        return .{
            .io = io,
            .enabled = enabled,
            .label = label,
            .total = total,
            .started_ns = Io.Clock.awake.now(io).nanoseconds,
        };
    }

    pub fn setTotal(self: *Bar, total: ?u64) void {
        self.total = total;
        self.started_ns = Io.Clock.awake.now(self.io).nanoseconds;
    }

    pub fn update(self: *Bar, n: usize) void {
        if (!self.enabled) return;
        self.done += n;
        const now = Io.Clock.awake.now(self.io).nanoseconds;
        if (self.last_render_ns == 0 or now - self.last_render_ns >= render_interval_ns) {
            self.render(now);
            self.last_render_ns = now;
        }
    }

    pub fn finish(self: *Bar) void {
        if (!self.enabled) return;
        self.render(Io.Clock.awake.now(self.io).nanoseconds);
        Io.File.stderr().writeStreamingAll(self.io, "\n") catch {};
    }

    pub fn abort(self: *Bar) void {
        if (!self.enabled or self.last_len == 0) return;
        var spaces: [256]u8 = undefined;
        const n = @min(self.last_len, spaces.len);
        @memset(spaces[0..n], ' ');
        Io.File.stderr().writeStreamingAll(self.io, "\r") catch {};
        Io.File.stderr().writeStreamingAll(self.io, spaces[0..n]) catch {};
        Io.File.stderr().writeStreamingAll(self.io, "\r") catch {};
        self.last_len = 0;
    }

    fn render(self: *Bar, now: i96) void {
        var buf: [256]u8 = undefined;
        const elapsed_ns: i96 = @max(@as(i96, 1), now - self.started_ns);
        const line = formatLine(&buf, self.label, self.done, self.total, elapsed_ns);
        Io.File.stderr().writeStreamingAll(self.io, "\r") catch {};
        Io.File.stderr().writeStreamingAll(self.io, line) catch {};
        if (self.last_len > line.len) {
            var pad: [256]u8 = undefined;
            const pad_n = @min(self.last_len - line.len, pad.len);
            @memset(pad[0..pad_n], ' ');
            Io.File.stderr().writeStreamingAll(self.io, pad[0..pad_n]) catch {};
        }
        self.last_len = line.len;
    }
};

/// Callback interface used by `util.download` to report progress without
/// depending on a concrete renderer.
pub const Tracker = struct {
    ctx: *anyopaque,
    start_fn: *const fn (ctx: *anyopaque, total: ?u64) void,
    update_fn: *const fn (ctx: *anyopaque, n: usize) void,
    finish_fn: *const fn (ctx: *anyopaque) void,
    abort_fn: *const fn (ctx: *anyopaque) void,

    pub fn start(self: *const Tracker, total: ?u64) void {
        self.start_fn(self.ctx, total);
    }
    pub fn update(self: *const Tracker, n: usize) void {
        self.update_fn(self.ctx, n);
    }
    pub fn finish(self: *const Tracker) void {
        self.finish_fn(self.ctx);
    }
    pub fn abort(self: *const Tracker) void {
        self.abort_fn(self.ctx);
    }
};

pub const BarTracker = struct {
    bar: *Bar,

    pub fn tracker(self: *BarTracker) Tracker {
        return .{
            .ctx = @ptrCast(self),
            .start_fn = start,
            .update_fn = update,
            .finish_fn = finish,
            .abort_fn = abort,
        };
    }

    fn start(ctx: *anyopaque, total: ?u64) void {
        const self: *BarTracker = @ptrCast(@alignCast(ctx));
        self.bar.setTotal(total);
    }
    fn update(ctx: *anyopaque, n: usize) void {
        const self: *BarTracker = @ptrCast(@alignCast(ctx));
        self.bar.update(n);
    }
    fn finish(ctx: *anyopaque) void {
        const self: *BarTracker = @ptrCast(@alignCast(ctx));
        self.bar.finish();
    }
    fn abort(ctx: *anyopaque) void {
        const self: *BarTracker = @ptrCast(@alignCast(ctx));
        self.bar.abort();
    }
};

/// Multi-line wget-style progress block for concurrent downloads.
/// Lines are redrawn in place on stderr while jobs run and removed as each
/// download finishes.
pub const Pool = struct {
    pub const max_slots = 16;

    io: Io,
    enabled: bool,
    mutex: Io.Mutex = .init,
    slots: [max_slots]Slot = @splat(.{}),
    next_order: u64 = 1,
    prev_lines: usize = 0,

    const Slot = struct {
        active: bool = false,
        label: []const u8 = "",
        total: ?u64 = null,
        done: u64 = 0,
        started_ns: i96 = 0,
        last_render_ns: i96 = 0,
        order: u64 = 0,
    };

    pub fn init(io: Io, enabled: bool) Pool {
        return .{ .io = io, .enabled = enabled };
    }

    pub fn acquire(self: *Pool, label: []const u8, total: ?u64) ?usize {
        if (!self.enabled) return null;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const now = Io.Clock.awake.now(self.io).nanoseconds;
        for (&self.slots, 0..) |*slot, idx| {
            if (slot.active) continue;
            slot.* = .{
                .active = true,
                .label = label,
                .total = total,
                .started_ns = now,
                .order = self.next_order,
            };
            self.next_order +%= 1;
            self.renderLocked();
            return idx;
        }
        return null;
    }

    pub fn update(self: *Pool, idx: usize, n: usize) void {
        if (!self.enabled) return;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (idx >= max_slots or !self.slots[idx].active) return;
        const slot = &self.slots[idx];
        slot.done += n;
        const now = Io.Clock.awake.now(self.io).nanoseconds;
        if (slot.last_render_ns == 0 or now - slot.last_render_ns >= render_interval_ns) {
            slot.last_render_ns = now;
            self.renderLocked();
        }
    }

    pub fn release(self: *Pool, idx: usize) void {
        if (!self.enabled) return;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (idx >= max_slots or !self.slots[idx].active) return;
        self.slots[idx].active = false;
        self.renderLocked();
    }

    pub fn clear(self: *Pool) void {
        if (!self.enabled) return;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (&self.slots) |*slot| slot.active = false;
        self.renderLocked();
    }

    fn renderLocked(self: *Pool) void {
        const stderr = Io.File.stderr();
        var active: [max_slots]*Slot = undefined;
        var n_active: usize = 0;
        for (&self.slots) |*slot| {
            if (slot.active) {
                active[n_active] = slot;
                n_active += 1;
            }
        }
        std.mem.sort(*Slot, active[0..n_active], {}, struct {
            fn less(_: void, a: *Slot, b: *Slot) bool {
                return a.order < b.order;
            }
        }.less);

        var tmp: [32]u8 = undefined;
        if (self.prev_lines > 0) {
            const up = std.fmt.bufPrint(&tmp, "\x1b[{d}A", .{self.prev_lines}) catch "";
            stderr.writeStreamingAll(self.io, up) catch {};
        }
        const now = Io.Clock.awake.now(self.io).nanoseconds;
        for (active[0..n_active]) |slot| {
            var line_buf: [256]u8 = undefined;
            const elapsed_ns: i96 = @max(@as(i96, 1), now - slot.started_ns);
            const line = formatLine(&line_buf, slot.label, slot.done, slot.total, elapsed_ns);
            stderr.writeStreamingAll(self.io, "\r\x1b[2K") catch {};
            stderr.writeStreamingAll(self.io, line) catch {};
            stderr.writeStreamingAll(self.io, "\n") catch {};
        }
        if (self.prev_lines > n_active) {
            const extra = self.prev_lines - n_active;
            for (0..extra) |_| stderr.writeStreamingAll(self.io, "\r\x1b[2K\n") catch {};
            const up = std.fmt.bufPrint(&tmp, "\x1b[{d}A", .{extra}) catch "";
            stderr.writeStreamingAll(self.io, up) catch {};
        }
        self.prev_lines = n_active;
    }
};

pub const PoolTracker = struct {
    pool: *Pool,
    label: []const u8,
    slot: ?usize = null,

    pub fn tracker(self: *PoolTracker) Tracker {
        return .{
            .ctx = @ptrCast(self),
            .start_fn = start,
            .update_fn = update,
            .finish_fn = finish,
            .abort_fn = abort,
        };
    }

    fn start(ctx: *anyopaque, total: ?u64) void {
        const self: *PoolTracker = @ptrCast(@alignCast(ctx));
        if (self.slot == null) self.slot = self.pool.acquire(self.label, total);
    }
    fn update(ctx: *anyopaque, n: usize) void {
        const self: *PoolTracker = @ptrCast(@alignCast(ctx));
        if (self.slot) |slot| self.pool.update(slot, n);
    }
    fn finish(ctx: *anyopaque) void {
        const self: *PoolTracker = @ptrCast(@alignCast(ctx));
        if (self.slot) |slot| {
            self.pool.release(slot);
            self.slot = null;
        }
    }
    fn abort(ctx: *anyopaque) void {
        finish(ctx);
    }
};

/// Formats a single progress line without the leading carriage return.
pub fn formatLine(buf: []u8, label: []const u8, done: u64, total: ?u64, elapsed_ns: i96) []const u8 {
    const elapsed_s = @as(f64, @floatFromInt(elapsed_ns)) / 1_000_000_000.0;
    const speed = @as(f64, @floatFromInt(done)) / @max(elapsed_s, 0.001);
    var done_buf: [24]u8 = undefined;
    var speed_buf: [24]u8 = undefined;
    const done_s = fmtSize(&done_buf, done);
    const speed_s = fmtSize(&speed_buf, @intFromFloat(@max(speed, 1.0)));

    if (total) |t| {
        if (t > 0) {
            const pct: u64 = @min(100, (done * 100) / t);
            var bar: [bar_width]u8 = undefined;
            @memset(&bar, ' ');
            const filled: usize = @intCast((pct * bar_width) / 100);
            if (filled > 0) {
                @memset(bar[0 .. filled - 1], '=');
                bar[filled - 1] = '>';
            }
            var total_buf: [24]u8 = undefined;
            const total_s = fmtSize(&total_buf, t);
            return std.fmt.bufPrint(buf, "{s}: {d}% [{s}] {s} / {s} ({s}/s)", .{
                label, pct, &bar, done_s, total_s, speed_s,
            }) catch buf[0..0];
        }
    }
    return std.fmt.bufPrint(buf, "{s}: {s} ({s}/s)", .{ label, done_s, speed_s }) catch buf[0..0];
}

fn fmtSize(buf: []u8, bytes: u64) []const u8 {
    if (bytes < 1024) return std.fmt.bufPrint(buf, "{d}B", .{bytes}) catch "";
    const units = [_]u8{ 'B', 'K', 'M', 'G', 'T' };
    var idx: usize = 0;
    var unit: u64 = 1;
    while (idx + 1 < units.len and bytes / unit >= 1024) : (idx += 1) unit *= 1024;
    const whole = bytes / unit;
    const tenth = ((bytes % unit) * 10) / unit;
    return std.fmt.bufPrint(buf, "{d}.{d}{c}", .{ whole, tenth, units[idx] }) catch "";
}

test "wget-style progress line" {
    var buf: [256]u8 = undefined;
    const line = formatLine(&buf, "zig 0.17.1", 50, 100, 1_000_000_000);
    try std.testing.expect(std.mem.startsWith(u8, line, "zig 0.17.1: 50% ["));
    try std.testing.expect(std.mem.indexOf(u8, line, " / 100B (50B/s)") != null);
    try std.testing.expect(std.mem.indexOf(u8, line, "==>") != null);

    const done_line = formatLine(&buf, "zig 0.17.1", 100, 100, 1_000_000_000);
    try std.testing.expect(std.mem.startsWith(u8, done_line, "zig 0.17.1: 100% ["));

    const unknown = formatLine(&buf, "pkg", 2048, null, 1_000_000_000);
    try std.testing.expect(std.mem.indexOf(u8, unknown, "pkg: 2.0K (2.0K/s)") != null);
}
