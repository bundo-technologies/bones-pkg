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
const progress = @import("progress.zig");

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
    jobs: usize = 5,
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

pub const max_jobs = 16;

const JobKind = enum { url, git };

const Job = struct {
    kind: JobKind,
    label: []const u8,
    url: []const u8,
    sha256: []const u8 = "",
    strip: u32 = 0,
    rev: ?[]const u8 = null,
    expected_tree: ?[]const u8 = null,
    pkg_index: usize,
    git_update: bool = false,
    version_from_commit: bool = false,
    error_msg: ?[]const u8 = null,
    result: ?store_mod.GitResult = null,
};

fn runJob(store: *store_mod.Store, job: *Job) !void {
    switch (job.kind) {
        .url => {
            _ = try store.ensureUrl(job.url, job.sha256, job.strip, job.label, &job.error_msg);
        },
        .git => {
            const res = try store.ensureGit(job.url, job.rev, job.expected_tree, job.label, &job.error_msg);
            job.result = res;
        },
    }
}

const Worker = struct {
    io: Io,
    gpa: Allocator,
    data_dir: []const u8,
    cache_dir: []const u8,
    ui: *const cli.Ui,
    pool: *progress.Pool,
    jobs: []Job,
    next_job: *std.atomic.Value(usize),
    arena_state: std.heap.ArenaAllocator,
    thread: ?std.Thread = null,

    fn run(self: *Worker) void {
        const arena = self.arena_state.allocator();
        var store = store_mod.Store{
            .io = self.io,
            .gpa = self.gpa,
            .arena = arena,
            .data_dir = self.data_dir,
            .cache_dir = self.cache_dir,
            .ui = self.ui,
            .progress_pool = self.pool,
            .quiet = true,
        };
        while (true) {
            const idx = self.next_job.fetchAdd(1, .monotonic);
            if (idx >= self.jobs.len) break;
            const job = &self.jobs[idx];
            runJob(&store, job) catch |err| {
                if (job.error_msg == null) {
                    job.error_msg = std.fmt.allocPrint(arena, "{s} failed: {s}", .{ job.label, @errorName(err) }) catch null;
                }
            };
        }
    }
};

fn asciiLower(arena: Allocator, s: []const u8) ![]const u8 {
    const out = try arena.alloc(u8, s.len);
    for (s, 0..) |c, i| out[i] = std.ascii.toLower(c);
    return out;
}

fn applyJobResult(arena: Allocator, pkg_list: []lock_mod.LockedPackage, job: *const Job) !void {
    if (!job.git_update) return;
    const res = job.result orelse return;
    const pkg = &pkg_list[job.pkg_index];
    pkg.rev = try arena.dupe(u8, res.commit);
    pkg.sha256 = try arena.dupe(u8, res.tree_hash);
    if (job.version_from_commit) pkg.version = pkg.rev.?;
}

pub const InstallOptions = struct {
    /// Re-resolve everything, ignoring the existing lockfile.
    update: bool = false,
    /// Dependencies merged in for this run only (not written to bones.toml).
    extra_deps: []const manifest_mod.Dependency = &.{},
    /// Package names to re-resolve even in a normal install (partial update).
    update_names: []const []const u8 = &.{},
};

fn shouldRefresh(opts: InstallOptions, name: []const u8) bool {
    if (opts.update) return true;
    for (opts.update_names) |n| {
        if (std.mem.eql(u8, n, name)) return true;
    }
    return false;
}

pub fn install(ctx: *Context, opts: InstallOptions) !void {
    const ui = ctx.ui;
    const arena = ctx.arena;
    const io = ctx.io;

    const m = try loadManifest(ctx);

    const old_lock: ?lock_mod.Lockfile = if (!opts.update) loadLock(ctx) else null;

    for (opts.update_names) |name| {
        var known = false;
        for (m.deps) |dep| {
            if (std.mem.eql(u8, dep.name, name)) {
                known = true;
                break;
            }
        }
        if (!known) {
            try ui.errorMsg("'{s}' is not a dependency in bones.toml", .{name});
            return error.Reported;
        }
    }

    const Store = store_mod.Store;

    const Pending = struct { name: []const u8, spec: manifest_mod.Spec };
    var queue: std.ArrayList(Pending) = .empty;
    for (m.deps) |dep| {
        var overridden = false;
        for (opts.extra_deps) |extra| {
            if (std.mem.eql(u8, extra.name, dep.name)) {
                overridden = true;
                break;
            }
        }
        if (!overridden) try queue.append(arena, .{ .name = dep.name, .spec = dep.spec });
    }
    for (opts.extra_deps) |dep| try queue.append(arena, .{ .name = dep.name, .spec = dep.spec });
    try ui.step("resolving {d} dependencies of {s}", .{ queue.items.len, m.name });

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
            if (!shouldRefresh(opts, name)) {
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
        }

        switch (spec) {
            .registry => |constraint| {
                if (!registry_loaded) {
                    registry_dir = try registry_mod.ensure(io, ctx.gpa, arena, ctx.cache_dir, ctx.registry_url, opts.update or opts.update_names.len > 0, ui);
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

                if (entry.git) |git_url| {
                    const locked = lock_mod.LockedPackage{
                        .name = name,
                        .version = best.version,
                        .source = .git,
                        .url = git_url,
                        .rev = entry.rev,
                        .sha256 = "",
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
                    const locked = lock_mod.LockedPackage{
                        .name = name,
                        .version = best.version,
                        .source = .url,
                        .url = art.url,
                        .rev = null,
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
                const locked = lock_mod.LockedPackage{
                    .name = name,
                    .version = g.rev orelse "",
                    .source = .git,
                    .url = g.url,
                    .rev = g.rev,
                    .sha256 = "",
                    .strip = 0,
                    .bins = &.{},
                    .deps = &.{},
                };
                try resolved.put(arena, name, locked);
            },
            .url => |u| {
                const locked = lock_mod.LockedPackage{
                    .name = name,
                    .version = "url",
                    .source = .url,
                    .url = u.url,
                    .rev = null,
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

    // Plan store work for every package that is not already present.
    var jobs: std.ArrayList(Job) = .empty;
    for (pkg_list, 0..) |pkg, idx| {
        if (pkg.source == .url) {
            const sha_lower = try asciiLower(arena, pkg.sha256);
            const store_dir = try util.join(arena, &.{ ctx.data_dir, "store", sha_lower });
            if (util.isDir(io, store_dir)) continue;
            const label = try std.fmt.allocPrint(arena, "{s} {s}", .{ pkg.name, pkg.version });
            try jobs.append(arena, .{
                .kind = .url,
                .label = label,
                .url = pkg.url,
                .sha256 = pkg.sha256,
                .strip = pkg.strip,
                .pkg_index = idx,
            });
        } else {
            const unresolved = pkg.sha256.len == 0;
            const refresh = shouldRefresh(opts, pkg.name);
            if (!unresolved and !refresh) {
                const sha_lower = try asciiLower(arena, pkg.sha256);
                const store_dir = try util.join(arena, &.{ ctx.data_dir, "store", sha_lower });
                if (util.isDir(io, store_dir)) continue;
            }
            const display_ver = if (pkg.version.len > 0) pkg.version else (pkg.rev orelse "HEAD");
            const label = if (unresolved and pkg.version.len == 0)
                try std.fmt.allocPrint(arena, "{s} ({s})", .{ pkg.name, display_ver })
            else
                try std.fmt.allocPrint(arena, "{s} {s}", .{ pkg.name, display_ver });
            try jobs.append(arena, .{
                .kind = .git,
                .label = label,
                .url = pkg.url,
                .rev = pkg.rev,
                .expected_tree = if (unresolved or refresh) null else pkg.sha256,
                .pkg_index = idx,
                .git_update = unresolved or refresh,
                .version_from_commit = (unresolved and pkg.version.len == 0) or
                    (pkg.rev != null and std.mem.eql(u8, pkg.version, pkg.rev.?)),
            });
        }
    }

    var parallel_ran = false;
    if (jobs.items.len == 1 or ctx.jobs <= 1) {
        var store = Store{
            .io = io,
            .gpa = ctx.gpa,
            .arena = arena,
            .data_dir = ctx.data_dir,
            .cache_dir = ctx.cache_dir,
            .ui = ui,
        };
        for (jobs.items) |*job| {
            runJob(&store, job) catch |err| {
                if (err == error.Reported) return error.Reported;
                try ui.errorMsg("failed to install {s}: {s}", .{ job.label, @errorName(err) });
                return error.Reported;
            };
            try applyJobResult(arena, pkg_list, job);
        }
    } else if (jobs.items.len > 1) {
        parallel_ran = true;
        const worker_count = @min(@min(ctx.jobs, max_jobs), jobs.items.len);
        try ui.step("fetching {d} packages ({d} at a time)", .{ jobs.items.len, worker_count });
        var pool = progress.Pool.init(io, ui.progress);
        var next_job = std.atomic.Value(usize).init(0);
        const workers = try arena.alloc(Worker, worker_count);
        for (workers) |*w| {
            w.* = .{
                .io = io,
                .gpa = ctx.gpa,
                .data_dir = ctx.data_dir,
                .cache_dir = ctx.cache_dir,
                .ui = ui,
                .pool = &pool,
                .jobs = jobs.items,
                .next_job = &next_job,
                .arena_state = std.heap.ArenaAllocator.init(ctx.gpa),
            };
        }
        var spawned: usize = 0;
        var spawn_failed = false;
        for (workers) |*w| {
            w.thread = std.Thread.spawn(.{}, Worker.run, .{w}) catch {
                spawn_failed = true;
                break;
            };
            spawned += 1;
        }
        for (workers[0..spawned]) |*w| {
            if (w.thread) |t| t.join();
        }
        var fallback: Worker = undefined;
        var has_fallback = false;
        if (spawn_failed) {
            fallback = .{
                .io = io,
                .gpa = ctx.gpa,
                .data_dir = ctx.data_dir,
                .cache_dir = ctx.cache_dir,
                .ui = ui,
                .pool = &pool,
                .jobs = jobs.items,
                .next_job = &next_job,
                .arena_state = std.heap.ArenaAllocator.init(ctx.gpa),
            };
            has_fallback = true;
            fallback.run();
        }
        pool.clear();

        var had_error = false;
        for (jobs.items) |*job| {
            if (job.error_msg) |msg| {
                try ui.errorMsg("{s}", .{msg});
                had_error = true;
                continue;
            }
            try applyJobResult(arena, pkg_list, job);
        }
        for (workers[0..spawned]) |*w| w.arena_state.deinit();
        if (has_fallback) fallback.arena_state.deinit();
        if (had_error) return error.Reported;
    }

    if (parallel_ran) {
        for (jobs.items) |job| {
            const pkg = pkg_list[job.pkg_index];
            try ui.success("installed {s} {s}", .{ pkg.name, pkg.version });
        }
    }

    const lock = lock_mod.Lockfile{ .version = 1, .packages = pkg_list };
    const lock_text = try lock_mod.render(arena, lock);
    const old_text = util.readFile(arena, io, ctx.lock_path) catch null;
    var lock_changed = false;
    if (old_text == null or !std.mem.eql(u8, old_text.?, lock_text)) {
        try util.mkdirp(io, ctx.bones_dir);
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = ctx.lock_path, .data = lock_text });
        lock_changed = true;
    }

    // Link every package into .bones/packages.
    const cwd_abs = try std.process.currentPathAlloc(io, arena);
    const packages_dir = try util.join(arena, &.{ ctx.bones_dir, "packages" });
    try util.mkdirp(io, packages_dir);

    for (pkg_list) |pkg| {
        const sha_lower = try asciiLower(arena, pkg.sha256);
        const store_dir = try util.join(arena, &.{ ctx.data_dir, "store", sha_lower });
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
