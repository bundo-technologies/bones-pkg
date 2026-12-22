const std = @import("std");
const Io = std.Io;

pub const VERSION = "0.1.0";

const reset = "\x1b[0m";
const bold = "\x1b[1m";
const dim = "\x1b[2m";
const cyan = "\x1b[36m";
const green = "\x1b[32m";
const yellow = "\x1b[33m";
const red = "\x1b[31m";
const magenta = "\x1b[35m";
const blue = "\x1b[34m";
const bright_white = "\x1b[97m";

pub const Style = enum { plain, dim, bold, cyan, green, yellow, red, magenta, blue, bright };

pub const Ui = struct {
    io: Io,
    out: *Io.Writer,
    err: *Io.Writer,
    color: bool,
    progress: bool,

    pub fn init(io: Io, out: *Io.Writer, err: *Io.Writer, environ: *const std.process.Environ.Map) Ui {
        var color = (Io.File.stdout().supportsAnsiEscapeCodes(io) catch false);
        var progress = (Io.File.stderr().isTty(io) catch false);
        if (environ.get("NO_COLOR") != null) color = false;
        if (environ.get("BONES_NO_PROGRESS") != null) progress = false;
        if (environ.get("TERM")) |term| {
            if (std.mem.eql(u8, term, "dumb")) {
                color = false;
                progress = false;
            }
        }
        return .{ .io = io, .out = out, .err = err, .color = color, .progress = progress };
    }

    fn put(self: *const Ui, style: Style, text: []const u8) Io.Writer.Error!void {
        if (self.color) {
            const code = switch (style) {
                .plain, .bright => "",
                .dim => dim,
                .bold => bold,
                .cyan => cyan,
                .green => green,
                .yellow => yellow,
                .red => red,
                .magenta => magenta,
                .blue => blue,
            };
            const prefix = if (style == .bright) bright_white else code;
            if (prefix.len > 0) {
                try self.out.writeAll(prefix);
                try self.out.writeAll(text);
                try self.out.writeAll(reset);
                return;
            }
        }
        try self.out.writeAll(text);
    }

    fn putErr(self: *const Ui, style: Style, text: []const u8) Io.Writer.Error!void {
        if (self.color) {
            const code = switch (style) {
                .plain, .bright => "",
                .dim => dim,
                .bold => bold,
                .cyan => cyan,
                .green => green,
                .yellow => yellow,
                .red => red,
                .magenta => magenta,
                .blue => blue,
            };
            const prefix = if (style == .bright) bright_white else code;
            if (prefix.len > 0) {
                try self.err.writeAll(prefix);
                try self.err.writeAll(text);
                try self.err.writeAll(reset);
                return;
            }
        }
        try self.err.writeAll(text);
    }

    pub fn begin(self: *const Ui, style: Style) !void {
        if (!self.color) return;
        const code = switch (style) {
            .plain, .bright => return,
            .dim => dim,
            .bold => bold,
            .cyan => cyan,
            .green => green,
            .yellow => yellow,
            .red => red,
            .magenta => magenta,
            .blue => blue,
        };
        try self.out.writeAll(code);
    }

    pub fn end(self: *const Ui) !void {
        if (self.color) try self.out.writeAll(reset);
    }

    pub fn raw(self: *const Ui, comptime fmt: []const u8, args: anytype) !void {
        try self.out.print(fmt, args);
    }

    pub fn rawErr(self: *const Ui, comptime fmt: []const u8, args: anytype) !void {
        try self.err.print(fmt, args);
    }

    pub fn brand(self: *const Ui) !void {
        try self.put(.bold, "◆ ");
        try self.put(.cyan, "bones-pkg");
        try self.put(.dim, "  v" ++ VERSION ++ "\n");
    }

    pub fn heading(self: *const Ui, title: []const u8) !void {
        try self.put(.bold, title);
        try self.put(.dim, "\n");
    }

    pub fn putTitle(self: *const Ui, title: []const u8) !void {
        try self.put(.cyan, "  ◆ ");
        try self.put(.bold, title);
        try self.out.writeAll("\n");
    }

    pub fn rule(self: *const Ui) !void {
        try self.put(.dim, "  ──────────────────────────────────────────────\n");
    }

    pub fn success(self: *const Ui, comptime fmt: []const u8, args: anytype) !void {
        try self.put(.green, "  ✓ ");
        try self.out.print(fmt, args);
        try self.out.writeAll("\n");
    }

    pub fn step(self: *const Ui, comptime fmt: []const u8, args: anytype) !void {
        try self.put(.cyan, "  → ");
        try self.out.print(fmt, args);
        try self.out.writeAll("\n");
    }

    pub fn info(self: *const Ui, comptime fmt: []const u8, args: anytype) !void {
        try self.put(.cyan, "  • ");
        try self.out.print(fmt, args);
        try self.out.writeAll("\n");
    }

    pub fn note(self: *const Ui, comptime fmt: []const u8, args: anytype) !void {
        if (self.color) try self.out.writeAll(dim);
        try self.out.writeAll("  ");
        try self.out.print(fmt, args);
        if (self.color) try self.out.writeAll(reset);
        try self.out.writeAll("\n");
    }

    pub fn warn(self: *const Ui, comptime fmt: []const u8, args: anytype) !void {
        try self.put(.yellow, "  ! ");
        try self.out.print(fmt, args);
        try self.out.writeAll("\n");
    }

    pub fn errorMsg(self: *const Ui, comptime fmt: []const u8, args: anytype) !void {
        try self.putErr(.red, "  ✗ ");
        try self.putErr(.bold, "error");
        try self.err.writeAll(": ");
        try self.err.print(fmt, args);
        try self.err.writeAll("\n");
    }

    pub fn footer(self: *const Ui, comptime fmt: []const u8, args: anytype) !void {
        try self.put(.dim, "  ");
        try self.out.print(fmt, args);
        try self.out.writeAll("\n");
    }

    pub fn field(self: *const Ui, label: []const u8, comptime fmt: []const u8, args: anytype) !void {
        try self.put(.dim, "  ");
        try self.put(.bold, label);
        try self.out.writeAll("\n    ");
        try self.out.print(fmt, args);
        try self.out.writeAll("\n");
    }
};

pub fn help(ui: *const Ui) !void {
    try ui.brand();
    try ui.raw("\n", .{});
    try ui.put(.dim, "  Package manager for the Bones ecosystem.\n\n");
    try ui.put(.bold, "  USAGE\n");
    try ui.raw("    bones-pkg <command> [options]\n\n", .{});

    const Group = struct { title: []const u8, items: []const [2][]const u8 };
    const groups = [_]Group{
        .{ .title = "PROJECT", .items = &.{
            .{ "init [name]", "create a bones.toml manifest" },
            .{ "add <pkg>[@ver]", "add a dependency to the manifest" },
            .{ "remove <pkg>", "remove a dependency from the manifest" },
            .{ "install [pkg...]", "resolve, download and link dependencies" },
            .{ "update [pkg...]", "re-resolve everything or just the named packages" },
            .{ "list", "show the project's dependency tree" },
            .{ "verify", "check that installed packages are intact" },
        } },
        .{ .title = "PACKAGES", .items = &.{
            .{ "search [query]", "search the package registry" },
            .{ "info <pkg>", "show details for a registry package" },
        } },
        .{ .title = "ENVIRONMENT", .items = &.{
            .{ "env", "print shell exports for package binaries" },
            .{ "exec -- <cmd>", "run a command with package binaries on PATH" },
        } },
        .{ .title = "OTHER", .items = &.{
            .{ "version", "print the bones-pkg version" },
            .{ "help", "show this help" },
        } },
    };

    for (groups) |group| {
        try ui.out.writeAll("  ");
        try ui.put(.cyan, group.title);
        try ui.out.writeAll("\n");
        for (group.items) |item| {
            if (ui.color) {
                try ui.out.writeAll("    \x1b[1m");
                try ui.out.writeAll(item[0]);
                try ui.out.writeAll(reset);
            } else {
                try ui.out.writeAll("    ");
                try ui.out.writeAll(item[0]);
            }
            const pad = if (item[0].len < 22) 22 - item[0].len else 2;
            var p: usize = 0;
            while (p < pad) : (p += 1) try ui.out.writeAll(" ");
            if (ui.color) try ui.out.writeAll(dim);
            try ui.out.writeAll(item[1]);
            if (ui.color) try ui.out.writeAll(reset);
            try ui.out.writeAll("\n");
        }
        try ui.out.writeAll("\n");
    }

    try ui.put(.bold, "  ADD OPTIONS\n");
    try ui.raw("    --git <url> --rev <ref>   add a git dependency\n", .{});
    try ui.raw("    --url <url> --sha256 <h>  add a direct archive dependency\n\n", .{});
    try ui.put(.bold, "  INSTALL OPTIONS\n");
    try ui.raw("    -j, --jobs <n>            parallel downloads/clones (default 5; BONES_JOBS)\n", .{});
    try ui.raw("    --no-save                 install without writing bones.toml\n", .{});
    try ui.raw("    install <pkg>...          add packages and install them in one go\n", .{});
    try ui.raw("    update <pkg>...           refresh only the named packages\n\n", .{});
    try ui.put(.dim, "  Registry: https://bundo-technologies.github.io/registry/index.toml\n");
    try ui.put(.dim, "  Store:    ~/.local/share/bones-pkg/store  (override with XDG_DATA_HOME)\n");
    try ui.put(.dim, "  Cache:    ~/.cache/bones-pkg  (override with XDG_CACHE_HOME)\n");
}

pub fn version(ui: *const Ui) !void {
    try ui.raw("bones-pkg {s}\n", .{VERSION});
}
