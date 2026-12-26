const std = @import("std");
const Allocator = std.mem.Allocator;
const build_config = @import("../build_config.zig");
const internal_os = @import("../os/main.zig");

/// Returns a Dir for the default directory. The Dir.path field must be
/// freed with the given allocator.
pub fn defaultDir(io: std.Io, alloc: Allocator, environ_map: *const std.process.Environ.Map) !Dir {
    const crash_dir = try internal_os.xdg.state(io, alloc, environ_map, .{ .subdir = build_config.data_dir_name ++ "/crash" });
    errdefer alloc.free(crash_dir);
    return .{ .path = crash_dir };
}

/// The directory the fork's releases wrote dumps to before the Noctty rename.
/// The Dir.path field must be freed with the given allocator.
pub fn legacyForkDir(io: std.Io, alloc: Allocator, environ_map: *const std.process.Environ.Map) !Dir {
    const crash_dir = try internal_os.xdg.state(io, alloc, environ_map, .{ .subdir = "winghostty/crash" });
    errdefer alloc.free(crash_dir);
    return .{ .path = crash_dir };
}

pub const Dir = struct {
    /// The directory where crash reports are stored. This memory is owned
    /// by the caller.
    path: []const u8,

    /// Returns an iterator over the crash reports in this directory. This
    /// iterator must be freed with `ReportIterator.deinit`. The iterator
    /// may have no reports.
    pub fn iterator(self: *const Dir, io: std.Io) !ReportIterator {
        var dir = std.Io.Dir.openDirAbsolute(
            io,
            self.path,
            .{ .iterate = true },
        ) catch return .{};
        errdefer dir.close(io);

        return .{
            .dir = dir,
            .it = dir.iterate(),
        };
    }
};

pub const ReportIterator = struct {
    dir: ?std.Io.Dir = null,
    it: std.Io.Dir.Iterator = undefined,

    pub fn deinit(self: *ReportIterator, io: std.Io) void {
        if (self.dir) |dir| dir.close(io);
        self.dir = null;
    }

    pub fn next(self: *ReportIterator, io: std.Io) !?Report {
        // If we have no dir then we failed to open the directory.
        const dir = self.dir orelse return null;

        // Get the next file entry, if any.
        while (true) {
            const entry = try self.it.next(io) orelse return null;
            if (entry.kind != .file) continue;

            const mtime: ?i128 = if (dir.statFile(io, entry.name, .{})) |stat|
                stat.mtime.toNanoseconds()
            else |err| switch (err) {
                // Deleted since the directory was read.
                error.FileNotFound => continue,
                else => null,
            };
            return .{ .name = entry.name, .mtime = mtime };
        }
    }
};

pub const Report = struct {
    name: []const u8,
    /// Null when the file cannot be opened: on Windows, std's `statFile` opens
    /// it for reading, which another process or its permissions can refuse.
    mtime: ?i128,
};
