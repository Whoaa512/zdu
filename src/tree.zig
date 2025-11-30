const std = @import("std");

pub const Flags = packed struct {
    read_error: bool = false,
    excluded: bool = false,
    symlink: bool = false,
    hardlink: bool = false,
};

pub const DirNode = struct {
    name: []const u8,
    size: u64,
    apparent_size: u64,
    item_count: u64,
    mtime: i128,
    flags: Flags,
    parent: ?*DirNode,
    children: std.ArrayList(*DirNode),
    is_dir: bool,

    pub fn init(allocator: std.mem.Allocator, name: []const u8, is_dir: bool) DirNode {
        return .{
            .name = name,
            .size = 0,
            .apparent_size = 0,
            .item_count = 0,
            .mtime = 0,
            .flags = .{},
            .parent = null,
            .children = std.ArrayList(*DirNode).init(allocator),
            .is_dir = is_dir,
        };
    }

    pub fn deinit(self: *DirNode, allocator: std.mem.Allocator) void {
        for (self.children.items) |child| {
            child.deinit(allocator);
            allocator.destroy(child);
        }
        self.children.deinit();
        allocator.free(self.name);
    }

    pub fn getPath(self: *const DirNode, allocator: std.mem.Allocator) ![]const u8 {
        var parts = std.ArrayList([]const u8).init(allocator);
        defer parts.deinit();

        var current: ?*const DirNode = self;
        while (current) |node| {
            try parts.append(node.name);
            current = node.parent;
        }

        std.mem.reverse([]const u8, parts.items);
        return std.mem.join(allocator, "/", parts.items);
    }

    pub fn sortChildren(self: *DirNode, mode: SortMode) void {
        switch (mode) {
            .size => std.mem.sort(*DirNode, self.children.items, {}, struct {
                fn f(_: void, a: *DirNode, b: *DirNode) bool {
                    return a.size > b.size;
                }
            }.f),
            .name => std.mem.sort(*DirNode, self.children.items, {}, struct {
                fn f(_: void, a: *DirNode, b: *DirNode) bool {
                    return std.mem.lessThan(u8, a.name, b.name);
                }
            }.f),
            .count => std.mem.sort(*DirNode, self.children.items, {}, struct {
                fn f(_: void, a: *DirNode, b: *DirNode) bool {
                    return a.item_count > b.item_count;
                }
            }.f),
            .mtime => std.mem.sort(*DirNode, self.children.items, {}, struct {
                fn f(_: void, a: *DirNode, b: *DirNode) bool {
                    return a.mtime > b.mtime;
                }
            }.f),
        }
    }

    pub fn toJson(self: *const DirNode, allocator: std.mem.Allocator) ![]const u8 {
        var buf = std.ArrayList(u8).init(allocator);
        errdefer buf.deinit();
        const writer = buf.writer();
        try writeJson(self, writer);
        return buf.toOwnedSlice();
    }

    fn writeJson(node: *const DirNode, writer: anytype) !void {
        try writer.writeByte('{');
        try writer.print("\"name\":\"{s}\",\"size\":{d},\"apparent_size\":{d},\"is_dir\":{}", .{
            node.name,
            node.size,
            node.apparent_size,
            node.is_dir,
        });

        if (node.children.items.len > 0) {
            try writer.writeAll(",\"children\":[");
            for (node.children.items, 0..) |child, i| {
                if (i > 0) try writer.writeByte(',');
                try writeJson(child, writer);
            }
            try writer.writeByte(']');
        }

        try writer.writeByte('}');
    }
};

pub const SortMode = enum { size, name, count, mtime };
