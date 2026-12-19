const std = @import("std");

test {
    _ = @import("toml.zig");
    _ = @import("semver.zig");
    _ = @import("manifest.zig");
    _ = @import("lockfile.zig");
    _ = @import("registry.zig");
    _ = @import("progress.zig");
    _ = @import("hash.zig");
    _ = @import("resolver.zig");
    _ = @import("util.zig");
    _ = @import("store.zig");
}
