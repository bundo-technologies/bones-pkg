const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const manifest_mod = @import("manifest.zig");
const lock_mod = @import("lockfile.zig");
const registry_mod = @import("registry.zig");
const store_mod = @import("store.zig");
const semver = @import("semver.zig");
const util = @import("util.zig");
const cli = @import("cli.zig");

pub const Context = struct {
    arena: Allocator,
    io: Io,
    gpa: Allocator,
    data_dir: []const u8,
    cache_dir: []const u8,
    registry_url: []const u8,
    manifest_path: []const u8,
    lock_path: []const u8,
    bones_dir: []const u8,
    ui: *const cli.Ui,
    platform: []const u8,
    environ_path: ?[]const u8 = null,
};

pub const LoadedProject = struct {
    manifest: manifest_mod.Manifest,
};

pub fn loadManifest(ctx: *const Context) !manifest_mod.Manifest {
    const text = util.readFile(ctx.arena, ctx.io, ctx.manifest_path) catch |err| {
        if (err == error.FileNotFound) {
            try ctx.ui.errorMsg("no bones.toml found here — run `bones-pkg init` first", .{});
        } else {
            try ctx.ui.errorMsg("cannot read {s}: {s}", .{ ctx.manifest_path, @errorName(err) });
        }
        return error.Reported;
    };
    var diag: []const u8 = "";
    const m = manifest_mod.parse(ctx.arena, text, &diag) catch |err| {
        if (err != error.OutOfMemory) try ctx.ui.errorMsg("invalid bones.toml: {s}", .{diag});
        return error.Reported;
    };
    return m;
}

pub fn loadLock(ctx: *const Context) ?lock_mod.Lockfile {
    const text = util.readFile(ctx.arena, ctx.io, ctx.lock_path) catch return null;
    var diag: []const u8 = "";
    const lock = lock_mod.parse(ctx.arena, text, &diag) catch {
        ctx.ui.warn("ignoring invalid bones.lock: {s}", .{diag}) catch {};
        return null;
    };
    return lock;
}

fn parseDepString(arena: Allocator, raw: []const u8) !struct { name: []const u8, constraint: []const u8 } {
    if (std.mem.indexOfScalar(u8, raw, '@')) |idx| {
        return .{
            .name = try arena.dupe(u8, raw[0..idx]),
            .constraint = try arena.dupe(u8, raw[idx + 1 ..]),
        };
    }
    return .{ .name = try arena.dupe(u8, raw), .constraint = "*" };
}

fn lockedMatches(entry: *const lock_mod.LockedPackage, spec: manifest_mod.Spec) bool {
    return switch (spec) {
        .registry => |constraint| semver.satisfies(entry.version, constraint),
        .git => |g| blk: {
            if (entry.source != .git) break :blk false;
            if (!std.mem.eql(u8, entry.url, g.url)) break :blk false;
            if (g.rev) |rev| {
                break :blk std.mem.eql(u8, rev, entry.version) or std.mem.eql(u8, rev, entry.rev orelse "");
            }
            break :blk true;
        },
        .url => |u| entry.source == .url and std.mem.eql(u8, entry.url, u.url) and std.ascii.eqlIgnoreCase(entry.sha256, u.sha256),
    };
}

fn specCompatible(entry: *const lock_mod.LockedPackage, spec: manifest_mod.Spec) bool {
    return switch (spec) {
        .registry => |constraint| semver.satisfies(entry.version, constraint),
        .git => |g| entry.source == .git and std.mem.eql(u8, entry.url, g.url),
        .url => |u| entry.source == .url and std.mem.eql(u8, entry.url, u.url) and std.ascii.eqlIgnoreCase(entry.sha256, u.sha256),
    };
}

pub fn install(ctx: *Context, update: bool) !void {
    const ui = ctx.ui;
    const arena = ctx.arena;
    const io = ctx.io;

    const m = try loadManifest(ctx);
    try ui.step("resolving {d} dependencies of {s}", .{ m.deps.len, m.name });

    const old_lock: ?lock_mod.Lockfile = if (!update) loadLock(ctx) else null;

    const Store = store_mod.Store;
    var store = Store{ .io = io, .gpa = ctx.gpa, .arena = arena, .data_dir = ctx.data_dir, .cache_dir = ctx.cache_dir, .ui = ui };

    const Pending = struct { name: []const u8, spec: manifest_mod.Spec };
    var queue: std.ArrayList(Pending) = .empty;
    for (m.deps) |dep| try queue.append(arena, .{ .name = dep.name, .spec = dep.spec });

    var resolved: std.StringArrayHashMapUnmanaged(lock_mod.LockedPackage) = .empty;
    var registry_cache: ?registry_mod.Registry = null;
    var registry_dir: ?[]const u8 = null;
    var registry_loaded = false;

    var head: usize = 0;
    while (head < queue.items.len) : (head += 1) {
        const item = queue.items[head];
        const name = item.name;
        const spec = item.spec;

        if (resolved.getPtr(name)) |existing| {
            if (!specCompatible(existing, spec)) {
                try ui.errorMsg("version conflict for package '{s}'", .{name});
                return error.Reported;
            }
            continue;
        }

        if (old_lock) |lock| {
            if (lock_mod.find(&lock, name)) |locked| {
                if (lockedMatches(locked, spec)) {
                    try resolved.put(arena, name, locked.*);
                    for (locked.deps) |raw_dep| {
                        const p = try parseDepString(arena, raw_dep);
                        try queue.append(arena, .{ .name = p.name, .spec = .{ .registry = p.constraint } });
                    }
                    try ui.note("locked  {s} {s}", .{ name, locked.version });
                    continue;
                }
            }
        }

        switch (spec) {
            .registry => |constraint| {
                if (!registry_loaded) {
                    registry_dir = try registry_mod.ensure(io, ctx.gpa, arena, ctx.cache_dir, ctx.registry_url, update, ui);
                    registry_cache = try registry_mod.load(arena, io, registry_dir.?, ctx.platform, ui);
                    registry_loaded = true;
                }
                const reg = &registry_cache.?;
                const pkg = reg.find(name) orelse {
                    try ui.errorMsg("package '{s}' not found in the registry", .{name});
                    try ui.note("try `bones-pkg search` to browse available packages", .{});
                    return error.Reported;
                };
                const best = registry_mod.bestVersion(pkg, constraint) orelse {
                    try ui.errorMsg("no version of '{s}' satisfies '{s}'", .{ name, constraint });
                    return error.Reported;
                };
                const entry = best.entry;
                const label = try std.fmt.allocPrint(arena, "{s} {s}", .{ name, best.version });

                if (entry.git) |git_url| {
                    const res = try store.ensureGit(git_url, entry.rev, null, label);
                    const locked = lock_mod.LockedPackage{
                        .name = name,
                        .version = best.version,
                        .source = .git,
                        .url = git_url,
                        .rev = res.commit,
                        .sha256 = res.tree_hash,
                        .strip = 0,
                        .bins = entry.bins,
                        .deps = entry.deps,
                    };
                    try resolved.put(arena, name, locked);
                    for (entry.deps) |raw_dep| {
                        const p = try parseDepString(arena, raw_dep);
                        try queue.append(arena, .{ .name = p.name, .spec = .{ .registry = p.constraint } });
                    }
                } else {
                    const art = registry_mod.artifactFor(entry, ctx.platform) orelse {
                        try ui.errorMsg("package '{s}' {s} has no artifact for {s}", .{ name, best.version, ctx.platform });
                        return error.Reported;
                    };
                    _ = try store.ensureUrl(art.url, art.sha256, art.strip, label);
                    const locked = lock_mod.LockedPackage{
                        .name = name,
                        .version = best.version,
                        .source = .url,
                        .url = art.url,
                        .sha256 = art.sha256,
                        .strip = art.strip,
                        .bins = art.bins,
                        .deps = entry.deps,
                    };
                    try resolved.put(arena, name, locked);
                    for (entry.deps) |raw_dep| {
                        const p = try parseDepString(arena, raw_dep);
                        try queue.append(arena, .{ .name = p.name, .spec = .{ .registry = p.constraint } });
                    }
                }
            },
            .git => |g| {
                const label = try std.fmt.allocPrint(arena, "{s} ({s})", .{ name, g.rev orelse "HEAD" });
                const res = try store.ensureGit(g.url, g.rev, null, label);
                const locked = lock_mod.LockedPackage{
                    .name = name,
                    .version = g.rev orelse res.commit,
                    .source = .git,
                    .url = g.url,
                    .rev = res.commit,
                    .sha256 = res.tree_hash,
                    .strip = 0,
                    .bins = &.{},
                    .deps = &.{},
                };
                try resolved.put(arena, name, locked);
            },
            .url => |u| {
                _ = try store.ensureUrl(u.url, u.sha256, 0, name);
                const locked = lock_mod.LockedPackage{
                    .name = name,
                    .version = "url",
                    .source = .url,
                    .url = u.url,
                    .sha256 = u.sha256,
                    .strip = 0,
                    .bins = &.{},
                    .deps = &.{},
                };
                try resolved.put(arena, name, locked);
            },
        }
    }

    // Stable, sorted lockfile.
    const pkg_list = try arena.alloc(lock_mod.LockedPackage, resolved.count());
    {
        var i: usize = 0;
        var it = resolved.iterator();
        while (it.next()) |e| : (i += 1) pkg_list[i] = e.value_ptr.*;
    }
    std.mem.sort(lock_mod.LockedPackage, pkg_list, {}, struct {
        fn less(_: void, a: lock_mod.LockedPackage, b: lock_mod.LockedPackage) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.less);

    const lock = lock_mod.Lockfile{ .version = 1, .packages = pkg_list };
    const lock_text = try lock_mod.render(arena, lock);
    const old_text = util.readFile(arena, io, ctx.lock_path) catch null;
    var lock_changed = false;
    if (old_text == null or !std.mem.eql(u8, old_text.?, lock_text)) {
        try util.mkdirp(io, ctx.bones_dir);
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = ctx.lock_path, .data = lock_text });
        lock_changed = true;
    }

    // Ensure everything is present in the store and linked into .bones/packages.
    const cwd_abs = try std.process.currentPathAlloc(io, arena);
    const packages_dir = try util.join(arena, &.{ ctx.bones_dir, "packages" });
    try util.mkdirp(io, packages_dir);

    for (pkg_list) |pkg| {
        const store_dir = try store.storeDirFor(pkg.sha256);
        if (!util.isDir(io, store_dir)) {
            const label = try std.fmt.allocPrint(arena, "{s} {s}", .{ pkg.name, pkg.version });
            if (pkg.source == .url) {
                _ = try store.ensureUrl(pkg.url, pkg.sha256, pkg.strip, label);
            } else {
                _ = try store.ensureGit(pkg.url, pkg.rev, pkg.sha256, label);
            }
        }
        const link_path = try std.fs.path.resolve(arena, &.{ cwd_abs, packages_dir, pkg.name });
        Io.Dir.cwd().deleteFile(io, link_path) catch {};
        Io.Dir.cwd().symLink(io, store_dir, link_path, .{ .is_directory = true }) catch |err| {
            if (err != error.PathAlreadyExists) {
                try ui.errorMsg("cannot link package '{s}': {s}", .{ pkg.name, @errorName(err) });
                return error.Reported;
            }
        };
    }

    try ui.raw("\n", .{});
    if (lock_changed) {
        try ui.success("wrote bones.lock", .{});
    }
    try ui.success("{d} package{s} ready", .{ pkg_list.len, if (pkg_list.len == 1) "" else "s" });
}

pub fn clippedToLine(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \r\n\t");
}

test "dep string parsing" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const p = try parseDepString(arena, "zig@^0.17.0");
    try std.testing.expectEqualStrings("zig", p.name);
    try std.testing.expectEqualStrings("^0.17.0", p.constraint);
    const q = try parseDepString(arena, "nim");
    try std.testing.expectEqualStrings("*", q.constraint);
}
