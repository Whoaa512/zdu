const std = @import("std");
const tree = @import("tree.zig");
const config = @import("config.zig");

const DirNode = tree.DirNode;
const Config = config.Config;

pub const Scanner = struct {
    allocator: std.mem.Allocator,
    cfg: *const Config,
    root_dev: ?std.posix.dev_t = null,

    pub fn init(allocator: std.mem.Allocator, cfg: *const Config) Scanner {
        return .{
            .allocator = allocator,
            .cfg = cfg,
        };
    }

    pub fn scan(self: *Scanner, path: []const u8) !*DirNode {
        const abs_path = try std.fs.cwd().realpathAlloc(self.allocator, path);
        defer self.allocator.free(abs_path);

        const name = try self.allocator.dupe(u8, std.fs.path.basename(abs_path));
        const root = try self.allocator.create(DirNode);

        var dir = std.fs.cwd().openDir(path, .{ .iterate = true }) catch {
            const stat = try std.fs.cwd().statFile(path);
            root.* = DirNode.init(self.allocator, name, false);
            root.apparent_size = stat.size;
            root.size = stat.size;
            root.mtime = stat.mtime;
            root.item_count = 1;
            return root;
        };
        defer dir.close();

        if (self.cfg.stay_on_fs) {
            const stat = try std.posix.fstat(dir.fd);
            self.root_dev = stat.dev;
        }

        root.* = DirNode.init(self.allocator, name, true);
        try self.scanDir(root, abs_path);
        return root;
    }

    fn scanDir(self: *Scanner, node: *DirNode, path: []const u8) !void {
        var dir = std.fs.cwd().openDir(path, .{ .iterate = true }) catch |err| {
            node.flags.read_error = true;
            std.debug.print("Error opening {s}: {}\n", .{ path, err });
            return;
        };
        defer dir.close();

        var iter = dir.iterate();
        while (try iter.next()) |entry| {
            if (self.matchesExclude(entry.name)) continue;

            const child_path = try std.fs.path.join(self.allocator, &.{ path, entry.name });
            defer self.allocator.free(child_path);

            const name = try self.allocator.dupe(u8, entry.name);
            const child = try self.allocator.create(DirNode);
            child.* = DirNode.init(self.allocator, name, entry.kind == .directory);
            child.parent = node;

            if (entry.kind == .sym_link) {
                child.flags.symlink = true;
                const stat = dir.statFile(entry.name) catch |err| {
                    std.debug.print("Error stat {s}: {}\n", .{ child_path, err });
                    child.flags.read_error = true;
                    try node.children.append(child);
                    continue;
                };
                child.apparent_size = 0;
                child.mtime = stat.mtime;
                child.size = 0;
                child.item_count = 1;
            } else if (entry.kind == .directory) {
                if (self.root_dev) |root_dev| {
                    var child_dir = std.fs.cwd().openDir(child_path, .{}) catch |err| {
                        std.debug.print("Error opening {s}: {}\n", .{ child_path, err });
                        child.flags.read_error = true;
                        try node.children.append(child);
                        continue;
                    };
                    defer child_dir.close();

                    const child_stat = std.posix.fstat(child_dir.fd) catch |err| {
                        std.debug.print("Error stat {s}: {}\n", .{ child_path, err });
                        child.flags.read_error = true;
                        try node.children.append(child);
                        continue;
                    };

                    if (child_stat.dev != root_dev) {
                        continue;
                    }
                }
                try self.scanDir(child, child_path);
            } else {
                const stat = dir.statFile(entry.name) catch |err| {
                    std.debug.print("Error stat {s}: {}\n", .{ child_path, err });
                    child.flags.read_error = true;
                    try node.children.append(child);
                    continue;
                };
                child.apparent_size = stat.size;
                child.mtime = stat.mtime;
                child.size = stat.size;
                child.item_count = 1;
            }

            try node.children.append(child);
            node.size += child.size;
            node.item_count += child.item_count;
        }

        node.item_count += 1;
    }

    fn matchesExclude(self: *Scanner, name: []const u8) bool {
        for (self.cfg.excludes.items) |pattern| {
            if (std.mem.eql(u8, name, pattern)) return true;
        }
        return false;
    }
};
