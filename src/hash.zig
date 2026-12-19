const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const Sha256 = std.crypto.hash.sha2.Sha256;

pub fn sha256Bytes(data: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    Sha256.hash(data, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

pub fn sha256File(io: Io, gpa: Allocator, path: []const u8) ![64]u8 {
    _ = gpa;
    var file = try Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var hasher = Sha256.init(.{});
    var buf: [64 * 1024]u8 = undefined;
    while (true) {
        const n = file.readStreaming(io, &.{&buf}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (n == 0) break;
        hasher.update(buf[0..n]);
    }
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

const Entry = struct {
    path: []const u8,
    kind: Io.File.Kind,
};

/// Deterministic hash of a directory tree: sorted relative paths plus contents.
pub fn hashTree(arena: Allocator, io: Io, gpa: Allocator, dir_path: []const u8) ![64]u8 {
    var d = try Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
    defer d.close(io);
    var walker = try d.walk(arena);
    defer walker.deinit();

    var entries: std.ArrayList(Entry) = .empty;
    while (try walker.next(io)) |e| {
        if (std.mem.eql(u8, e.path, ".git")) continue;
        if (std.mem.startsWith(u8, e.path, ".git/")) continue;
        try entries.append(arena, .{ .path = try arena.dupe(u8, e.path), .kind = e.kind });
    }
    const slice = try entries.toOwnedSlice(arena);
    std.mem.sort(Entry, slice, {}, struct {
        fn less(_: void, a: Entry, b: Entry) bool {
            return std.mem.lessThan(u8, a.path, b.path);
        }
    }.less);

    var hasher = Sha256.init(.{});
    for (slice) |e| {
        switch (e.kind) {
            .directory => {
                hasher.update("D");
                hasher.update(e.path);
                hasher.update(&.{0});
            },
            .file => {
                hasher.update("F");
                hasher.update(e.path);
                hasher.update(&.{0});
                const data = try d.readFileAlloc(io, e.path, gpa, .unlimited);
                defer gpa.free(data);
                hasher.update(data);
                hasher.update(&.{0});
            },
            .sym_link => {
                var lbuf: [4096]u8 = undefined;
                const n = d.readLink(io, e.path, &lbuf) catch 0;
                hasher.update("L");
                hasher.update(e.path);
                hasher.update(&.{0});
                hasher.update(lbuf[0..n]);
                hasher.update(&.{0});
            },
            else => {},
        }
    }
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

test "sha256 of bytes" {
    const h = sha256Bytes("hello");
    try std.testing.expectEqualStrings("2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824", &h);
}
