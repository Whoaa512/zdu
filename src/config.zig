const std = @import("std");

pub const Config = struct {
    path: []const u8,
    excludes: std.ArrayList([]const u8),
    stay_on_fs: bool = false,
    extended_info: bool = false,
    read_only: bool = false,
    si_units: bool = false,
    export_path: ?[]const u8 = null,

    pub fn init(allocator: std.mem.Allocator) Config {
        return .{
            .path = ".",
            .excludes = std.ArrayList([]const u8).init(allocator),
        };
    }

    pub fn deinit(self: *Config) void {
        self.excludes.deinit();
    }
};
