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
