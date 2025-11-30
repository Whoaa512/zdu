const std = @import("std");
const config = @import("config.zig");
const tree = @import("tree.zig");
const scanner = @import("scanner.zig");

const Config = config.Config;
const DirNode = tree.DirNode;
const Scanner = scanner.Scanner;

const Term = struct {
    tty: std.fs.File,
    orig_termios: ?std.posix.termios,
    width: u16,
    height: u16,
    is_tty: bool,

    pub fn init() Term {
        const tty = std.io.getStdIn();
        if (!std.posix.isatty(tty.handle)) {
            return .{
                .tty = tty,
                .orig_termios = null,
                .width = 80,
                .height = 24,
                .is_tty = false,
            };
        }
        const orig = std.posix.tcgetattr(tty.handle) catch {
            return .{
                .tty = tty,
                .orig_termios = null,
                .width = 80,
                .height = 24,
                .is_tty = false,
            };
        };
        var raw = orig;
        raw.lflag.ECHO = false;
        raw.lflag.ICANON = false;
        raw.lflag.ISIG = false;
        raw.cc[@intFromEnum(std.posix.V.MIN)] = 0;
        raw.cc[@intFromEnum(std.posix.V.TIME)] = 1;
        std.posix.tcsetattr(tty.handle, .NOW, raw) catch {};

        return .{
            .tty = tty,
            .orig_termios = orig,
            .width = 80,
            .height = 24,
            .is_tty = true,
        };
    }

    pub fn deinit(self: *Term) void {
        if (self.orig_termios) |orig| {
            std.posix.tcsetattr(self.tty.handle, .NOW, orig) catch {};
        }
    }

    pub fn readKey(self: *Term) ?u8 {
        if (!self.is_tty) return 'q';
        var buf: [1]u8 = undefined;
        const n = self.tty.read(&buf) catch return null;
        if (n == 0) return null;
        return buf[0];
    }
};

const App = struct {
    allocator: std.mem.Allocator,
    term: Term,
    stdout: std.fs.File.Writer,
    root: *DirNode,
    current: *DirNode,
    cursor: usize,
    scroll: usize,
    show_apparent: bool,
    quit: bool,
    cfg: *const Config,

    pub fn init(allocator: std.mem.Allocator, root: *DirNode, cfg: *const Config) App {
        return .{
            .allocator = allocator,
            .term = Term.init(),
            .stdout = std.io.getStdOut().writer(),
            .root = root,
            .current = root,
            .cursor = 0,
            .scroll = 0,
            .show_apparent = false,
            .quit = false,
            .cfg = cfg,
        };
    }

    pub fn deinit(self: *App) void {
        self.term.deinit();
        self.stdout.print("\x1b[?25h\x1b[?1049l", .{}) catch {};
    }

    pub fn run(self: *App) !void {
        try self.stdout.print("\x1b[?1049h\x1b[?25l", .{});

        while (!self.quit) {
            try self.draw();
            if (self.term.readKey()) |key| {
                self.handleKey(key);
            }
        }
    }

    fn handleKey(self: *App, key: u8) void {
        switch (key) {
            'q' => self.quit = true,
            'j' => {
                if (self.cursor < self.current.children.items.len -| 1) {
                    self.cursor += 1;
                }
            },
            'k' => {
                if (self.cursor > 0) {
                    self.cursor -= 1;
                }
            },
            'l', '\r' => {
                if (self.current.children.items.len > 0) {
                    const selected = self.current.children.items[self.cursor];
                    if (selected.is_dir) {
                        self.current = selected;
                        self.cursor = 0;
                        self.scroll = 0;
                    }
                }
            },
            'h' => {
                if (self.current.parent) |parent| {
                    self.current = parent;
                    self.cursor = 0;
                    self.scroll = 0;
                }
            },
            'a' => self.show_apparent = !self.show_apparent,
            's' => self.current.sortChildren(.size),
            'n' => self.current.sortChildren(.name),
            'd' => {
                if (!self.cfg.read_only and self.current.children.items.len > 0) {
                    self.deleteSelected() catch {};
                }
            },
            else => {},
        }
    }

    fn deleteSelected(self: *App) !void {
        const selected = self.current.children.items[self.cursor];
        const path = try selected.getPath(self.allocator);
        defer self.allocator.free(path);

        try self.stdout.print("\x1b[{d};1H\x1b[KDelete {s}? (y/N) ", .{ self.term.height, path });

        if (self.term.readKey()) |key| {
            if (key == 'y' or key == 'Y') {
                if (selected.is_dir) {
                    std.fs.cwd().deleteTree(path) catch |err| {
                        try self.stdout.print("Error: {}", .{err});
                        return;
                    };
                } else {
                    std.fs.cwd().deleteFile(path) catch |err| {
                        try self.stdout.print("Error: {}", .{err});
                        return;
                    };
                }
                self.current.size -= selected.size;
                self.current.item_count -= selected.item_count;
                _ = self.current.children.orderedRemove(self.cursor);
                selected.deinit(self.allocator);
                self.allocator.destroy(selected);
                if (self.cursor >= self.current.children.items.len and self.cursor > 0) {
                    self.cursor -= 1;
                }
            }
        }
    }

    fn draw(self: *App) !void {
        try self.stdout.print("\x1b[H\x1b[J", .{});

        const path = try self.current.getPath(self.allocator);
        defer self.allocator.free(path);

        const total_size = formatSize(self.allocator, self.current.size, self.cfg.si_units);
        defer self.allocator.free(total_size);

        try self.stdout.print("--- {s} [{s}, {d} items] ---\n\n", .{
            path,
            total_size,
            self.current.item_count,
        });
        try self.stdout.print("    Size  Name\n", .{});

        const max_rows: usize = 20;
        const items = self.current.children.items;

        if (self.cursor >= self.scroll + max_rows) {
            self.scroll = self.cursor - max_rows + 1;
        } else if (self.cursor < self.scroll) {
            self.scroll = self.cursor;
        }

        var i: usize = self.scroll;
        while (i < items.len and i < self.scroll + max_rows) : (i += 1) {
            const item = items[i];
            const size = if (self.show_apparent) item.apparent_size else item.size;
            const size_str = formatSize(self.allocator, size, self.cfg.si_units);
            defer self.allocator.free(size_str);

            const pct = if (self.current.size > 0)
                @as(f32, @floatFromInt(item.size)) / @as(f32, @floatFromInt(self.current.size)) * 100
            else
                0;

            const bar = makeBar(self.allocator, pct, 10) catch "??????????";
            defer if (bar.len > 0 and bar[0] != '?') self.allocator.free(bar);

            if (i == self.cursor) {
                try self.stdout.print("\x1b[7m", .{});
            }

            const suffix: []const u8 = if (item.flags.symlink)
                "@"
            else if (item.is_dir)
                "/"
            else
                "";

            try self.stdout.print("{s: >8}  {s} {s}{s}\x1b[0m\n", .{ size_str, bar, item.name, suffix });
        }

        if (items.len == 0) {
            try self.stdout.print("  (empty)\n", .{});
        }

        try self.stdout.print("\nq:quit j/k:nav l/h:enter/back s:size n:name a:apparent d:delete\n", .{});
    }
};

fn formatSize(allocator: std.mem.Allocator, size: u64, si: bool) []const u8 {
    const divisor: f64 = if (si) 1000 else 1024;
    const units = if (si)
        [_][]const u8{ "B", "kB", "MB", "GB", "TB", "PB" }
    else
        [_][]const u8{ "B", "K", "M", "G", "T", "P" };

    var s: f64 = @floatFromInt(size);
    var unit_idx: usize = 0;

    while (s >= divisor and unit_idx < units.len - 1) {
        s /= divisor;
        unit_idx += 1;
    }

    return std.fmt.allocPrint(allocator, "{d:.1}{s}", .{ s, units[unit_idx] }) catch "???";
}

fn makeBar(allocator: std.mem.Allocator, pct: f32, width: usize) ![]const u8 {
    var buf = try allocator.alloc(u8, width);
    const filled: usize = @intFromFloat(pct / 100 * @as(f32, @floatFromInt(width)));
    for (0..width) |i| {
        buf[i] = if (i < filled) '#' else '.';
    }
    return buf;
}

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var cfg = Config.init(allocator);
    defer cfg.deinit();

    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-x")) {
            cfg.stay_on_fs = true;
        } else if (std.mem.eql(u8, arg, "-e")) {
            cfg.extended_info = true;
        } else if (std.mem.eql(u8, arg, "-r")) {
            cfg.read_only = true;
        } else if (std.mem.eql(u8, arg, "--si")) {
            cfg.si_units = true;
        } else if (std.mem.eql(u8, arg, "--exclude")) {
            i += 1;
            if (i < args.len) {
                try cfg.excludes.append(args[i]);
            }
        } else if (std.mem.eql(u8, arg, "-o")) {
            i += 1;
            if (i < args.len) {
                cfg.export_path = args[i];
            }
        } else if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            const stdout = std.io.getStdOut().writer();
            try stdout.print(
                \\zdu - Zig Disk Usage
                \\
                \\Usage: zdu [OPTIONS] [PATH]
                \\
                \\Options:
                \\  -x          Stay on same filesystem
                \\  -e          Extended info (show mtime)
                \\  -r          Read-only mode (no delete)
                \\  --si        Use SI units (1000) vs binary (1024)
                \\  --exclude   Exclude pattern (can repeat)
                \\  -o FILE     Export to JSON
                \\  -h, --help  Show this help
                \\
                \\Keys:
                \\  q           Quit
                \\  j/k         Navigate down/up
                \\  l/Enter     Enter directory
                \\  h           Go to parent
                \\  s           Sort by size
                \\  n           Sort by name
                \\  a           Toggle apparent/disk size
                \\  d           Delete selected (with confirm)
                \\
            , .{});
            return;
        } else if (arg[0] != '-') {
            cfg.path = arg;
        }
    }

    const stderr = std.io.getStdErr().writer();
    try stderr.print("Scanning {s}...\n", .{cfg.path});

    var s = Scanner.init(allocator, &cfg);
    const root = try s.scan(cfg.path);
    defer {
        root.deinit(allocator);
        allocator.destroy(root);
    }

    root.sortChildren(.size);

    if (cfg.export_path) |export_path| {
        const json = try root.toJson(allocator);
        defer allocator.free(json);

        const file = try std.fs.cwd().createFile(export_path, .{});
        defer file.close();

        try file.writeAll(json);
        try stderr.print("Exported to {s}\n", .{export_path});
        return;
    }

    var app = App.init(allocator, root, &cfg);
    defer app.deinit();

    try app.run();
}
