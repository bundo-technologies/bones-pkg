const std = @import("std");

pub const Version = struct {
    major: u64,
    minor: u64,
    patch: u64,

    pub fn order(a: Version, b: Version) std.math.Order {
        if (a.major != b.major) return std.math.order(a.major, b.major);
        if (a.minor != b.minor) return std.math.order(a.minor, b.minor);
        return std.math.order(a.patch, b.patch);
    }
};

pub fn parseVersion(s_in: []const u8) ?Version {
    var s = s_in;
    if (s.len > 0 and (s[0] == 'v' or s[0] == 'V')) {
        if (s.len > 1 and std.ascii.isDigit(s[1])) s = s[1..];
    }
    // Strip pre-release / build metadata for ordering.
    if (std.mem.indexOfAny(u8, s, "-+")) |idx| s = s[0..idx];
    var it = std.mem.splitScalar(u8, s, '.');
    const major_s = it.next() orelse return null;
    const minor_s = it.next() orelse return null;
    const patch_s = it.next() orelse "0";
    if (it.next() != null) return null;
    const major = std.fmt.parseInt(u64, major_s, 10) catch return null;
    const minor = std.fmt.parseInt(u64, minor_s, 10) catch return null;
    const patch = std.fmt.parseInt(u64, patch_s, 10) catch return null;
    return .{ .major = major, .minor = minor, .patch = patch };
}

/// Checks whether `version` satisfies `constraint`.
/// Supported: exact ("1.2.3"), "*", "x.*", "x.y.*", "^x.y.z", "~x.y.z", ">=x.y.z".
pub fn satisfies(version: []const u8, constraint_in: []const u8) bool {
    const constraint = std.mem.trim(u8, constraint_in, " \t\r\n");
    if (constraint.len == 0 or std.mem.eql(u8, constraint, "*")) return true;
    if (std.mem.eql(u8, version, constraint)) return true;
    const v = parseVersion(version) orelse return false;

    if (std.mem.startsWith(u8, constraint, ">=")) {
        const c = parseVersion(constraint[2..]) orelse return false;
        return v.order(c) != .lt;
    }
    if (std.mem.startsWith(u8, constraint, "^")) {
        const c = parseVersion(constraint[1..]) orelse return false;
        if (v.order(c) == .lt) return false;
        if (c.major > 0) return v.major == c.major;
        if (c.minor > 0) return v.major == 0 and v.minor == c.minor;
        return v.major == 0 and v.minor == 0 and v.patch == c.patch;
    }
    if (std.mem.startsWith(u8, constraint, "~")) {
        const c = parseVersion(constraint[1..]) orelse return false;
        if (v.order(c) == .lt) return false;
        return v.major == c.major and v.minor == c.minor;
    }
    if (std.mem.endsWith(u8, constraint, ".*")) {
        const prefix = constraint[0 .. constraint.len - 2];
        if (std.mem.indexOfScalar(u8, prefix, '.')) |dot| {
            const major = std.fmt.parseInt(u64, prefix[0..dot], 10) catch return false;
            const minor = std.fmt.parseInt(u64, prefix[dot + 1 ..], 10) catch return false;
            return v.major == major and v.minor == minor;
        }
        const major = std.fmt.parseInt(u64, prefix, 10) catch return false;
        return v.major == major;
    }
    if (std.mem.indexOfScalar(u8, constraint, '.')) |_| {
        // "1.2.*" style or just "1.2"
        var parts = std.mem.splitScalar(u8, constraint, '.');
        const major_s = parts.next().?;
        const minor_s = parts.next() orelse return false;
        const patch_s = parts.next();
        if (patch_s) |ps| {
            if (std.mem.eql(u8, ps, "*")) {
                const major = std.fmt.parseInt(u64, major_s, 10) catch return false;
                const minor = std.fmt.parseInt(u64, minor_s, 10) catch return false;
                return v.major == major and v.minor == minor;
            }
        }
    }
    const c = parseVersion(constraint) orelse return false;
    return v.order(c) == .eq;
}

test "semver satisfies" {
    try std.testing.expect(satisfies("1.2.3", "1.2.3"));
    try std.testing.expect(satisfies("1.2.3", "^1.0.0"));
    try std.testing.expect(!satisfies("2.0.0", "^1.0.0"));
    try std.testing.expect(satisfies("0.2.5", "^0.2.0"));
    try std.testing.expect(!satisfies("0.3.0", "^0.2.0"));
    try std.testing.expect(satisfies("1.2.9", "~1.2.0"));
    try std.testing.expect(!satisfies("1.3.0", "~1.2.0"));
    try std.testing.expect(satisfies("3.2.1", ">=2.0.0"));
    try std.testing.expect(satisfies("3.2.1", "3.*"));
    try std.testing.expect(satisfies("3.2.1", "3.2.*"));
    try std.testing.expect(satisfies("anything", "*"));
}
