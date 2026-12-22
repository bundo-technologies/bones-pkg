const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const cli = @import("cli.zig");
const toml = @import("toml.zig");
const manifest_mod = @import("manifest.zig");
const lock_mod = @import("lockfile.zig");
const registry_mod = @import("registry.zig");
const resolver = @import("resolver.zig");
const util = @import("util.zig");
const hash = @import("hash.zig");

const Ctx = resolver.Context;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var out_buf: [8192]u8 = undefined;
    var out_fw = Io.File.stdout().writerStreaming(io, &out_buf);
    var err_buf: [4096]u8 = undefined;
    var err_fw = Io.File.stderr().writerStreaming(io, &err_buf);

    const ui = cli.Ui.init(io, &out_fw.interface, &err_fw.interface, init.environ_map);

    var exit_code: u8 = 0;
    const args = init.minimal.args.toSlice(arena) catch {
        ui.errorMsg("cannot read command-line arguments", .{}) catch {};
        out_fw.interface.flush() catch {};
        err_fw.interface.flush() catch {};
        std.process.exit(1);
    };

    run_result = 0;
    run(init, arena, &ui, args) catch |err| {
        if (err != error.Reported) {
            ui.errorMsg("unexpected error: {s}", .{@errorName(err)}) catch {};
        }
        exit_code = 1;
    };
    if (exit_code == 0) exit_code = run_result;

    out_fw.interface.flush() catch {};
    err_fw.interface.flush() catch {};
    if (exit_code != 0) std.process.exit(exit_code);
}

// Result of the last run() call, used to propagate child exit codes.
var run_result: u8 = 0;

fn run(init: std.process.Init, arena: Allocator, ui: *const cli.Ui, args: []const [:0]const u8) !void {
    run_result = 0;
    if (args.len < 2) {
        try cli.help(ui);
        return;
    }

    const cmd = args[1];
    const rest = args[2..];

    if (isFlag(cmd, "--help") or isFlag(cmd, "-h") or std.mem.eql(u8, cmd, "help")) {
        try cli.help(ui);
        return;
    }
    if (isFlag(cmd, "--version") or isFlag(cmd, "-V") or std.mem.eql(u8, cmd, "version")) {
        try cli.version(ui);
        return;
    }

    if (std.mem.eql(u8, cmd, "init")) return cmdInit(init, arena, ui, rest);
    if (std.mem.eql(u8, cmd, "add")) return cmdAdd(init, arena, ui, rest);
    if (std.mem.eql(u8, cmd, "remove")) return cmdRemove(init, arena, ui, rest);
    if (std.mem.eql(u8, cmd, "install")) return cmdInstall(init, arena, ui, false, rest);
    if (std.mem.eql(u8, cmd, "update")) return cmdInstall(init, arena, ui, true, rest);
    if (std.mem.eql(u8, cmd, "list") or std.mem.eql(u8, cmd, "ls")) return cmdList(init, arena, ui);
    if (std.mem.eql(u8, cmd, "verify")) return cmdVerify(init, arena, ui);
    if (std.mem.eql(u8, cmd, "search")) return cmdSearch(init, arena, ui, rest);
    if (std.mem.eql(u8, cmd, "info")) return cmdInfo(init, arena, ui, rest);
    if (std.mem.eql(u8, cmd, "env")) return cmdEnv(init, arena, ui);
    if (std.mem.eql(u8, cmd, "exec") or std.mem.eql(u8, cmd, "run")) return cmdExec(init, arena, ui, rest);

    try ui.errorMsg("unknown command '{s}'", .{cmd});
    try ui.note("run `bones-pkg help` to see available commands", .{});
    return error.Reported;
}

fn isFlag(arg: []const u8, flag: []const u8) bool {
    return std.mem.eql(u8, arg, flag);
}

fn pad(ui: *const cli.Ui, text: []const u8, width: usize) !void {
    try ui.out.writeAll(text);
    var i = text.len;
    while (i < width) : (i += 1) try ui.out.writeAll(" ");
}

fn makeCtx(init: std.process.Init, arena: Allocator, ui: *const cli.Ui) !Ctx {
    const data_dir = util.dataDir(arena, init.environ_map) catch {
        try ui.errorMsg("cannot determine data directory (set HOME, XDG_DATA_HOME or BONES_DATA_HOME)", .{});
        return error.Reported;
    };
    const cache_dir = util.cacheDir(arena, init.environ_map) catch {
        try ui.errorMsg("cannot determine cache directory (set HOME, XDG_CACHE_HOME or BONES_CACHE_HOME)", .{});
        return error.Reported;
    };
    const reg_url = try util.registryUrl(arena, init.environ_map);
    const platform = try util.platformString(arena);
    var jobs: usize = 5;
    if (init.environ_map.get("BONES_JOBS")) |raw| {
        const n = std.fmt.parseInt(usize, raw, 10) catch 0;
        if (n > 0) jobs = @min(n, resolver.max_jobs);
    }
    return .{
        .arena = arena,
        .io = init.io,
        .gpa = init.gpa,
        .data_dir = data_dir,
        .cache_dir = cache_dir,
        .registry_url = reg_url,
        .manifest_path = "bones.toml",
        .lock_path = "bones.lock",
        .bones_dir = ".bones",
        .ui = ui,
        .platform = platform,
        .jobs = jobs,
    };
}

fn cmdInit(init: std.process.Init, arena: Allocator, ui: *const cli.Ui, args: []const [:0]const u8) !void {
    _ = arena;
    const cwd = Io.Dir.cwd();
    if (util.exists(init.io, "bones.toml")) {
        try ui.errorMsg("bones.toml already exists", .{});
        return error.Reported;
    }
    var name: []const u8 = "my-project";
    if (args.len > 0) name = args[0];

    var buf: [1024]u8 = undefined;
    const content = std.fmt.bufPrint(&buf,
        \\[project]
        \\name = "{s}"
        \\version = "0.1.0"
        \\
        \\[dependencies]
        \\
    , .{name}) catch {
        try ui.errorMsg("invalid project name", .{});
        return error.Reported;
    };

    cwd.writeFile(init.io, .{ .sub_path = "bones.toml", .data = content }) catch |err| {
        try ui.errorMsg("cannot write bones.toml: {s}", .{@errorName(err)});
        return error.Reported;
    };
    try ui.brand();
    try ui.raw("\n", .{});
    try ui.success("created bones.toml for {s}", .{name});
    try ui.note("add a package with `bones-pkg add <pkg>`, then `bones-pkg install`", .{});
}

fn makeDependency(
    ui: *const cli.Ui,
    name_arg: ?[]const u8,
    git_url: ?[]const u8,
    rev: ?[]const u8,
    url: ?[]const u8,
    sha256: ?[]const u8,
) !manifest_mod.Dependency {
    var name: []const u8 = name_arg orelse "";
    var spec: manifest_mod.Spec = undefined;

    if (git_url) |g| {
        spec = .{ .git = .{ .url = g, .rev = rev } };
        if (name_arg == null) {
            // Derive a name from the URL.
            const base = std.mem.trimEnd(u8, g, "/");
            if (std.mem.lastIndexOfScalar(u8, base, '/')) |idx| {
                name = base[idx + 1 ..];
            } else name = base;
        }
    } else if (url != null) {
        if (sha256 == null) {
            try ui.errorMsg("--url requires --sha256 <hash>", .{});
            return error.Reported;
        }
        spec = .{ .url = .{ .url = url.?, .sha256 = sha256.? } };
        if (name_arg == null) {
            try ui.errorMsg("--url requires an explicit dependency name", .{});
            return error.Reported;
        }
    } else {
        if (sha256 != null or rev != null) {
            try ui.errorMsg("--rev/--sha256 require --git or --url", .{});
            return error.Reported;
        }
        if (name_arg == null) return argError(ui, "missing package name");
        var constraint: []const u8 = "*";
        if (std.mem.indexOfScalar(u8, name, '@')) |idx| {
            constraint = name[idx + 1 ..];
            name = name[0..idx];
            if (constraint.len == 0) {
                try ui.errorMsg("empty version after '@'", .{});
                return error.Reported;
            }
        }
        spec = .{ .registry = constraint };
    }

    return .{ .name = name, .spec = spec };
}

/// Insert or replace a dependency in the manifest. Returns true when replaced.
fn mergeDependency(arena: Allocator, m: *manifest_mod.Manifest, dep: manifest_mod.Dependency) !bool {
    var replaced = false;
    var out_deps: std.ArrayList(manifest_mod.Dependency) = .empty;
    for (m.deps) |d| {
        if (std.mem.eql(u8, d.name, dep.name)) {
            try out_deps.append(arena, dep);
            replaced = true;
        } else {
            try out_deps.append(arena, d);
        }
    }
    if (!replaced) try out_deps.append(arena, dep);
    m.deps = try out_deps.toOwnedSlice(arena);
    return replaced;
}

fn cmdAdd(init: std.process.Init, arena: Allocator, ui: *const cli.Ui, args: []const [:0]const u8) !void {
    var name_arg: ?[]const u8 = null;
    var git_url: ?[]const u8 = null;
    var rev: ?[]const u8 = null;
    var url: ?[]const u8 = null;
    var sha256: ?[]const u8 = null;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--git")) {
            i += 1;
            if (i >= args.len) return argError(ui, "--git requires a URL");
            git_url = args[i];
        } else if (std.mem.eql(u8, a, "--rev") or std.mem.eql(u8, a, "--tag") or std.mem.eql(u8, a, "--branch")) {
            i += 1;
            if (i >= args.len) return argError(ui, "--rev requires a value");
            rev = args[i];
        } else if (std.mem.eql(u8, a, "--url")) {
            i += 1;
            if (i >= args.len) return argError(ui, "--url requires a URL");
            url = args[i];
        } else if (std.mem.eql(u8, a, "--sha256")) {
            i += 1;
            if (i >= args.len) return argError(ui, "--sha256 requires a hash");
            sha256 = args[i];
        } else if (std.mem.startsWith(u8, a, "-")) {
            return argError(ui, "unknown option");
        } else if (name_arg == null) {
            name_arg = a;
        } else {
            return argError(ui, "too many arguments");
        }
    }

    const dep = try makeDependency(ui, name_arg, git_url, rev, url, sha256);
    const ctx = try makeCtx(init, arena, ui);
    var m = try resolver.loadManifest(&ctx);

    const replaced = try mergeDependency(arena, &m, dep);
    const rendered = try manifest_mod.render(arena, m);
    try Io.Dir.cwd().writeFile(init.io, .{ .sub_path = ctx.manifest_path, .data = rendered });

    try ui.brand();
    try ui.raw("\n", .{});
    if (replaced) {
        try ui.success("updated {s} in bones.toml", .{dep.name});
    } else {
        try ui.success("added {s} to bones.toml", .{dep.name});
    }
    const desc = try dep.spec.describe(arena);
    try ui.note("spec: {s}", .{desc});
    try ui.note("run `bones-pkg install` to fetch it", .{});
}

fn argError(ui: *const cli.Ui, msg: []const u8) error{Reported} {
    ui.errorMsg("{s}", .{msg}) catch {};
    return error.Reported;
}

fn cmdRemove(init: std.process.Init, arena: Allocator, ui: *const cli.Ui, args: []const [:0]const u8) !void {
    if (args.len == 0) return argError(ui, "usage: bones-pkg remove <package>");
    const name = args[0];
    const ctx = try makeCtx(init, arena, ui);
    const m = try resolver.loadManifest(&ctx);

    var out_deps: std.ArrayList(manifest_mod.Dependency) = .empty;
    var found = false;
    for (m.deps) |d| {
        if (std.mem.eql(u8, d.name, name)) {
            found = true;
        } else {
            try out_deps.append(arena, d);
        }
    }
    if (!found) {
        try ui.errorMsg("'{s}' is not a dependency in bones.toml", .{name});
        return error.Reported;
    }
    var m2 = m;
    m2.deps = try out_deps.toOwnedSlice(arena);
    const rendered = try manifest_mod.render(arena, m2);
    try Io.Dir.cwd().writeFile(init.io, .{ .sub_path = ctx.manifest_path, .data = rendered });

    const link = try util.join(arena, &.{ ctx.bones_dir, "packages", name });
    Io.Dir.cwd().deleteFile(init.io, link) catch {};

    try ui.brand();
    try ui.raw("\n", .{});
    try ui.success("removed {s} from bones.toml", .{name});
    try ui.note("run `bones-pkg install` to refresh bones.lock", .{});
}

fn setJobs(ctx: *resolver.Context, ui: *const cli.Ui, raw: []const u8) !void {
    const n = std.fmt.parseInt(usize, raw, 10) catch {
        try ui.errorMsg("invalid job count '{s}'", .{raw});
        return error.Reported;
    };
    if (n == 0) {
        try ui.errorMsg("job count must be at least 1", .{});
        return error.Reported;
    }
    ctx.jobs = @min(n, resolver.max_jobs);
}

fn cmdInstall(init: std.process.Init, arena: Allocator, ui: *const cli.Ui, update: bool, args: []const [:0]const u8) !void {
    var ctx = try makeCtx(init, arena, ui);
    var no_save = false;
    var git_url: ?[]const u8 = null;
    var rev: ?[]const u8 = null;
    var url: ?[]const u8 = null;
    var sha256: ?[]const u8 = null;
    var names: std.ArrayList([]const u8) = .empty;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            if (update) {
                try ui.raw("Usage: bones-pkg update [-j N] [package...]\n\n", .{});
                try ui.raw("  With no packages, re-resolves everything. With names, refreshes just those.\n\n", .{});
            } else {
                try ui.raw("Usage: bones-pkg install [-j N] [--no-save] [package...]\n\n", .{});
                try ui.raw("  Packages are added to bones.toml unless --no-save is given.\n", .{});
                try ui.raw("  --git <url> [--rev <ref>] or --url <url> --sha256 <hash> apply to one package.\n\n", .{});
            }
            try ui.raw("  -j, --jobs <n>  run up to n downloads/clones in parallel (default 5)\n", .{});
            return;
        }
        if (std.mem.eql(u8, a, "-j") or std.mem.eql(u8, a, "--jobs")) {
            i += 1;
            if (i >= args.len) return argError(ui, "--jobs requires a number");
            try setJobs(&ctx, ui, args[i]);
        } else if (std.mem.startsWith(u8, a, "--jobs=")) {
            try setJobs(&ctx, ui, a["--jobs=".len..]);
        } else if (std.mem.eql(u8, a, "--no-save")) {
            no_save = true;
        } else if (std.mem.eql(u8, a, "--git")) {
            i += 1;
            if (i >= args.len) return argError(ui, "--git requires a URL");
            git_url = args[i];
        } else if (std.mem.eql(u8, a, "--rev") or std.mem.eql(u8, a, "--tag") or std.mem.eql(u8, a, "--branch")) {
            i += 1;
            if (i >= args.len) return argError(ui, "--rev requires a value");
            rev = args[i];
        } else if (std.mem.eql(u8, a, "--url")) {
            i += 1;
            if (i >= args.len) return argError(ui, "--url requires a URL");
            url = args[i];
        } else if (std.mem.eql(u8, a, "--sha256")) {
            i += 1;
            if (i >= args.len) return argError(ui, "--sha256 requires a hash");
            sha256 = args[i];
        } else if (std.mem.startsWith(u8, a, "-")) {
            try ui.errorMsg("unknown option '{s}'", .{a});
            return error.Reported;
        } else {
            try names.append(arena, a);
        }
    }

    const has_source_flags = git_url != null or rev != null or url != null or sha256 != null;

    if (update) {
        if (has_source_flags) return argError(ui, "--git/--rev/--url/--sha256 are not valid for update");
        if (no_save) return argError(ui, "--no-save is not valid for update");
        try ui.brand();
        try ui.raw("\n", .{});
        try resolver.install(&ctx, .{ .update = names.items.len == 0, .update_names = names.items });
        return;
    }

    if (names.items.len == 0) {
        if (has_source_flags) return argError(ui, "missing package name");
        try ui.brand();
        try ui.raw("\n", .{});
        try resolver.install(&ctx, .{});
        return;
    }

    if ((git_url != null or url != null) and names.items.len != 1) {
        return argError(ui, "exactly one package name is required with --git/--url");
    }

    const extra = try arena.alloc(manifest_mod.Dependency, names.items.len);
    for (names.items, 0..) |name, idx| {
        extra[idx] = try makeDependency(ui, name, git_url, rev, url, sha256);
    }

    try ui.brand();
    try ui.raw("\n", .{});
    try resolver.install(&ctx, .{ .extra_deps = extra });

    if (no_save) return;

    var m = try resolver.loadManifest(&ctx);
    for (extra) |dep| {
        const replaced = try mergeDependency(arena, &m, dep);
        if (replaced) {
            try ui.success("updated {s} in bones.toml", .{dep.name});
        } else {
            try ui.success("added {s} to bones.toml", .{dep.name});
        }
    }
    const rendered = try manifest_mod.render(arena, m);
    try Io.Dir.cwd().writeFile(init.io, .{ .sub_path = ctx.manifest_path, .data = rendered });
}

fn cmdList(init: std.process.Init, arena: Allocator, ui: *const cli.Ui) !void {
    const ctx = try makeCtx(init, arena, ui);
    const m = try resolver.loadManifest(&ctx);
    const lock = resolver.loadLock(&ctx);

    try ui.brand();
    try ui.raw("\n", .{});
    try ui.raw("  {s} ", .{m.name});
    try ui.raw("{s}\n\n", .{m.version});

    if (lock == null or lock.?.packages.len == 0) {
        if (m.deps.len == 0) {
            try ui.note("no dependencies declared", .{});
            return;
        }
        if (ui.color) try ui.raw("\x1b[2m", .{});
        try ui.raw("  {s:<20} {s}\n", .{ "NAME", "SPEC" });
        if (ui.color) try ui.raw("\x1b[0m", .{});
        for (m.deps) |d| {
            const desc = try d.spec.describe(arena);
            try ui.raw("  {s:<20} {s}\n", .{ d.name, desc });
        }
        try ui.note("no bones.lock yet — run `bones-pkg install`", .{});
        return;
    }

    const pkgs = lock.?.packages;
    var name_w: usize = 4;
    for (pkgs) |p| {
        if (p.name.len > name_w) name_w = p.name.len;
    }
    if (ui.color) try ui.raw("\x1b[2m", .{});
    try ui.raw("  ", .{});
    try pad(ui, "NAME", name_w + 2);
    try ui.raw("VERSION    SOURCE  INTEGRITY\n", .{});
    if (ui.color) try ui.raw("\x1b[0m", .{});

    for (pkgs) |p| {
        const direct = manifest_mod.findDep(&m, p.name) != null;
        try ui.raw("  ", .{});
        try ui.begin(if (direct) .cyan else .dim);
        try pad(ui, p.name, name_w + 2);
        try ui.end();
        try ui.raw("{s:<10} {s:<7} {s}\n", .{
            p.version,
            @tagName(p.source),
            p.sha256[0..@min(12, p.sha256.len)],
        });
    }
    try ui.raw("\n", .{});
    try ui.footer("{d} package{s} · {d} direct · store {s}", .{
        pkgs.len,
        if (pkgs.len == 1) "" else "s",
        m.deps.len,
        ctx.data_dir,
    });
}

fn cmdVerify(init: std.process.Init, arena: Allocator, ui: *const cli.Ui) !void {
    const ctx = try makeCtx(init, arena, ui);
    const m = try resolver.loadManifest(&ctx);
    _ = m;
    const lock = resolver.loadLock(&ctx) orelse {
        try ui.errorMsg("bones.lock not found — run `bones-pkg install`", .{});
        return error.Reported;
    };

    try ui.brand();
    try ui.raw("\n", .{});
    const store = @import("store.zig").Store{ .io = ctx.io, .gpa = ctx.gpa, .arena = arena, .data_dir = ctx.data_dir, .cache_dir = ctx.cache_dir, .ui = ui };
    var failures: usize = 0;

    for (lock.packages) |pkg| {
        const store_dir = try store.storeDirFor(pkg.sha256);
        if (!util.isDir(ctx.io, store_dir)) {
            try ui.errorMsg("{s} {s}: missing from store", .{ pkg.name, pkg.version });
            failures += 1;
            continue;
        }
        if (pkg.source == .git) {
            const actual = hash.hashTree(arena, ctx.io, ctx.gpa, store_dir) catch null;
            if (actual == null or !std.ascii.eqlIgnoreCase(&actual.?, pkg.sha256)) {
                try ui.errorMsg("{s} {s}: content hash mismatch", .{ pkg.name, pkg.version });
                failures += 1;
                continue;
            }
        }
        const link = try util.join(arena, &.{ ctx.bones_dir, "packages", pkg.name });
        if (!util.exists(ctx.io, link)) {
            try ui.errorMsg("{s} {s}: not linked in .bones/packages", .{ pkg.name, pkg.version });
            failures += 1;
            continue;
        }
        try ui.success("{s} {s} ok", .{ pkg.name, pkg.version });
    }

    try ui.raw("\n", .{});
    if (failures > 0) {
        try ui.errorMsg("{d} problem{s} found", .{ failures, if (failures == 1) "" else "s" });
        return error.Reported;
    }
    try ui.success("all {d} package{s} intact", .{ lock.packages.len, if (lock.packages.len == 1) "" else "s" });
}

fn cmdSearch(init: std.process.Init, arena: Allocator, ui: *const cli.Ui, args: []const [:0]const u8) !void {
    const ctx = try makeCtx(init, arena, ui);
    const query: []const u8 = if (args.len > 0) args[0] else "";
    const dir = try registry_mod.ensure(ctx.io, ctx.gpa, arena, ctx.cache_dir, ctx.registry_url, true, ui);
    const reg = try registry_mod.load(arena, ctx.io, dir, ctx.platform, ui);

    var names: std.ArrayList([]const u8) = .empty;
    var it = reg.packages.iterator();
    while (it.next()) |e| {
        const pkg = e.value_ptr;
        if (query.len == 0 or registry_mod.containsIgnoreCase(pkg.name, query) or
            (pkg.description != null and registry_mod.containsIgnoreCase(pkg.description.?, query)))
        {
            try names.append(arena, pkg.name);
        }
    }
    const sorted = try names.toOwnedSlice(arena);
    std.mem.sort([]const u8, sorted, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);

    try ui.brand();
    try ui.raw("\n", .{});
    if (sorted.len == 0) {
        try ui.warn("no packages match '{s}'", .{query});
        return;
    }
    var name_w: usize = 4;
    for (sorted) |n| {
        if (n.len > name_w) name_w = n.len;
    }
    try ui.footer("{d} package{s} found", .{ sorted.len, if (sorted.len == 1) "" else "s" });
    try ui.raw("\n", .{});
    for (sorted) |name| {
        const pkg = reg.find(name).?;
        var versions: std.ArrayList(u8) = .empty;
        var vit = pkg.versions.iterator();
        while (vit.next()) |ve| {
            if (versions.items.len > 0) try versions.appendSlice(arena, ", ");
            try versions.appendSlice(arena, ve.key_ptr.*);
        }
        try ui.begin(.cyan);
        try ui.raw("  ", .{});
        try pad(ui, name, name_w + 2);
        try ui.end();
        try ui.begin(.dim);
        try ui.raw("  {s}", .{versions.items});
        try ui.end();
        if (pkg.description) |d| {
            try ui.raw("  {s}", .{d});
        }
        try ui.raw("\n", .{});
    }
}

fn cmdInfo(init: std.process.Init, arena: Allocator, ui: *const cli.Ui, args: []const [:0]const u8) !void {
    if (args.len == 0) return argError(ui, "usage: bones-pkg info <package>");
    const name = args[0];
    const ctx = try makeCtx(init, arena, ui);
    const dir = try registry_mod.ensure(ctx.io, ctx.gpa, arena, ctx.cache_dir, ctx.registry_url, true, ui);
    const reg = try registry_mod.load(arena, ctx.io, dir, ctx.platform, ui);
    const pkg = reg.find(name) orelse {
        try ui.errorMsg("package '{s}' not found in the registry", .{name});
        return error.Reported;
    };

    try ui.brand();
    try ui.raw("\n", .{});
    try ui.putTitle(name);
    if (pkg.description) |d| try ui.note("{s}", .{d});
    try ui.raw("\n", .{});

    var vit = pkg.versions.iterator();
    while (vit.next()) |ve| {
        const ver = ve.key_ptr.*;
        const entry = ve.value_ptr;
        try ui.begin(.bold);
        try ui.raw("  {s}", .{ver});
        try ui.end();
        try ui.raw("\n", .{});
        if (entry.git) |g| {
            try ui.raw("    git     {s}{s}{s}\n", .{ g, if (entry.rev != null) " @" else "", entry.rev orelse "" });
            if (entry.bins.len > 0) {
                try ui.raw("    bins    {s}\n", .{try joinComma(arena, entry.bins)});
            }
        }
        if (entry.url) |u| {
            try ui.raw("    url     {s}\n", .{u});
            try ui.raw("    sha256  {s}\n", .{entry.sha256 orelse "?"});
        }
        var pit = entry.platforms.iterator();
        while (pit.next()) |pe| {
            const a = pe.value_ptr;
            try ui.raw("    {s:<12} {s}\n", .{ pe.key_ptr.*, a.url });
            try ui.raw("    {s:<12} sha256 {s}\n", .{ "", a.sha256 });
            if (a.bins.len > 0) try ui.raw("    {s:<12} bins {s}\n", .{ "", try joinComma(arena, a.bins) });
        }
        if (entry.deps.len > 0) {
            try ui.raw("    deps    {s}\n", .{try joinComma(arena, entry.deps)});
        }
        try ui.raw("\n", .{});
    }
}

fn joinComma(arena: Allocator, items: []const []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (items, 0..) |it, i| {
        if (i != 0) try out.appendSlice(arena, ", ");
        try out.appendSlice(arena, it);
    }
    return out.toOwnedSlice(arena);
}

fn collectPathDirs(arena: Allocator, ctx: *const Ctx, lock: *const lock_mod.Lockfile) ![]const []const u8 {
    const cwd_abs = try std.process.currentPathAlloc(ctx.io, arena);
    var dirs: std.ArrayList([]const u8) = .empty;
    for (lock.packages) |pkg| {
        for (pkg.bins) |b| {
            const pkg_root = try std.fs.path.resolve(arena, &.{ cwd_abs, ctx.bones_dir, "packages", pkg.name });
            const dir = if (std.mem.eql(u8, b, ".") or b.len == 0)
                pkg_root
            else
                try std.fs.path.resolve(arena, &.{ pkg_root, b });
            try dirs.append(arena, dir);
        }
    }
    return dirs.toOwnedSlice(arena);
}

fn buildPath(arena: Allocator, ctx: *const Ctx, lock: *const lock_mod.Lockfile) ![]const u8 {
    const dirs = try collectPathDirs(arena, ctx, lock);
    var out: std.ArrayList(u8) = .empty;
    for (dirs) |d| {
        try out.appendSlice(arena, d);
        try out.append(arena, ':');
    }
    if (ctx.environ_path) |p| {
        if (p.len > 0) try out.appendSlice(arena, p);
    }
    return out.toOwnedSlice(arena);
}

fn cmdEnv(init: std.process.Init, arena: Allocator, ui: *const cli.Ui) !void {
    const ctx0 = try makeCtx(init, arena, ui);
    var ctx = ctx0;
    ctx.environ_path = init.environ_map.get("PATH") orelse "";
    const lock = resolver.loadLock(&ctx) orelse {
        try ui.errorMsg("bones.lock not found — run `bones-pkg install`", .{});
        return error.Reported;
    };
    const path = try buildPath(arena, &ctx, &lock);
    try ui.raw("export PATH=\"{s}\"\n", .{path});
}

fn cmdExec(init: std.process.Init, arena: Allocator, ui: *const cli.Ui, args: []const [:0]const u8) !void {
    var start: usize = 0;
    if (args.len > 0 and std.mem.eql(u8, args[0], "--")) start = 1;
    if (args.len <= start) return argError(ui, "usage: bones-pkg exec -- <command> [args...]");

    const ctx0 = try makeCtx(init, arena, ui);
    var ctx = ctx0;
    ctx.environ_path = init.environ_map.get("PATH") orelse "";
    const lock = resolver.loadLock(&ctx) orelse {
        try ui.errorMsg("bones.lock not found — run `bones-pkg install`", .{});
        return error.Reported;
    };
    const new_path = try buildPath(arena, &ctx, &lock);

    const cmd_args = args[start..];
    const exe = try findExecutable(arena, ctx.io, cmd_args[0], new_path);
    if (exe == null) {
        try ui.errorMsg("command not found: {s}", .{cmd_args[0]});
        return error.Reported;
    }

    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(arena, exe.?);
    for (cmd_args[1..]) |a| try argv.append(arena, a);

    var env = try init.environ_map.clone(init.gpa);
    defer env.deinit();
    try env.put("PATH", new_path);

    var child = std.process.spawn(ctx.io, .{
        .argv = argv.items,
        .environ_map = &env,
    }) catch |err| {
        try ui.errorMsg("cannot execute {s}: {s}", .{ exe.?, @errorName(err) });
        return error.Reported;
    };
    const term = try child.wait(ctx.io);
    run_result = switch (term) {
        .exited => |code| code,
        else => 1,
    };
}

fn findExecutable(arena: Allocator, io: Io, cmd: []const u8, path_env: []const u8) !?[]const u8 {
    if (std.mem.indexOfScalar(u8, cmd, '/') != null) {
        Io.Dir.cwd().access(io, cmd, .{ .read = true, .execute = true }) catch return null;
        return cmd;
    }
    var it = std.mem.splitScalar(u8, path_env, ':');
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        const cand = try std.fs.path.join(arena, &.{ dir, cmd });
        Io.Dir.cwd().access(io, cand, .{ .read = true, .execute = true }) catch continue;
        return cand;
    }
    return null;
}
