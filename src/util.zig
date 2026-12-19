const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const progress = @import("progress.zig");

pub const DEFAULT_REGISTRY = "https://bundo-technologies.github.io/registry/index.toml";

pub fn platformString(arena: Allocator) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s}-{s}", .{
        @tagName(builtin.os.tag),
        @tagName(builtin.cpu.arch),
    });
}

pub fn dataDir(arena: Allocator, environ: *const std.process.Environ.Map) ![]const u8 {
    if (environ.get("BONES_DATA_HOME")) |custom| {
        if (custom.len > 0) return custom;
    }
    if (environ.get("XDG_DATA_HOME")) |xdg| {
        if (xdg.len > 0) return try std.fs.path.join(arena, &.{ xdg, "bones-pkg" });
    }
    if (environ.get("HOME")) |h| {
        if (h.len > 0) return try std.fs.path.join(arena, &.{ h, ".local", "share", "bones-pkg" });
    }
    if (environ.get("USERPROFILE")) |h| {
        if (h.len > 0) return try std.fs.path.join(arena, &.{ h, ".local", "share", "bones-pkg" });
    }
    return error.DataDirNotFound;
}

pub fn cacheDir(arena: Allocator, environ: *const std.process.Environ.Map) ![]const u8 {
    if (environ.get("BONES_CACHE_HOME")) |custom| {
        if (custom.len > 0) return custom;
    }
    if (environ.get("XDG_CACHE_HOME")) |xdg| {
        if (xdg.len > 0) return try std.fs.path.join(arena, &.{ xdg, "bones-pkg" });
    }
    if (environ.get("HOME")) |h| {
        if (h.len > 0) return try std.fs.path.join(arena, &.{ h, ".cache", "bones-pkg" });
    }
    if (environ.get("USERPROFILE")) |h| {
        if (h.len > 0) return try std.fs.path.join(arena, &.{ h, ".cache", "bones-pkg" });
    }
    return error.CacheDirNotFound;
}

pub fn registryUrl(arena: Allocator, environ: *const std.process.Environ.Map) ![]const u8 {
    _ = arena;
    if (environ.get("BONES_REGISTRY_URL")) |u| {
        if (u.len > 0) return u;
    }
    return DEFAULT_REGISTRY;
}

pub fn join(arena: Allocator, parts: []const []const u8) ![]const u8 {
    return std.fs.path.join(arena, parts);
}

pub fn exists(io: Io, path: []const u8) bool {
    Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

pub fn isDir(io: Io, path: []const u8) bool {
    const st = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return st.kind == .directory;
}

pub fn mkdirp(io: Io, path: []const u8) !void {
    try Io.Dir.cwd().createDirPath(io, path);
}

pub fn removeTree(io: Io, path: []const u8) void {
    Io.Dir.cwd().deleteTree(io, path) catch {};
}

pub fn readFile(arena: Allocator, io: Io, path: []const u8) ![]u8 {
    return Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited);
}

var temp_counter = std.atomic.Value(u32).init(0);

pub fn tempPath(arena: Allocator, io: Io, home: []const u8, prefix: []const u8) ![]const u8 {
    const seq = temp_counter.fetchAdd(1, .monotonic);
    const now = Io.Clock.awake.now(io).nanoseconds;
    return std.fmt.allocPrint(arena, "{s}/{s}-{d}-{d}", .{ home, prefix, now, seq });
}

pub fn runCapture(io: Io, gpa: Allocator, argv: []const []const u8, cwd: ?[]const u8) !std.process.RunResult {
    return std.process.run(gpa, io, .{
        .argv = argv,
        .cwd = if (cwd) |p| .{ .path = p } else .inherit,
        .stdout_limit = .unlimited,
        .stderr_limit = .unlimited,
    });
}

pub fn download(io: Io, gpa: Allocator, url: []const u8, dest_path: []const u8, tracker: ?*const progress.Tracker) !void {
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();

    var file = try Io.Dir.cwd().createFile(io, dest_path, .{ .truncate = true });
    defer file.close(io);

    const uri = try std.Uri.parse(url);
    var req = try client.request(.GET, uri, .{
        .headers = .{ .accept_encoding = .{ .override = "identity" } },
    });
    defer req.deinit();
    try req.sendBodiless();

    var redirect_buf: [8 * 1024]u8 = undefined;
    var response = try req.receiveHead(&redirect_buf);
    const code = @intFromEnum(response.head.status);
    if (code < 200 or code >= 300) {
        Io.Dir.cwd().deleteFile(io, dest_path) catch {};
        return error.HttpStatus;
    }

    const total = response.head.content_length;
    var transfer_buf: [64]u8 = undefined;
    const reader = response.reader(&transfer_buf);
    if (tracker) |tr| tr.start(total);

    var chunk: [64 * 1024]u8 = undefined;
    while (true) {
        const n = reader.readSliceShort(&chunk) catch |err| {
            if (tracker) |tr| tr.abort();
            return err;
        };
        if (n == 0) break;
        file.writeStreamingAll(io, chunk[0..n]) catch |err| {
            if (tracker) |tr| tr.abort();
            return err;
        };
        if (tracker) |tr| tr.update(n);
    }
    if (tracker) |tr| tr.finish();
}

/// Moves the contents of `src_dir` into `dst_dir`, optionally stripping the
/// first `strip` path components. Used for zip extraction where the stdlib
/// has no strip support.
pub fn copyTreeStrip(arena: Allocator, io: Io, src_dir: []const u8, dst_dir: []const u8, strip: u32) !void {
    var d = try Io.Dir.cwd().openDir(io, src_dir, .{ .iterate = true });
    defer d.close(io);
    var walker = try d.walk(arena);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        var comps = std.mem.splitScalar(u8, entry.path, '/');
        var skipped: u32 = 0;
        while (skipped < strip) : (skipped += 1) {
            if (comps.next() == null) break;
        }
        var rel_buf: std.ArrayList(u8) = .empty;
        while (comps.next()) |c| {
            if (rel_buf.items.len > 0) try rel_buf.append(arena, '/');
            try rel_buf.appendSlice(arena, c);
        }
        if (rel_buf.items.len == 0) continue;
        const rel = rel_buf.items;
        const dst = try std.fs.path.join(arena, &.{ dst_dir, rel });
        switch (entry.kind) {
            .directory => try Io.Dir.cwd().createDirPath(io, dst),
            .file => {
                if (std.fs.path.dirname(dst)) |parent| try Io.Dir.cwd().createDirPath(io, parent);
                const src = try std.fs.path.join(arena, &.{ src_dir, entry.path });
                try Io.Dir.cwd().copyFile(src, Io.Dir.cwd(), dst, io, .{ .make_path = true, .replace = true });
            },
            .sym_link => {
                var lbuf: [4096]u8 = undefined;
                const n = try d.readLink(io, entry.path, &lbuf);
                if (std.fs.path.dirname(dst)) |parent| try Io.Dir.cwd().createDirPath(io, parent);
                Io.Dir.cwd().symLink(io, lbuf[0..n], dst, .{}) catch {};
            },
            else => {},
        }
    }
}
