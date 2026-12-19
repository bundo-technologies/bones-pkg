//! Minimal TOML reader/writer helpers used by bones-pkg.
//! Supports the subset needed by manifests, lockfiles and the registry index:
//! tables, dotted keys, basic/literal strings, booleans, integers, arrays and
//! inline tables. No dates, floats or arrays of tables.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Value = union(enum) {
    string: []const u8,
    boolean: bool,
    integer: i64,
    array: []Value,
    table: Table,
};

pub const Table = std.StringArrayHashMapUnmanaged(Value);

pub const ParseError = error{
    Syntax,
    OutOfMemory,
};

pub const Parser = struct {
    src: []const u8,
    pos: usize = 0,
    line: usize = 1,
    alloc: Allocator,
    err_msg: []const u8 = "",
    err_line: usize = 0,

    fn eof(p: *Parser) bool {
        return p.pos >= p.src.len;
    }

    fn peek(p: *Parser) ?u8 {
        if (p.eof()) return null;
        return p.src[p.pos];
    }

    fn advance(p: *Parser) void {
        if (p.eof()) return;
        if (p.src[p.pos] == '\n') p.line += 1;
        p.pos += 1;
    }

    fn fail(p: *Parser, msg: []const u8) ParseError {
        p.err_msg = msg;
        p.err_line = p.line;
        return error.Syntax;
    }

    fn skipInlineSpace(p: *Parser) void {
        while (!p.eof()) {
            const c = p.src[p.pos];
            if (c == ' ' or c == '\t' or c == '\r') {
                p.pos += 1;
            } else break;
        }
    }

    /// Skips whitespace, newlines and comments.
    fn skipIgnorable(p: *Parser) void {
        while (!p.eof()) {
            const c = p.src[p.pos];
            switch (c) {
                ' ', '\t', '\r', '\n' => p.advance(),
                '#' => {
                    while (!p.eof() and p.src[p.pos] != '\n') p.pos += 1;
                },
                else => return,
            }
        }
    }

    fn expect(p: *Parser, c: u8) ParseError!void {
        if (p.eof() or p.src[p.pos] != c) return p.fail("unexpected character");
        p.advance();
    }

    fn parseBasicString(p: *Parser) ParseError![]const u8 {
        // opening quote already consumed
        var buf: std.ArrayList(u8) = .empty;
        while (!p.eof()) {
            const c = p.src[p.pos];
            if (c == '"') {
                p.advance();
                return try buf.toOwnedSlice(p.alloc);
            }
            if (c == '\n') return p.fail("unterminated string");
            if (c == '\\') {
                p.advance();
                if (p.eof()) return p.fail("unterminated escape");
                const e = p.src[p.pos];
                p.advance();
                const out: u8 = switch (e) {
                    '"' => '"',
                    '\\' => '\\',
                    'n' => '\n',
                    'r' => '\r',
                    't' => '\t',
                    'b' => 0x08,
                    'f' => 0x0c,
                    else => return p.fail("unsupported string escape"),
                };
                try buf.append(p.alloc, out);
            } else {
                try buf.append(p.alloc, c);
                p.advance();
            }
        }
        return p.fail("unterminated string");
    }

    fn parseLiteralString(p: *Parser) ParseError![]const u8 {
        const start = p.pos;
        while (!p.eof() and p.src[p.pos] != '\'') {
            if (p.src[p.pos] == '\n') return p.fail("unterminated string");
            p.pos += 1;
        }
        if (p.eof()) return p.fail("unterminated string");
        const out = p.src[start..p.pos];
        p.advance();
        return out;
    }

    fn parseSimpleKey(p: *Parser) ParseError![]const u8 {
        p.skipInlineSpace();
        const c = p.peek() orelse return p.fail("expected key");
        if (c == '"') {
            p.advance();
            return p.parseBasicString();
        }
        if (c == '\'') {
            p.advance();
            return p.parseLiteralString();
        }
        const start = p.pos;
        while (!p.eof() and isBareKeyChar(p.src[p.pos])) p.pos += 1;
        if (p.pos == start) return p.fail("expected key");
        return p.src[start..p.pos];
    }

    fn parseKeyPath(p: *Parser, stop: u8) ParseError![]const []const u8 {
        var keys: std.ArrayList([]const u8) = .empty;
        while (true) {
            const key = try p.parseSimpleKey();
            try keys.append(p.alloc, key);
            p.skipInlineSpace();
            const c = p.peek() orelse return p.fail("unexpected end of input");
            if (c == '.') {
                p.advance();
                continue;
            }
            if (c == stop) break;
            return p.fail("expected '.' or separator");
        }
        return try keys.toOwnedSlice(p.alloc);
    }

    fn parseArray(p: *Parser) ParseError!Value {
        // '[' consumed
        var items: std.ArrayList(Value) = .empty;
        while (true) {
            p.skipIgnorable();
            const c = p.peek() orelse return p.fail("unterminated array");
            if (c == ']') {
                p.advance();
                break;
            }
            const v = try p.parseValue();
            try items.append(p.alloc, v);
            p.skipIgnorable();
            const sep = p.peek() orelse return p.fail("unterminated array");
            if (sep == ',') {
                p.advance();
                continue;
            }
            if (sep == ']') {
                p.advance();
                break;
            }
            return p.fail("expected ',' or ']' in array");
        }
        return .{ .array = try items.toOwnedSlice(p.alloc) };
    }

    fn parseInlineTable(p: *Parser) ParseError!Value {
        // '{' consumed
        var table: Table = .empty;
        while (true) {
            p.skipInlineSpace();
            const c = p.peek() orelse return p.fail("unterminated inline table");
            if (c == '}') {
                p.advance();
                break;
            }
            const path = try p.parseKeyPath('=');
            p.advance(); // '='
            const v = try p.parseValue();
            try insertPath(p.alloc, &table, path, v);
            p.skipInlineSpace();
            const sep = p.peek() orelse return p.fail("unterminated inline table");
            if (sep == ',') {
                p.advance();
                continue;
            }
            if (sep == '}') {
                p.advance();
                break;
            }
            return p.fail("expected ',' or '}' in inline table");
        }
        return .{ .table = table };
    }

    fn parseValue(p: *Parser) ParseError!Value {
        p.skipInlineSpace();
        const c = p.peek() orelse return p.fail("expected value");
        switch (c) {
            '"' => {
                p.advance();
                return .{ .string = try p.parseBasicString() };
            },
            '\'' => {
                p.advance();
                return .{ .string = try p.parseLiteralString() };
            },
            '[' => {
                p.advance();
                return p.parseArray();
            },
            '{' => {
                p.advance();
                return p.parseInlineTable();
            },
            else => {
                const start = p.pos;
                while (!p.eof()) {
                    const ch = p.src[p.pos];
                    if (ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n' or ch == ',' or ch == ']' or ch == '}' or ch == '#') break;
                    p.pos += 1;
                }
                const tok = p.src[start..p.pos];
                if (tok.len == 0) return p.fail("expected value");
                if (std.mem.eql(u8, tok, "true")) return .{ .boolean = true };
                if (std.mem.eql(u8, tok, "false")) return .{ .boolean = false };
                const n = std.fmt.parseInt(i64, tok, 10) catch return p.fail("unsupported value");
                return .{ .integer = n };
            },
        }
    }

    fn ensureTablePath(alloc: Allocator, root: *Table, path: []const []const u8) ParseError!*Table {
        var cur = root;
        for (path) |key| {
            const gop = try cur.getOrPut(alloc, key);
            if (!gop.found_existing) {
                gop.value_ptr.* = .{ .table = .empty };
            } else if (gop.value_ptr.* != .table) {
                return error.Syntax;
            }
            cur = &gop.value_ptr.table;
        }
        return cur;
    }

    fn insertPath(alloc: Allocator, root: *Table, path: []const []const u8, value: Value) ParseError!void {
        if (path.len == 0) return error.Syntax;
        var cur = root;
        for (path[0 .. path.len - 1]) |key| {
            const gop = try cur.getOrPut(alloc, key);
            if (!gop.found_existing) {
                gop.value_ptr.* = .{ .table = .empty };
            } else if (gop.value_ptr.* != .table) {
                return error.Syntax;
            }
            cur = &gop.value_ptr.table;
        }
        try cur.put(alloc, path[path.len - 1], value);
    }

    pub fn parseDocument(p: *Parser) ParseError!Table {
        var root: Table = .empty;
        var current: *Table = &root;
        while (true) {
            p.skipIgnorable();
            if (p.eof()) break;
            if (p.src[p.pos] == '[') {
                p.advance();
                if (p.peek() == '[') return p.fail("arrays of tables are not supported");
                const path = try p.parseKeyPath(']');
                try p.expect(']');
                current = try ensureTablePath(p.alloc, &root, path);
                // rest of line must be empty or comment
                p.skipInlineSpace();
                if (p.peek()) |c| {
                    if (c == '#') {
                        while (!p.eof() and p.src[p.pos] != '\n') p.pos += 1;
                    } else if (c != '\n' and c != '\r') return p.fail("unexpected text after table header");
                }
            } else {
                const path = try p.parseKeyPath('=');
                try p.expect('=');
                const v = try p.parseValue();
                try insertPath(p.alloc, current, path, v);
                p.skipInlineSpace();
                if (p.peek()) |c| {
                    if (c == '#') {
                        while (!p.eof() and p.src[p.pos] != '\n') p.pos += 1;
                    } else if (c != '\n' and c != '\r') return p.fail("unexpected text after value");
                }
            }
        }
        return root;
    }
};

/// Parses TOML text. All returned memory belongs to `alloc` (use an arena).
pub fn parse(alloc: Allocator, src: []const u8) ParseError!Table {
    var p = Parser{ .src = src, .alloc = alloc };
    return p.parseDocument() catch |err| return err;
}

/// Error reporting variant: fills `diag` with a friendly message and line.
pub fn parseWithDiag(alloc: Allocator, src: []const u8, diag: *[]const u8) ParseError!Table {
    var p = Parser{ .src = src, .alloc = alloc };
    return p.parseDocument() catch |err| {
        if (err == error.Syntax) {
            diag.* = try std.fmt.allocPrint(alloc, "{s} (line {d})", .{ p.err_msg, p.err_line });
        }
        return err;
    };
}

pub fn stringify(alloc: Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(alloc, '"');
    for (s) |c| {
        switch (c) {
            '"' => try out.appendSlice(alloc, "\\\""),
            '\\' => try out.appendSlice(alloc, "\\\\"),
            '\n' => try out.appendSlice(alloc, "\\n"),
            '\r' => try out.appendSlice(alloc, "\\r"),
            '\t' => try out.appendSlice(alloc, "\\t"),
            else => try out.append(alloc, c),
        }
    }
    try out.append(alloc, '"');
    return out.toOwnedSlice(alloc);
}

fn isBareKeyChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-';
}

pub fn isBareKey(key: []const u8) bool {
    if (key.len == 0) return false;
    for (key) |c| {
        if (!isBareKeyChar(c)) return false;
    }
    return true;
}

pub fn formatKey(alloc: Allocator, key: []const u8) ![]const u8 {
    if (isBareKey(key)) return key;
    return stringify(alloc, key);
}

// ---- typed helpers --------------------------------------------------------

pub fn getTable(t: *const Table, key: []const u8) ?*const Table {
    const v = t.getPtr(key) orelse return null;
    return switch (v.*) {
        .table => |*tbl| tbl,
        else => null,
    };
}

pub fn getString(t: *const Table, key: []const u8) ?[]const u8 {
    const v = t.getPtr(key) orelse return null;
    return switch (v.*) {
        .string => |s| s,
        else => null,
    };
}

pub fn getInt(t: *const Table, key: []const u8) ?i64 {
    const v = t.getPtr(key) orelse return null;
    return switch (v.*) {
        .integer => |n| n,
        else => null,
    };
}

pub fn getBool(t: *const Table, key: []const u8) ?bool {
    const v = t.getPtr(key) orelse return null;
    return switch (v.*) {
        .boolean => |b| b,
        else => null,
    };
}

pub fn getArray(t: *const Table, key: []const u8) ?[]const Value {
    const v = t.getPtr(key) orelse return null;
    return switch (v.*) {
        .array => |a| a,
        else => null,
    };
}

pub fn getStringArray(alloc: Allocator, t: *const Table, key: []const u8) !?[]const []const u8 {
    const arr = getArray(t, key) orelse return null;
    var out: std.ArrayList([]const u8) = .empty;
    for (arr) |item| {
        switch (item) {
            .string => |s| try out.append(alloc, s),
            else => return error.Syntax,
        }
    }
    return try out.toOwnedSlice(alloc);
}

test "parse basic manifest" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const doc = try parse(arena,
        \\# comment
        \\[project]
        \\name = "bones-engine"
        \\version = "0.1.0"
        \\
        \\[dependencies]
        \\zig = "0.17.1"
        \\lib = { git = "https://example.com/lib", rev = "v1" }
        \\deps = ["a", "b"]
        \\num = 3
        \\flag = true
    );
    const project = getTable(&doc, "project").?;
    try std.testing.expectEqualStrings("bones-engine", getString(project, "name").?);
    const deps = getTable(&doc, "dependencies").?;
    try std.testing.expectEqualStrings("0.17.1", getString(deps, "zig").?);
    const lib = getTable(deps, "lib").?;
    try std.testing.expectEqualStrings("https://example.com/lib", getString(lib, "git").?);
    const arr = try getStringArray(arena, deps, "deps");
    try std.testing.expectEqual(@as(usize, 2), arr.?.len);
    try std.testing.expectEqual(@as(i64, 3), getInt(deps, "num").?);
    try std.testing.expect(getBool(deps, "flag").?);
}

test "parse nested registry style" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const doc = try parse(arena,
        \\[packages.zig]
        \\description = "toolchain"
        \\
        \\[packages.zig.versions."0.17.1"]
        \\deps = []
        \\
        \\[packages.zig.versions."0.17.1".platforms.linux-x86_64]
        \\url = "https://example.com/zig.tar.xz"
        \\sha256 = "abc"
        \\strip = 1
        \\bins = ["zig"]
    );
    const packages = getTable(&doc, "packages").?;
    const zig = getTable(packages, "zig").?;
    const versions = getTable(zig, "versions").?;
    const ver = getTable(versions, "0.17.1").?;
    const platforms = getTable(ver, "platforms").?;
    const linux = getTable(platforms, "linux-x86_64").?;
    try std.testing.expectEqualStrings("abc", getString(linux, "sha256").?);
    try std.testing.expectEqual(@as(i64, 1), getInt(linux, "strip").?);
}
