const std = @import("std");
const toml = @import("toml.zig");
const Allocator = std.mem.Allocator;

pub const GitSpec = struct {
    url: []const u8,
    rev: ?[]const u8 = null,
};

pub const UrlSpec = struct {
    url: []const u8,
    sha256: []const u8,
};

pub const Spec = union(enum) {
    registry: []const u8, // version constraint
    git: GitSpec,
    url: UrlSpec,

    pub fn describe(self: Spec, alloc: Allocator) ![]const u8 {
        return switch (self) {
            .registry => |v| try std.fmt.allocPrint(alloc, "{s}", .{v}),
            .git => |g| try std.fmt.allocPrint(alloc, "git+{s}{s}{s}", .{
                g.url,
                if (g.rev != null) "#" else "",
                g.rev orelse "",
            }),
            .url => |u| try std.fmt.allocPrint(alloc, "{s}", .{u.url}),
        };
    }
};

pub const Dependency = struct {
    name: []const u8,
    spec: Spec,
};

pub const Manifest = struct {
    name: []const u8 = "project",
    version: []const u8 = "0.1.0",
    deps: []Dependency = &.{},
};

pub const default_template =
    \\[project]
    \\name = "my-project"
    \\version = "0.1.0"
    \\
    \\[dependencies]
    \\
;

pub const ParseError = error{
    InvalidManifest,
    Syntax,
    OutOfMemory,
};

pub fn parse(arena: Allocator, text: []const u8, diag: *[]const u8) ParseError!Manifest {
    var d: []const u8 = "";
    const doc = toml.parseWithDiag(arena, text, &d) catch |err| {
        diag.* = if (d.len > 0) d else "invalid TOML";
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.Syntax,
        };
    };

    var m = Manifest{};
    if (toml.getTable(&doc, "project")) |project| {
        if (toml.getString(project, "name")) |n| m.name = n;
        if (toml.getString(project, "version")) |v| m.version = v;
    }

    if (toml.getTable(&doc, "dependencies")) |deps_table| {
        var list: std.ArrayList(Dependency) = .empty;
        var it = deps_table.iterator();
        while (it.next()) |entry| {
            const name = entry.key_ptr.*;
            const value = entry.value_ptr.*;
            const spec: Spec = switch (value) {
                .string => |ver| .{ .registry = ver },
                .table => |*t| try parseSpecTable(arena, t, diag),
                else => {
                    diag.* = try std.fmt.allocPrint(arena, "dependency '{s}' must be a version string or a table", .{name});
                    return error.InvalidManifest;
                },
            };
            try list.append(arena, .{ .name = name, .spec = spec });
        }
        m.deps = try list.toOwnedSlice(arena);
    }
    return m;
}

fn parseSpecTable(arena: Allocator, t: *const toml.Table, diag: *[]const u8) ParseError!Spec {
    _ = arena;
    if (toml.getString(t, "git")) |git_url| {
        if (toml.getString(t, "url") != null) {
            diag.* = "dependency cannot use both 'git' and 'url'";
            return error.InvalidManifest;
        }
        const rev = toml.getString(t, "rev");
        const tag = toml.getString(t, "tag");
        const branch = toml.getString(t, "branch");
        const count: u8 = @intFromBool(rev != null) + @intFromBool(tag != null) + @intFromBool(branch != null);
        if (count > 1) {
            diag.* = "use only one of 'rev', 'tag' or 'branch'";
            return error.InvalidManifest;
        }
        return .{ .git = .{ .url = git_url, .rev = rev orelse tag orelse branch } };
    }
    if (toml.getString(t, "url")) |url| {
        const sha = toml.getString(t, "sha256") orelse {
            diag.* = "url dependency requires 'sha256'";
            return error.InvalidManifest;
        };
        return .{ .url = .{ .url = url, .sha256 = sha } };
    }
    diag.* = "dependency table must contain 'git' or 'url'";
    return error.InvalidManifest;
}

pub fn render(arena: Allocator, m: Manifest) ![]u8 {
    var aw = std.Io.Writer.Allocating.init(arena);
    errdefer aw.deinit();
    const w = &aw.writer;
    try w.writeAll("[project]\nname = ");
    try w.writeAll(try toml.stringify(arena, m.name));
    try w.writeAll("\nversion = ");
    try w.writeAll(try toml.stringify(arena, m.version));
    try w.writeAll("\n\n[dependencies]\n");

    // Stable alphabetical order keeps diffs clean.
    const deps = try arena.dupe(Dependency, m.deps);
    std.mem.sort(Dependency, deps, {}, struct {
        fn less(_: void, a: Dependency, b: Dependency) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.less);

    for (deps) |dep| {
        try w.writeAll(try toml.formatKey(arena, dep.name));
        try w.writeAll(" = ");
        switch (dep.spec) {
            .registry => |v| try w.writeAll(try toml.stringify(arena, v)),
            .git => |g| {
                try w.writeAll("{ git = ");
                try w.writeAll(try toml.stringify(arena, g.url));
                if (g.rev) |rev| {
                    try w.writeAll(", rev = ");
                    try w.writeAll(try toml.stringify(arena, rev));
                }
                try w.writeAll(" }");
            },
            .url => |u| {
                try w.writeAll("{ url = ");
                try w.writeAll(try toml.stringify(arena, u.url));
                try w.writeAll(", sha256 = ");
                try w.writeAll(try toml.stringify(arena, u.sha256));
                try w.writeAll(" }");
            },
        }
        try w.writeAll("\n");
    }
    return aw.toOwnedSlice();
}

pub fn findDep(m: *const Manifest, name: []const u8) ?*const Dependency {
    for (m.deps) |*d| {
        if (std.mem.eql(u8, d.name, name)) return d;
    }
    return null;
}

test "manifest render and parse roundtrip" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src =
        \\[project]
        \\name = "demo"
        \\version = "0.2.0"
        \\
        \\[dependencies]
        \\zig = "0.17.1"
        \\foo = { git = "https://example.com/foo", rev = "v1.0.0" }
        \\blob = { url = "https://example.com/blob.tar.xz", sha256 = "deadbeef" }
    ;
    var diag: []const u8 = "";
    const m = try parse(arena, src, &diag);
    try std.testing.expectEqualStrings("demo", m.name);
    try std.testing.expectEqual(@as(usize, 3), m.deps.len);
    try std.testing.expectEqualStrings("0.17.1", m.deps[0].spec.registry);
    try std.testing.expectEqualStrings("v1.0.0", m.deps[1].spec.git.rev.?);
    try std.testing.expectEqualStrings("deadbeef", m.deps[2].spec.url.sha256);

    const rendered = try render(arena, m);
    var diag2: []const u8 = "";
    const m2 = try parse(arena, rendered, &diag2);
    try std.testing.expectEqualStrings("demo", m2.name);
    try std.testing.expectEqual(@as(usize, 3), m2.deps.len);
}
