const std = @import("std");
const toml = @import("toml.zig");
const Allocator = std.mem.Allocator;

pub const SourceKind = enum { url, git };

pub const LockedPackage = struct {
    name: []const u8,
    version: []const u8,
    source: SourceKind,
    url: []const u8,
    rev: ?[]const u8 = null,
    sha256: []const u8,
    strip: u32 = 0,
    bins: []const []const u8 = &.{},
    deps: []const []const u8 = &.{},
};

pub const Lockfile = struct {
    version: u32 = 1,
    packages: []LockedPackage = &.{},
};

pub fn parse(arena: Allocator, text: []const u8, diag: *[]const u8) !Lockfile {
    var d: []const u8 = "";
    const doc = toml.parseWithDiag(arena, text, &d) catch |err| {
        diag.* = if (d.len > 0) d else "invalid TOML in lockfile";
        return err;
    };
    var lock = Lockfile{};
    if (toml.getInt(&doc, "version")) |v| lock.version = @intCast(v);
    const packages_table = toml.getTable(&doc, "packages") orelse return lock;
    var list: std.ArrayList(LockedPackage) = .empty;
    var it = packages_table.iterator();
    while (it.next()) |entry| {
        const name = entry.key_ptr.*;
        const t = switch (entry.value_ptr.*) {
            .table => |*tbl| tbl,
            else => {
                diag.* = "lockfile package entry must be a table";
                return error.InvalidLockfile;
            },
        };
        const source_s = toml.getString(t, "source") orelse "url";
        const source: SourceKind = if (std.mem.eql(u8, source_s, "git")) .git else .url;
        const pkg = LockedPackage{
            .name = name,
            .version = toml.getString(t, "version") orelse "",
            .source = source,
            .url = toml.getString(t, "url") orelse {
                diag.* = "lockfile package missing 'url'";
                return error.InvalidLockfile;
            },
            .rev = toml.getString(t, "rev"),
            .sha256 = toml.getString(t, "sha256") orelse {
                diag.* = "lockfile package missing 'sha256'";
                return error.InvalidLockfile;
            },
            .strip = if (toml.getInt(t, "strip")) |n| @intCast(n) else 0,
            .bins = (try toml.getStringArray(arena, t, "bins")) orelse &.{},
            .deps = (try toml.getStringArray(arena, t, "deps")) orelse &.{},
        };
        if (pkg.source == .git and pkg.rev == null) {
            diag.* = "git lockfile package missing 'rev'";
            return error.InvalidLockfile;
        }
        try list.append(arena, pkg);
    }
    const arr = try list.toOwnedSlice(arena);
    std.mem.sort(LockedPackage, arr, {}, struct {
        fn less(_: void, a: LockedPackage, b: LockedPackage) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.less);
    lock.packages = arr;
    return lock;
}

pub fn render(arena: Allocator, lock: Lockfile) ![]u8 {
    var aw = std.Io.Writer.Allocating.init(arena);
    errdefer aw.deinit();
    const w = &aw.writer;
    try w.print("version = {d}\n", .{lock.version});
    for (lock.packages) |pkg| {
        try w.writeAll("\n[packages.");
        try w.writeAll(try toml.formatKey(arena, pkg.name));
        try w.writeAll("]\n");
        try w.writeAll("version = ");
        try w.writeAll(try toml.stringify(arena, pkg.version));
        try w.writeAll("\nsource = ");
        try w.writeAll(try toml.stringify(arena, @tagName(pkg.source)));
        try w.writeAll("\nurl = ");
        try w.writeAll(try toml.stringify(arena, pkg.url));
        if (pkg.rev) |rev| {
            try w.writeAll("\nrev = ");
            try w.writeAll(try toml.stringify(arena, rev));
        }
        try w.writeAll("\nsha256 = ");
        try w.writeAll(try toml.stringify(arena, pkg.sha256));
        if (pkg.strip != 0) {
            try w.print("\nstrip = {d}", .{pkg.strip});
        }
        try w.writeAll("\nbins = ");
        try writeStringArray(arena, w, pkg.bins);
        try w.writeAll("\ndeps = ");
        try writeStringArray(arena, w, pkg.deps);
        try w.writeAll("\n");
    }
    return aw.toOwnedSlice();
}

fn writeStringArray(arena: Allocator, w: anytype, items: []const []const u8) !void {
    try w.writeAll("[");
    for (items, 0..) |item, i| {
        if (i != 0) try w.writeAll(", ");
        try w.writeAll(try toml.stringify(arena, item));
    }
    try w.writeAll("]");
}

pub fn find(lock: *const Lockfile, name: []const u8) ?*const LockedPackage {
    for (lock.packages) |*pkg| {
        if (std.mem.eql(u8, pkg.name, name)) return pkg;
    }
    return null;
}

test "lockfile roundtrip" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var lock = Lockfile{};
    const pkgs = try arena.alloc(LockedPackage, 2);
    pkgs[0] = .{
        .name = "zig",
        .version = "0.17.1",
        .source = .url,
        .url = "https://example.com/zig.tar.xz",
        .sha256 = "abcd",
        .strip = 1,
        .bins = try arena.dupe([]const u8, &.{"zig"}),
    };
    pkgs[1] = .{
        .name = "nim",
        .version = "2.4.2",
        .source = .git,
        .url = "https://example.com/nim",
        .rev = "deadbeef",
        .sha256 = "1234",
        .deps = try arena.dupe([]const u8, &.{"zig"}),
    };
    lock.packages = pkgs;
    const text = try render(arena, lock);
    var diag: []const u8 = "";
    const parsed = try parse(arena, text, &diag);
    try std.testing.expectEqual(@as(usize, 2), parsed.packages.len);
    try std.testing.expectEqualStrings("nim", parsed.packages[0].name);
    try std.testing.expectEqual(SourceKind.git, parsed.packages[0].source);
    try std.testing.expectEqualStrings("zig", parsed.packages[1].bins[0]);
}
