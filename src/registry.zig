const std = @import("std");
const toml = @import("toml.zig");
const semver = @import("semver.zig");
const util = @import("util.zig");
const cli = @import("cli.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Artifact = struct {
    url: []const u8,
    sha256: []const u8,
    strip: u32 = 0,
    bins: []const []const u8 = &.{},
};

pub const VersionEntry = struct {
    git: ?[]const u8 = null,
    rev: ?[]const u8 = null,
    url: ?[]const u8 = null,
    sha256: ?[]const u8 = null,
    strip: u32 = 0,
    bins: []const []const u8 = &.{},
    deps: []const []const u8 = &.{},
    platforms: std.StringArrayHashMapUnmanaged(Artifact) = .empty,
};

pub const Package = struct {
    name: []const u8,
    description: ?[]const u8 = null,
    versions: std.StringArrayHashMapUnmanaged(VersionEntry) = .empty,
};

pub const Registry = struct {
    packages: std.StringArrayHashMapUnmanaged(Package) = .empty,
    platform: []const u8 = "",

    pub fn find(self: *const Registry, name: []const u8) ?*const Package {
        return self.packages.getPtr(name);
    }
};

pub const Best = struct {
    version: []const u8,
    entry: *const VersionEntry,
};

pub fn bestVersion(pkg: *const Package, constraint: []const u8) ?Best {
    // Exact match wins when present.
    if (pkg.versions.getPtr(constraint)) |entry| {
        return .{ .version = pkg.versions.getKey(constraint).?, .entry = entry };
    }
    var best: ?Best = null;
    var best_ver: ?semver.Version = null;
    var it = pkg.versions.iterator();
    while (it.next()) |e| {
        const ver = e.key_ptr.*;
        if (!semver.satisfies(ver, constraint)) continue;
        const sv = semver.parseVersion(ver);
        if (best == null) {
            best = .{ .version = ver, .entry = e.value_ptr };
            best_ver = sv;
            continue;
        }
        if (sv != null and best_ver != null) {
            if (sv.?.order(best_ver.?) == .gt) {
                best = .{ .version = ver, .entry = e.value_ptr };
                best_ver = sv;
            }
        } else if (sv != null and best_ver == null) {
            best = .{ .version = ver, .entry = e.value_ptr };
            best_ver = sv;
        }
    }
    return best;
}

pub fn artifactFor(entry: *const VersionEntry, platform: []const u8) ?Artifact {
    if (entry.platforms.get(platform)) |a| return a;
    if (entry.url) |url| {
        return .{
            .url = url,
            .sha256 = entry.sha256 orelse return null,
            .strip = entry.strip,
            .bins = entry.bins,
        };
    }
    return null;
}

pub fn parseIndex(arena: Allocator, text: []const u8, platform: []const u8, diag: *[]const u8) !Registry {
    var d: []const u8 = "";
    const doc = toml.parseWithDiag(arena, text, &d) catch |err| {
        diag.* = if (d.len > 0) d else "invalid TOML in registry index";
        return err;
    };
    var reg = Registry{ .platform = platform };
    const packages_table = toml.getTable(&doc, "packages") orelse return reg;
    var pit = packages_table.iterator();
    while (pit.next()) |pentry| {
        const pname = pentry.key_ptr.*;
        const ptbl = switch (pentry.value_ptr.*) {
            .table => |*t| t,
            else => {
                diag.* = "registry package must be a table";
                return error.InvalidRegistry;
            },
        };
        var pkg = Package{ .name = pname, .description = toml.getString(ptbl, "description") };
        if (toml.getTable(ptbl, "versions")) |vtbl| {
            var vit = vtbl.iterator();
            while (vit.next()) |ventry| {
                const ver_str = ventry.key_ptr.*;
                const vt = switch (ventry.value_ptr.*) {
                    .table => |*t| t,
                    else => {
                        diag.* = "registry version must be a table";
                        return error.InvalidRegistry;
                    },
                };
                var e = VersionEntry{
                    .git = toml.getString(vt, "git"),
                    .rev = toml.getString(vt, "rev"),
                    .url = toml.getString(vt, "url"),
                    .sha256 = toml.getString(vt, "sha256"),
                    .strip = if (toml.getInt(vt, "strip")) |n| @intCast(n) else 0,
                    .bins = (try toml.getStringArray(arena, vt, "bins")) orelse &.{},
                    .deps = (try toml.getStringArray(arena, vt, "deps")) orelse &.{},
                };
                if (toml.getTable(vt, "platforms")) |ptbls| {
                    var plit = ptbls.iterator();
                    while (plit.next()) |pl_entry| {
                        const pl_name = pl_entry.key_ptr.*;
                        const plt = switch (pl_entry.value_ptr.*) {
                            .table => |*t| t,
                            else => continue,
                        };
                        const url = toml.getString(plt, "url") orelse continue;
                        const sha = toml.getString(plt, "sha256") orelse {
                            diag.* = try std.fmt.allocPrint(arena, "platform artifact '{s}/{s}/{s}' is missing sha256", .{ pname, ver_str, pl_name });
                            return error.InvalidRegistry;
                        };
                        const art = Artifact{
                            .url = url,
                            .sha256 = sha,
                            .strip = if (toml.getInt(plt, "strip")) |n| @intCast(n) else 0,
                            .bins = (try toml.getStringArray(arena, plt, "bins")) orelse e.bins,
                        };
                        try e.platforms.put(arena, pl_name, art);
                    }
                }
                try pkg.versions.put(arena, ver_str, e);
            }
        }
        try reg.packages.put(arena, pname, pkg);
    }
    return reg;
}

pub fn isHttpUrl(url: []const u8) bool {
    return std.mem.startsWith(u8, url, "http://") or std.mem.startsWith(u8, url, "https://");
}

fn resolveDirIndex(arena: Allocator, io: Io, dir: []const u8) ![]const u8 {
    const candidates = [_][]const u8{
        "registry/index.toml",
        "index.toml",
        "public/registry/index.toml",
        "bones-pkg/registry/index.toml",
        "bones-pkg/index.toml",
    };
    for (candidates) |rel| {
        const p = try util.join(arena, &.{ dir, rel });
        if (util.exists(io, p)) return p;
    }
    return util.join(arena, &.{ dir, "index.toml" });
}

/// Returns a path to the registry index file.
///
/// `url` may be:
/// - an HTTP(S) URL to an `index.toml` file (cached under `~/.bones/registry/`),
/// - a local directory containing `index.toml` (or `registry/index.toml`),
/// - a local `index.toml` file path.
pub fn ensure(io: Io, gpa: Allocator, arena: Allocator, home: []const u8, url: []const u8, update: bool, ui: *const cli.Ui) ![]const u8 {
    if (!isHttpUrl(url)) {
        if (util.isDir(io, url)) return resolveDirIndex(arena, io, url);
        return url;
    }

    const cache_dir = try util.join(arena, &.{ home, "registry" });
    const cache_path = try util.join(arena, &.{ cache_dir, "index.toml" });
    const have_cache = util.exists(io, cache_path);
    if (have_cache and !update) return cache_path;

    try util.mkdirp(io, cache_dir);
    const tmp = try util.tempPath(arena, io, cache_dir, "index");

    try ui.step("fetching registry {s}", .{url});
    util.download(io, gpa, url, tmp) catch |err| {
        Io.Dir.cwd().deleteFile(io, tmp) catch {};
        if (have_cache) {
            try ui.warn("registry fetch failed ({s}), using cached copy", .{@errorName(err)});
            return cache_path;
        }
        switch (err) {
            error.HttpStatus => try ui.errorMsg("registry fetch failed for {s} (non-2xx HTTP status)", .{url}),
            else => try ui.errorMsg("registry fetch failed for {s}: {s}", .{ url, @errorName(err) }),
        }
        return error.Reported;
    };

    const text = util.readFile(arena, io, tmp) catch |err| {
        Io.Dir.cwd().deleteFile(io, tmp) catch {};
        if (have_cache) {
            try ui.warn("cannot read fetched registry ({s}), using cached copy", .{@errorName(err)});
            return cache_path;
        }
        try ui.errorMsg("cannot read fetched registry: {s}", .{@errorName(err)});
        return error.Reported;
    };
    var diag: []const u8 = "";
    _ = parseIndex(arena, text, "", &diag) catch {
        Io.Dir.cwd().deleteFile(io, tmp) catch {};
        if (have_cache) {
            try ui.warn("fetched registry index is invalid ({s}), using cached copy", .{diag});
            return cache_path;
        }
        try ui.errorMsg("invalid registry index: {s}", .{diag});
        return error.Reported;
    };

    const cwd = Io.Dir.cwd();
    cwd.rename(tmp, cwd, cache_path, io) catch |err| {
        cwd.deleteFile(io, tmp) catch {};
        if (have_cache) {
            try ui.warn("cannot update registry cache ({s}), using cached copy", .{@errorName(err)});
            return cache_path;
        }
        try ui.errorMsg("cannot write registry cache: {s}", .{@errorName(err)});
        return error.Reported;
    };
    return cache_path;
}

pub fn load(arena: Allocator, io: Io, target: []const u8, platform: []const u8, ui: *const cli.Ui) !Registry {
    const path = if (util.isDir(io, target)) try resolveDirIndex(arena, io, target) else target;
    const text = util.readFile(arena, io, path) catch |err| {
        try ui.errorMsg("cannot read registry index ({s}): {s}", .{ path, @errorName(err) });
        return error.Reported;
    };
    var diag: []const u8 = "";
    const reg = parseIndex(arena, text, platform, &diag) catch {
        try ui.errorMsg("invalid registry index: {s}", .{diag});
        return error.Reported;
    };
    return reg;
}

pub fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

test "parse registry index" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text =
        \\[packages.zig]
        \\description = "Zig toolchain"
        \\
        \\[packages.zig.versions."0.17.1"]
        \\deps = []
        \\
        \\[packages.zig.versions."0.17.1".platforms.linux-x86_64]
        \\url = "https://example.com/zig.tar.xz"
        \\sha256 = "abcd"
        \\strip = 1
        \\bins = ["zig"]
        \\
        \\[packages.bones_rhi]
        \\description = "2D RHI"
        \\
        \\[packages.bones_rhi.versions."0.1.0"]
        \\git = "https://example.com/bones_rhi"
        \\rev = "v0.1.0"
        \\deps = ["zig@^0.17.0"]
    ;
    var diag: []const u8 = "";
    const reg = try parseIndex(arena, text, "linux-x86_64", &diag);
    const zig = reg.find("zig").?;
    const best = bestVersion(zig, "^0.17.0").?;
    const art = artifactFor(best.entry, "linux-x86_64").?;
    try std.testing.expectEqualStrings("https://example.com/zig.tar.xz", art.url);
    try std.testing.expectEqual(@as(u32, 1), art.strip);
    try std.testing.expectEqualStrings("zig", art.bins[0]);
    const rhi = reg.find("bones_rhi").?;
    const b2 = bestVersion(rhi, "0.1.0").?;
    try std.testing.expectEqualStrings("v0.1.0", b2.entry.rev.?);
    try std.testing.expectEqualStrings("zig@^0.17.0", b2.entry.deps[0]);
}

test "registry URL kinds" {
    try std.testing.expect(isHttpUrl("https://bundo-technologies.github.io/registry/index.toml"));
    try std.testing.expect(isHttpUrl("http://127.0.0.1:8765/index.toml"));
    try std.testing.expect(!isHttpUrl("/tmp/registry"));
    try std.testing.expect(!isHttpUrl("registry/index.toml"));
}
