const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const util = @import("util.zig");
const hash = @import("hash.zig");
const cli = @import("cli.zig");

pub const GitResult = struct {
    commit: []const u8,
    tree_hash: []const u8,
    store_path: []const u8,
};

pub const Store = struct {
    io: Io,
    gpa: Allocator,
    arena: Allocator,
    data_dir: []const u8,
    cache_dir: []const u8,
    ui: *const cli.Ui,

    pub fn storeRoot(self: *const Store) ![]const u8 {
        return util.join(self.arena, &.{ self.data_dir, "store" });
    }

    pub fn storeDirFor(self: *const Store, sha: []const u8) ![]const u8 {
        return util.join(self.arena, &.{ self.data_dir, "store", sha });
    }

    fn tmpRoot(self: *const Store) ![]const u8 {
        const root = try util.join(self.arena, &.{ self.cache_dir, "tmp" });
        try util.mkdirp(self.io, root);
        return root;
    }

    pub fn ensureUrl(self: *Store, url: []const u8, expected_sha: []const u8, strip: u32, label: []const u8) ![]const u8 {
        const io = self.io;
        const ui = self.ui;
        const sha_lower = try asciiLower(self.arena, expected_sha);
        const store_dir = try self.storeDirFor(sha_lower);
        if (util.isDir(io, store_dir)) {
            try ui.note("cached  {s}", .{label});
            return store_dir;
        }

        try util.mkdirp(io, try self.storeRoot());
        const tmp_root = try self.tmpRoot();
        const dl = try util.tempPath(self.arena, io, tmp_root, "download");

        try ui.step("fetch   {s}", .{label});
        util.download(io, self.gpa, url, dl, ui.progress, label) catch |err| {
            util.removeTree(io, dl);
            switch (err) {
                error.HttpStatus => try ui.errorMsg("download failed for {s} (non-2xx HTTP status)", .{label}),
                else => try ui.errorMsg("download failed for {s}: {s}", .{ label, @errorName(err) }),
            }
            return error.Reported;
        };
        errdefer util.removeTree(io, dl);

        const actual_sha = hash.sha256File(io, self.gpa, dl) catch |err| {
            try ui.errorMsg("cannot hash downloaded file: {s}", .{@errorName(err)});
            return error.Reported;
        };
        if (!std.ascii.eqlIgnoreCase(&actual_sha, expected_sha)) {
            try ui.errorMsg("checksum mismatch for {s}", .{label});
            try ui.rawErr("    expected: {s}\n    actual:   {s}\n", .{ sha_lower, actual_sha[0..] });
            return error.Reported;
        }

        const tmp_final = try util.tempPath(self.arena, io, tmp_root, "extract");
        try util.mkdirp(io, tmp_final);
        errdefer util.removeTree(io, tmp_final);

        try ui.step("extract {s}", .{label});
        extractArchive(self.arena, io, self.gpa, dl, url, tmp_final, strip, ui) catch |err| {
            if (err != error.Reported) {
                try ui.errorMsg("failed to extract {s}: {s}", .{ label, @errorName(err) });
            }
            return error.Reported;
        };
        util.removeTree(io, dl);

        if (util.isDir(io, store_dir)) {
            util.removeTree(io, tmp_final);
        } else {
            const cwd = Io.Dir.cwd();
            cwd.rename(tmp_final, cwd, store_dir, io) catch |err| {
                if (err == error.PathAlreadyExists) {
                    util.removeTree(io, tmp_final);
                } else {
                    try ui.errorMsg("cannot move package into store: {s}", .{@errorName(err)});
                    return error.Reported;
                }
            };
        }
        try ui.success("installed {s}", .{label});
        return store_dir;
    }

    pub fn ensureGit(self: *Store, url: []const u8, rev: ?[]const u8, expected_tree: ?[]const u8, label: []const u8) !GitResult {
        const io = self.io;
        const ui = self.ui;
        try util.mkdirp(io, try self.storeRoot());

        const tmp_root = try self.tmpRoot();
        const tmp = try util.tempPath(self.arena, io, tmp_root, "git");
        try ui.step("clone   {s}", .{label});
        const clone = util.runCapture(io, self.gpa, &.{ "git", "clone", "--quiet", url, tmp }, null) catch |err| {
            try ui.errorMsg("could not run git: {s}", .{@errorName(err)});
            return error.Reported;
        };
        defer self.gpa.free(clone.stdout);
        defer self.gpa.free(clone.stderr);
        if (!clone.term.success()) {
            util.removeTree(io, tmp);
            try ui.errorMsg("git clone failed for {s}: {s}", .{ label, std.mem.trim(u8, clone.stderr, " \r\n\t") });
            return error.Reported;
        }
        errdefer util.removeTree(io, tmp);

        if (rev) |r| {
            const co = util.runCapture(io, self.gpa, &.{ "git", "-C", tmp, "checkout", "--quiet", r }, null) catch |err| {
                try ui.errorMsg("could not run git: {s}", .{@errorName(err)});
                return error.Reported;
            };
            defer self.gpa.free(co.stdout);
            defer self.gpa.free(co.stderr);
            if (!co.term.success()) {
                try ui.errorMsg("cannot checkout '{s}' in {s}: {s}", .{ r, label, std.mem.trim(u8, co.stderr, " \r\n\t") });
                return error.Reported;
            }
        }

        const rev_res = util.runCapture(io, self.gpa, &.{ "git", "-C", tmp, "rev-parse", "HEAD" }, null) catch |err| {
            try ui.errorMsg("could not run git: {s}", .{@errorName(err)});
            return error.Reported;
        };
        defer self.gpa.free(rev_res.stdout);
        defer self.gpa.free(rev_res.stderr);
        if (!rev_res.term.success()) {
            try ui.errorMsg("cannot resolve commit for {s}", .{label});
            return error.Reported;
        }
        const commit = try self.arena.dupe(u8, std.mem.trim(u8, rev_res.stdout, " \r\n\t"));

        const git_dir = try util.join(self.arena, &.{ tmp, ".git" });
        util.removeTree(io, git_dir);

        try ui.step("hash    {s}", .{label});
        const tree_hash = hash.hashTree(self.arena, io, self.gpa, tmp) catch |err| {
            try ui.errorMsg("cannot hash package tree: {s}", .{@errorName(err)});
            return error.Reported;
        };
        if (expected_tree) |exp| {
            if (!std.ascii.eqlIgnoreCase(&tree_hash, exp)) {
                try ui.errorMsg("tree hash mismatch for {s}", .{label});
                try ui.rawErr("    expected: {s}\n    actual:   {s}\n", .{ exp, tree_hash[0..] });
                return error.Reported;
            }
        }

        const store_dir = try self.storeDirFor(&tree_hash);
        if (util.isDir(io, store_dir)) {
            util.removeTree(io, tmp);
            try ui.note("cached  {s}", .{label});
        } else {
            try util.mkdirp(io, try self.storeRoot());
            const cwd = Io.Dir.cwd();
            cwd.rename(tmp, cwd, store_dir, io) catch |err| {
                if (err == error.PathAlreadyExists) {
                    util.removeTree(io, tmp);
                } else {
                    try ui.errorMsg("cannot move package into store: {s}", .{@errorName(err)});
                    return error.Reported;
                }
            };
            try ui.success("installed {s}", .{label});
        }
        return .{
            .commit = commit,
            .tree_hash = try self.arena.dupe(u8, &tree_hash),
            .store_path = store_dir,
        };
    }
};

fn asciiLower(arena: Allocator, s: []const u8) ![]const u8 {
    const out = try arena.alloc(u8, s.len);
    for (s, 0..) |c, i| out[i] = std.ascii.toLower(c);
    return out;
}

fn stripQuery(url: []const u8) []const u8 {
    if (std.mem.indexOfAny(u8, url, "?#")) |idx| return url[0..idx];
    return url;
}

fn baseName(url: []const u8) []const u8 {
    const clean = stripQuery(url);
    if (std.mem.lastIndexOfScalar(u8, clean, '/')) |idx| return clean[idx + 1 ..];
    return clean;
}

fn extractArchive(arena: Allocator, io: Io, gpa: Allocator, archive_path: []const u8, url: []const u8, dest_dir: []const u8, strip: u32, ui: *const cli.Ui) !void {
    const clean = stripQuery(url);
    const cwd = Io.Dir.cwd();

    const is_tar_xz = std.mem.endsWith(u8, clean, ".tar.xz") or std.mem.endsWith(u8, clean, ".txz");
    const is_tar_gz = std.mem.endsWith(u8, clean, ".tar.gz") or std.mem.endsWith(u8, clean, ".tgz");
    const is_tar = std.mem.endsWith(u8, clean, ".tar");
    const is_zip = std.mem.endsWith(u8, clean, ".zip");

    if (is_tar_xz or is_tar_gz or is_tar or is_zip) {
        var file = try cwd.openFile(io, archive_path, .{});
        defer file.close(io);
        var fbuf: [64 * 1024]u8 = undefined;
        var file_reader = file.reader(io, &fbuf);

        var dest = try cwd.openDir(io, dest_dir, .{});
        defer dest.close(io);

        if (is_tar_xz) {
            const xz_buf = gpa.alloc(u8, 64 * 1024) catch return error.OutOfMemory;
            var decomp = std.compress.xz.Decompress.init(&file_reader.interface, gpa, xz_buf) catch |err| {
                gpa.free(xz_buf);
                return err;
            };
            defer decomp.deinit();
            try std.tar.extract(io, dest, &decomp.reader, .{ .strip_components = strip });
            return;
        }
        if (is_tar_gz) {
            var flate_buf: [std.compress.flate.max_window_len]u8 = undefined;
            var decomp = std.compress.flate.Decompress.init(&file_reader.interface, .gzip, &flate_buf);
            try std.tar.extract(io, dest, &decomp.reader, .{ .strip_components = strip });
            return;
        }
        if (is_tar) {
            try std.tar.extract(io, dest, &file_reader.interface, .{ .strip_components = strip });
            return;
        }
        if (is_zip) {
            // Extract into a scratch dir then copy with the requested strip.
            const raw_dir = try std.fmt.allocPrint(arena, "{s}.raw", .{dest_dir});
            try util.mkdirp(io, raw_dir);
            defer util.removeTree(io, raw_dir);
            var raw_handle = try cwd.openDir(io, raw_dir, .{});
            defer raw_handle.close(io);
            try std.zip.extract(raw_handle, &file_reader, .{});
            try util.copyTreeStrip(arena, io, raw_dir, dest_dir, strip);
            return;
        }
    }

    // Unrecognized archive: treat as a single file placed in the store dir.
    const name = baseName(url);
    if (name.len == 0) return error.UnsupportedArchive;
    const dst = try util.join(arena, &.{ dest_dir, name });
    try cwd.copyFile(archive_path, cwd, dst, io, .{ .replace = true });
    if (@import("builtin").os.tag != .windows) {
        if (cwd.openFile(io, dst, .{})) |f| {
            defer f.close(io);
            f.setPermissions(io, .fromMode(0o755)) catch {};
        } else |_| {}
    }
    _ = ui;
}
