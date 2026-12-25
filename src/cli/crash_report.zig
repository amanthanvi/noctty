const std = @import("std");
const Allocator = std.mem.Allocator;
const args = @import("args.zig");
const actionpkg = @import("action.zig");
const Config = @import("../config.zig").Config;
const crash = @import("../crash/main.zig");
const global = @import("../global.zig");

pub const Options = struct {
    pub fn deinit(self: Options) void {
        _ = self;
    }

    /// Enables "-h" and "--help" to work.
    pub fn help(self: Options) !void {
        _ = self;
        return actionpkg.help_error;
    }
};

/// The `crash-report` command lists locally stored crash reports.
///
/// When executed without any arguments, this will list existing crash reports.
pub fn run(alloc_gpa: Allocator) !u8 {
    // Use an arena for the whole command to avoid manual memory management.
    var arena = std.heap.ArenaAllocator.init(alloc_gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    var opts: Options = .{};
    defer opts.deinit();

    {
        var iter = try args.argsIterator(alloc_gpa, global.args());
        defer iter.deinit();
        try args.parse(Options, alloc_gpa, &opts, &iter);
    }

    var buffer: [1024]u8 = undefined;
    var stdout_file: std.Io.File = .stdout();
    var stdout_writer = stdout_file.writerStreaming(global.io(), &buffer);
    const stdout = &stdout_writer.interface;

    var environ_map = try global.environMap();
    defer environ_map.deinit();
    const result = runInner(global.io(), alloc, &environ_map, &stdout_file, stdout);
    stdout.flush() catch {};
    return result;
}

fn runInner(
    io: std.Io,
    alloc: Allocator,
    environ_map: *const std.process.Environ.Map,
    stdout_file: *std.Io.File,
    stdout: *std.Io.Writer,
) !u8 {
    var reports: std.ArrayList(crash.Report) = .empty;
    errdefer reports.deinit(alloc);

    try appendReports(io, alloc, &reports, try crash.defaultDir(io, alloc, environ_map));
    try appendReports(io, alloc, &reports, try crash.legacyForkDir(io, alloc, environ_map));

    // If we have no reports, then we're done. If we have a tty then we
    // print a message, otherwise we do nothing.
    if (reports.items.len == 0) {
        if (try stdout_file.isTty(global.io())) {
            try stdout.writeAll("No crash reports! 👻\n");
        }
        return 0;
    }

    std.mem.sort(crash.Report, reports.items, {}, lt);

    for (reports.items) |report| {
        var buf: [128]u8 = undefined;
        const now = std.Io.Timestamp.now(global.io(), .real).toNanoseconds();
        const since: []const u8 = if (report.mtime) |mtime| s: {
            const diff = now - mtime;
            if (diff <= 0) break :s "now";
            const d = Config.Duration{ .duration = @intCast(diff) };
            break :s try std.mem.print(&buf, "{f} ago", .{d.round(std.time.ns_per_s)});
        } else "time unknown";
        try stdout.print("{s} ({s})\n", .{ report.name, since });
    }

    return 0;
}

fn lt(_: void, lhs: crash.Report, rhs: crash.Report) bool {
    return (lhs.mtime orelse 0) > (rhs.mtime orelse 0);
}

fn appendReports(
    io: std.Io,
    alloc: Allocator,
    reports: *std.ArrayList(crash.Report),
    crash_dir: crash.Dir,
) !void {
    var it = try crash_dir.iterator(io);
    while (try it.next(io)) |report| try reports.append(alloc, .{
        .name = try alloc.dupe(u8, report.name),
        .mtime = report.mtime,
    });
}
