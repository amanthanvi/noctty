//! Windows session-state file I/O and recovery policy.

const std = @import("std");
const prefixed_path = @import("win32_prefixed_path.zig");
const win32_sys = @import("win32/sys.zig");
const win32_types = @import("win32_types.zig");
const sys = @import("win32/sys.zig");
const consts = @import("win32/consts.zig");
const schema = @import("win32_session_state.zig");
const global = @import("../global.zig");
const compat_file = @import("../lib/compat/file.zig");
const Allocator = std.mem.Allocator;

pub const max_layout_state_bytes: usize = 1024 * 1024;
pub const default_max_state_bytes: usize =
    max_layout_state_bytes + schema.max_total_scrollback_bytes;

pub const LoadResult = union(enum) {
    missing,
    oversized,
    transient: anyerror,
    /// Written by a newer build: valid, only not understood here. The file
    /// is the newer build's, so nothing quarantines or replaces it.
    newer_schema,
    corrupt: anyerror,
    loaded: std.json.Parsed(schema.SessionState),

    pub fn deinit(self: *LoadResult) void {
        switch (self.*) {
            .loaded => |*parsed| parsed.deinit(),
            else => {},
        }
    }
};

pub fn loadAlloc(alloc: Allocator, absolute_path: []const u8, max_bytes: usize) LoadResult {
    return loadWithParser(alloc, absolute_path, max_bytes, schema.parseAlloc);
}

pub fn loadLayoutAlloc(alloc: Allocator, absolute_path: []const u8, max_bytes: usize) LoadResult {
    return loadWithParser(alloc, absolute_path, max_bytes, schema.parseLayoutAlloc);
}

fn loadWithParser(
    alloc: Allocator,
    absolute_path: []const u8,
    max_bytes: usize,
    comptime parse: fn (Allocator, []const u8) anyerror!std.json.Parsed(schema.SessionState),
) LoadResult {
    const raw = readFileBoundedAlloc(alloc, absolute_path, max_bytes) catch |err| return switch (err) {
        error.FileNotFound => .missing,
        error.FileTooBig => .oversized,
        else => .{ .transient = err },
    };
    defer alloc.free(raw);

    // `parseAlloc` parses with `.allocate = .alloc_always`, so the document
    // owns every string and survives the `raw` free above.
    const parsed = parse(alloc, raw) catch |err| return switch (err) {
        error.OutOfMemory => .{ .transient = err },
        error.NewerSchema => .newer_schema,
        else => .{ .corrupt = err },
    };
    return .{ .loaded = parsed };
}

/// Copies kept per quarantined file and suffix: `<file><suffix>`, then
/// `<file><suffix>.1` and up, so a file that keeps failing cannot fill the
/// directory.
pub const max_quarantined_copies = 5;

/// What `quarantineFileAlloc` does once every slot is taken.
pub const WhenFull = enum {
    /// The copy written longest ago makes room.
    replace_oldest,
    /// Nothing moves and `error.QuarantineFull` is returned: for copies that
    /// may be the only one of something the user wants back.
    keep_source,
};

pub fn quarantineCorruptFileAlloc(alloc: Allocator, absolute_path: []const u8) ![]u8 {
    return quarantineFileAlloc(alloc, absolute_path, ".corrupt", .replace_oldest);
}

/// Move `absolute_path` aside to the first free slot for `suffix`. A free
/// slot is taken with a rename that never replaces, so a copy that appears
/// meanwhile survives. A failed move leaves the source untouched.
pub fn quarantineFileAlloc(
    alloc: Allocator,
    absolute_path: []const u8,
    suffix: []const u8,
    when_full: WhenFull,
) ![]u8 {
    const io = global.io();
    var oldest_index: usize = 0;
    var oldest_mtime: i96 = std.math.maxInt(i96);
    for (0..max_quarantined_copies) |index| {
        const destination = try quarantineSlotPathAlloc(alloc, absolute_path, suffix, index);
        errdefer alloc.free(destination);
        if (renameNoReplace(io, absolute_path, destination)) {
            return destination;
        } else |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        }
        if (when_full == .replace_oldest) {
            const stat = try std.Io.Dir.cwd().statFile(io, destination, .{});
            const mtime = stat.mtime.toNanoseconds();
            if (mtime < oldest_mtime) {
                oldest_index = index;
                oldest_mtime = mtime;
            }
        }
        alloc.free(destination);
    }
    if (when_full == .keep_source) return error.QuarantineFull;
    const destination = try quarantineSlotPathAlloc(alloc, absolute_path, suffix, oldest_index);
    errdefer alloc.free(destination);
    try std.Io.Dir.renameAbsolute(absolute_path, destination, io);
    return destination;
}

/// `std.Io.Dir.renameAbsolute` replaces an existing target on Windows; this
/// fails with `error.PathAlreadyExists` instead. `renamePreserve` is 0.15's
/// `std.posix.renameatW(..., FALSE)` path: the same open of the source and
/// the same `FileRenameInformationEx` without `REPLACE_IF_EXISTS`. The fork's
/// conversion runs first so a path that is not WTF-8 still fails with
/// `error.InvalidWtf8`, as it did.
fn renameNoReplace(io: std.Io, old_path: []const u8, new_path: []const u8) !void {
    _ = try prefixed_path.sliceToPrefixedFileW(old_path);
    _ = try prefixed_path.sliceToPrefixedFileW(new_path);
    try std.Io.Dir.cwd().renamePreserve(old_path, std.Io.Dir.cwd(), new_path, io);
}

fn quarantineSlotPathAlloc(alloc: Allocator, absolute_path: []const u8, suffix: []const u8, index: usize) ![]u8 {
    return if (index == 0)
        std.fmt.allocPrint(alloc, "{s}{s}", .{ absolute_path, suffix })
    else
        std.fmt.allocPrint(alloc, "{s}{s}.{d}", .{ absolute_path, suffix, index });
}

pub fn deleteFileIfPresent(absolute_path: []const u8) !void {
    std.Io.Dir.deleteFileAbsolute(global.io(), absolute_path) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
}

pub fn writeFileAtomic(absolute_path: []const u8, temporary_path: []const u8, bytes: []const u8) !void {
    var temporary_created = false;
    errdefer if (temporary_created) deleteFileIfPresent(temporary_path) catch {};

    {
        const io = global.io();
        var file = try std.Io.Dir.createFileAbsolute(io, temporary_path, .{ .truncate = true });
        temporary_created = true;
        defer file.close(io);
        try file.writeStreamingAll(io, bytes);
        try file.sync(io);
    }

    if (try replaceFileAtomic(absolute_path, temporary_path)) |failure| {
        std.log.warn(
            "win32 atomic replace failed replace_win32_error={d} move_win32_error={d}",
            .{ failure.replace_error, failure.move_error },
        );
        return std.os.windows.unexpectedError(@fromBackingInt(@intCast(failure.move_error)));
    }
    temporary_created = false;
}

/// Atomically create `absolute_path` from `temporary_path` without replacing
/// an existing destination (`error.PathAlreadyExists`).
pub fn writeFileAtomicNoReplace(absolute_path: []const u8, temporary_path: []const u8, bytes: []const u8) !void {
    var temporary_created = false;
    errdefer if (temporary_created) deleteFileIfPresent(temporary_path) catch {};

    const io = global.io();
    {
        var file = try std.Io.Dir.createFileAbsolute(io, temporary_path, .{ .truncate = true });
        temporary_created = true;
        defer file.close(io);
        try file.writeStreamingAll(io, bytes);
        try file.sync(io);
    }

    try renameNoReplace(io, temporary_path, absolute_path);
    temporary_created = false;
}

pub const AtomicReplaceFailure = struct {
    replace_error: u32,
    move_error: u32,
};

pub const WriteDisposition = union(enum) {
    atomic,
    in_place: AtomicReplaceFailure,
};

/// Recovery-ledger persistence is allowed to trade atomicity for progress.
/// Saved-session callers continue to use `writeFileAtomic` and fail closed.
pub fn writeFileAtomicOrInPlace(
    absolute_path: []const u8,
    temporary_path: []const u8,
    bytes: []const u8,
    atomic_failure: *?AtomicReplaceFailure,
) !WriteDisposition {
    atomic_failure.* = null;
    var temporary_created = false;
    // Once replacement fails, a failed in-place fallback leaves the temporary
    // file to the caller, which drops it (`retainRecoveryPersistDiagnosis`).
    errdefer if (temporary_created and atomic_failure.* == null) {
        deleteFileIfPresent(temporary_path) catch {};
    };

    {
        const io = global.io();
        var file = try std.Io.Dir.createFileAbsolute(io, temporary_path, .{ .truncate = true });
        temporary_created = true;
        defer file.close(io);
        try file.writeStreamingAll(io, bytes);
        try file.sync(io);
    }

    const failure = (try replaceFileAtomic(absolute_path, temporary_path)) orelse {
        temporary_created = false;
        return .atomic;
    };
    atomic_failure.* = failure;
    std.log.warn(
        "win32 recovery atomic replace failed replace_win32_error={d} move_win32_error={d}; falling back to in-place write",
        .{ failure.replace_error, failure.move_error },
    );
    try writeFileInPlace(absolute_path, bytes);
    try deleteFileIfPresent(temporary_path);
    temporary_created = false;
    return .{ .in_place = failure };
}

/// The startup ledger's fallback once its atomic replace failed, on the UI
/// thread. One attempt (re-check item 34): the holder that refused the
/// replace usually refuses this open too, and std 0.17 would wait about four
/// seconds for it first; `FileBusy` (a holder that denies writes, or a
/// pending delete) is retried by the ready marker on a later tick.
pub fn writeFileInPlace(absolute_path: []const u8, bytes: []const u8) !void {
    const io = global.io();
    var file = try sys.dirCreateFileOnce(std.Io.Dir.cwd(), absolute_path, .{ .truncate = true });
    defer file.close(io);
    try file.writeStreamingAll(io, bytes);
    try file.sync(io);
}

pub fn readFileBoundedAlloc(alloc: Allocator, absolute_path: []const u8, max_bytes: usize) ![]u8 {
    const io = global.io();
    // `allow_directory = false` keeps 0.15's file-only open (`error.IsDir`).
    var file = try std.Io.Dir.openFileAbsolute(io, absolute_path, .{ .allow_directory = false });
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.size > max_bytes) return error.FileTooBig;
    return try compat_file.readToEndAlloc(file, alloc, max_bytes);
}

fn replaceFileAtomic(absolute_path: []const u8, temporary_path: []const u8) !?AtomicReplaceFailure {
    if (@import("builtin").os.tag == .windows) return replaceFileAtomicWindows(absolute_path, temporary_path);
    try std.Io.Dir.renameAbsolute(temporary_path, absolute_path, global.io());
    return null;
}

fn replaceFileAtomicWindows(absolute_path: []const u8, temporary_path: []const u8) !?AtomicReplaceFailure {
    const target_w = try std.unicode.utf8ToUtf16LeAllocZ(std.heap.page_allocator, absolute_path);
    defer std.heap.page_allocator.free(target_w);
    const temporary_w = try std.unicode.utf8ToUtf16LeAllocZ(std.heap.page_allocator, temporary_path);
    defer std.heap.page_allocator.free(temporary_w);

    if (sys.ReplaceFileW(target_w.ptr, temporary_w.ptr, null, 0, null, null) != 0) return null;
    const replace_error: u32 = @backingInt(std.os.windows.GetLastError());
    if (sys.MoveFileExW(temporary_w.ptr, target_w.ptr, MOVEFILE_REPLACE_EXISTING) != 0) return null;
    const move_error: u32 = @backingInt(std.os.windows.GetLastError());
    return .{
        .replace_error = replace_error,
        .move_error = move_error,
    };
}

const GENERIC_READ: u32 = 0x80000000;
const FILE_SHARE_READ: u32 = 0x00000001;
const FILE_SHARE_WRITE: u32 = 0x00000002;
const OPEN_EXISTING: u32 = 3;
const FILE_ATTRIBUTE_NORMAL: u32 = 0x00000080;
const ERROR_SHARING_VIOLATION: u32 = 32;
const MOVEFILE_REPLACE_EXISTING: u32 = consts.MOVEFILE_REPLACE_EXISTING;
test "win32 session persistence load distinguishes missing corrupt oversized and transient reads" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root_path);
    const missing_path = try std.fs.path.join(std.testing.allocator, &.{ root_path, "missing.json" });
    defer std.testing.allocator.free(missing_path);
    var missing = loadAlloc(std.testing.allocator, missing_path, default_max_state_bytes);
    defer missing.deinit();
    try std.testing.expectEqual(std.meta.Tag(LoadResult).missing, std.meta.activeTag(missing));

    {
        var file = try tmp.dir.createFile(std.testing.io, "corrupt.json", .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, "{not json");
    }
    const corrupt_path = try tmp.dir.realPathFileAlloc(std.testing.io, "corrupt.json", std.testing.allocator);
    defer std.testing.allocator.free(corrupt_path);
    var corrupt = loadAlloc(std.testing.allocator, corrupt_path, default_max_state_bytes);
    defer corrupt.deinit();
    try std.testing.expectEqual(std.meta.Tag(LoadResult).corrupt, std.meta.activeTag(corrupt));
    const quarantine_path = try quarantineCorruptFileAlloc(std.testing.allocator, corrupt_path);
    defer std.testing.allocator.free(quarantine_path);
    try std.testing.expect(std.mem.endsWith(u8, quarantine_path, ".corrupt"));

    {
        var file = try tmp.dir.createFile(std.testing.io, "oversized.json", .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, "12345");
    }
    const oversized_path = try tmp.dir.realPathFileAlloc(std.testing.io, "oversized.json", std.testing.allocator);
    defer std.testing.allocator.free(oversized_path);
    var oversized = loadAlloc(std.testing.allocator, oversized_path, 4);
    defer oversized.deinit();
    try std.testing.expectEqual(std.meta.Tag(LoadResult).oversized, std.meta.activeTag(oversized));
    var still_present = try std.Io.Dir.openFileAbsolute(std.testing.io, oversized_path, .{});
    still_present.close(std.testing.io);

    var transient = loadAlloc(std.testing.allocator, root_path, default_max_state_bytes);
    defer transient.deinit();
    try std.testing.expectEqual(std.meta.Tag(LoadResult).transient, std.meta.activeTag(transient));
}

test "win32 session persistence reads a newer schema as newer, not corrupt, and a v1 file with an extra field as loaded" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const newer_text = "{\"schema_version\":2,\"windows\":[{\"layout_v2\":true}]}";
    const extra_text = "{\"schema_version\":1,\"added_later\":1,\"windows\":[]}";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "newer.json", .data = newer_text });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "extra.json", .data = extra_text });
    const newer_path = try tmp.dir.realPathFileAlloc(std.testing.io, "newer.json", std.testing.allocator);
    defer std.testing.allocator.free(newer_path);
    const extra_path = try tmp.dir.realPathFileAlloc(std.testing.io, "extra.json", std.testing.allocator);
    defer std.testing.allocator.free(extra_path);

    inline for (.{ loadAlloc, loadLayoutAlloc }) |load| {
        var newer = load(std.testing.allocator, newer_path, default_max_state_bytes);
        defer newer.deinit();
        try std.testing.expectEqual(std.meta.Tag(LoadResult).newer_schema, std.meta.activeTag(newer));
    }
    var extra = loadAlloc(std.testing.allocator, extra_path, default_max_state_bytes);
    defer extra.deinit();
    try std.testing.expectEqual(std.meta.Tag(LoadResult).loaded, std.meta.activeTag(extra));

    // Loading touches neither file.
    const after = try tmp.dir.readFileAlloc(std.testing.io, "newer.json", std.testing.allocator, .limited(256));
    defer std.testing.allocator.free(after);
    try std.testing.expectEqualStrings(newer_text, after);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "newer.json.corrupt", .{}));
}

test "win32 session persistence atomic write replaces existing file and delete is idempotent" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var file = try tmp.dir.createFile(std.testing.io, "session-state.json", .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, "old");
    }
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "session-state.json", std.testing.allocator);
    defer std.testing.allocator.free(path);
    const temporary = try std.mem.concat(std.testing.allocator, u8, &.{ path, ".tmp" });
    defer std.testing.allocator.free(temporary);
    try writeFileAtomic(path, temporary, "new");
    const contents = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, std.testing.allocator, .limited(16));
    defer std.testing.allocator.free(contents);
    try std.testing.expectEqualStrings("new", contents);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.openFileAbsolute(std.testing.io, temporary, .{}));
    try deleteFileIfPresent(path);
    try deleteFileIfPresent(path);
}

test "win32 recovery persistence falls back in place when delete sharing blocks replace" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var file = try tmp.dir.createFile(std.testing.io, "startup-attempts.json", .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, "old");
    }
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "startup-attempts.json", std.testing.allocator);
    defer std.testing.allocator.free(path);
    const temporary = try std.mem.concat(std.testing.allocator, u8, &.{ path, ".tmp" });
    defer std.testing.allocator.free(temporary);
    const path_w = try std.unicode.utf8ToUtf16LeAllocZ(std.testing.allocator, path);
    defer std.testing.allocator.free(path_w);

    const held = win32_sys.CreateFileW(
        path_w.ptr,
        GENERIC_READ,
        FILE_SHARE_READ | FILE_SHARE_WRITE,
        null,
        OPEN_EXISTING,
        FILE_ATTRIBUTE_NORMAL,
        null,
    );
    if (held == std.os.windows.INVALID_HANDLE_VALUE) return error.TestUnexpectedResult;
    defer _ = std.os.windows.CloseHandle(held);

    var atomic_failure: ?AtomicReplaceFailure = null;
    const disposition = try writeFileAtomicOrInPlace(path, temporary, "new", &atomic_failure);
    switch (disposition) {
        .atomic => return error.TestExpectedFallback,
        .in_place => |failure| {
            try std.testing.expectEqual(@as(u32, ERROR_SHARING_VIOLATION), failure.replace_error);
            try std.testing.expectEqual(@as(u32, 5), failure.move_error);
        },
    }
    const contents = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, std.testing.allocator, .limited(16));
    defer std.testing.allocator.free(contents);
    try std.testing.expectEqualStrings("new", contents);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.openFileAbsolute(std.testing.io, temporary, .{}));
}

test "win32 recovery persistence retains temp evidence when fallback also fails" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "startup-attempts.json", .default_dir);
    const target = try tmp.dir.realPathFileAlloc(std.testing.io, "startup-attempts.json", std.testing.allocator);
    defer std.testing.allocator.free(target);
    const temporary = try std.mem.concat(std.testing.allocator, u8, &.{ target, ".tmp" });
    defer std.testing.allocator.free(temporary);

    var atomic_failure: ?AtomicReplaceFailure = null;
    if (writeFileAtomicOrInPlace(target, temporary, "diagnosis", &atomic_failure)) |_| {
        return error.TestExpectedError;
    } else |_| {}
    try std.testing.expect(atomic_failure != null);
    const contents = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, temporary, std.testing.allocator, .limited(32));
    defer std.testing.allocator.free(contents);
    try std.testing.expectEqualStrings("diagnosis", contents);
}

test "win32 session persistence quarantine preserves existing collision" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var file = try tmp.dir.createFile(std.testing.io, "session-state.json", .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, "new corrupt state");
    }
    {
        var file = try tmp.dir.createFile(std.testing.io, "session-state.json.corrupt", .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, "previous corrupt state");
    }
    const source = try tmp.dir.realPathFileAlloc(std.testing.io, "session-state.json", std.testing.allocator);
    defer std.testing.allocator.free(source);
    const destination = try quarantineCorruptFileAlloc(std.testing.allocator, source);
    defer std.testing.allocator.free(destination);
    try std.testing.expect(std.mem.endsWith(u8, destination, ".corrupt.1"));
    const previous = try tmp.dir.readFileAlloc(std.testing.io, "session-state.json.corrupt", std.testing.allocator, .limited(64));
    defer std.testing.allocator.free(previous);
    try std.testing.expectEqualStrings("previous corrupt state", previous);
}

test "win32 session persistence quarantine keeps a bounded number of copies" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const slots = [_][]const u8{
        "session-state.json.corrupt",
        "session-state.json.corrupt.1",
        "session-state.json.corrupt.2",
        "session-state.json.corrupt.3",
        "session-state.json.corrupt.4",
    };
    const day_ns: i128 = std.time.ns_per_day;
    for (slots, 0..) |name, i| {
        var file = try tmp.dir.createFile(std.testing.io, name, .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, name);
        // `.corrupt.2` holds the oldest copy.
        const age: i128 = if (i == 2) 30 else 10 - @as(i128, @intCast(i));
        const now = std.Io.Timestamp.now(std.testing.io, .real).toNanoseconds();
        const when: std.Io.Timestamp = .fromNanoseconds(@intCast(now - age * day_ns));
        try file.setTimestamps(std.testing.io, .{ .access_timestamp = .{ .new = when }, .modify_timestamp = .{ .new = when } });
    }
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "session-state.json", .data = "newest corrupt state" });

    const source = try tmp.dir.realPathFileAlloc(std.testing.io, "session-state.json", std.testing.allocator);
    defer std.testing.allocator.free(source);
    const destination = try quarantineCorruptFileAlloc(std.testing.allocator, source);
    defer std.testing.allocator.free(destination);

    // The oldest copy makes room; the directory does not grow.
    try std.testing.expect(std.mem.endsWith(u8, destination, ".corrupt.2"));
    const replaced = try tmp.dir.readFileAlloc(std.testing.io, "session-state.json.corrupt.2", std.testing.allocator, .limited(64));
    defer std.testing.allocator.free(replaced);
    try std.testing.expectEqualStrings("newest corrupt state", replaced);
    var count: usize = 0;
    var names = tmp.dir.iterate();
    while (try names.next(std.testing.io)) |_| count += 1;
    try std.testing.expectEqual(slots.len, count);
}

test "win32 session persistence quarantine that keeps its source never replaces a copy" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const slots = [_][]const u8{
        "session-state.json.kept",
        "session-state.json.kept.1",
        "session-state.json.kept.2",
        "session-state.json.kept.3",
        "session-state.json.kept.4",
    };
    for (slots) |name| try tmp.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = name });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "session-state.json", .data = "current" });
    const source = try tmp.dir.realPathFileAlloc(std.testing.io, "session-state.json", std.testing.allocator);
    defer std.testing.allocator.free(source);

    try std.testing.expectError(
        error.QuarantineFull,
        quarantineFileAlloc(std.testing.allocator, source, ".kept", .keep_source),
    );
    const current = try tmp.dir.readFileAlloc(std.testing.io, "session-state.json", std.testing.allocator, .limited(64));
    defer std.testing.allocator.free(current);
    try std.testing.expectEqualStrings("current", current);
    for (slots) |name| {
        const kept = try tmp.dir.readFileAlloc(std.testing.io, name, std.testing.allocator, .limited(64));
        defer std.testing.allocator.free(kept);
        try std.testing.expectEqualStrings(name, kept);
    }

    // With a slot free again, it moves there.
    try tmp.dir.deleteFile(std.testing.io, "session-state.json.kept.3");
    const destination = try quarantineFileAlloc(std.testing.allocator, source, ".kept", .keep_source);
    defer std.testing.allocator.free(destination);
    try std.testing.expect(std.mem.endsWith(u8, destination, ".kept.3"));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "session-state.json", .{}));
}

test "win32 session persistence atomic write removes temp after replace failure" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "target", .default_dir);
    const target = try tmp.dir.realPathFileAlloc(std.testing.io, "target", std.testing.allocator);
    defer std.testing.allocator.free(target);
    const temporary = try std.mem.concat(std.testing.allocator, u8, &.{ target, ".tmp" });
    defer std.testing.allocator.free(temporary);
    if (writeFileAtomic(target, temporary, "state")) {
        return error.TestExpectedError;
    } else |_| {}
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.openFileAbsolute(std.testing.io, temporary, .{}));
}

test "win32 session persistence OOM load is transient and leaves source present" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var file = try tmp.dir.createFile(std.testing.io, "session-state.json", .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, "{\"schema_version\":1,\"windows\":[]}");
    }
    const source = try tmp.dir.realPathFileAlloc(std.testing.io, "session-state.json", std.testing.allocator);
    defer std.testing.allocator.free(source);
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var result = loadAlloc(failing.allocator(), source, default_max_state_bytes);
    defer result.deinit();
    try std.testing.expectEqual(std.meta.Tag(LoadResult).transient, std.meta.activeTag(result));
    var file = try std.Io.Dir.openFileAbsolute(std.testing.io, source, .{});
    file.close(std.testing.io);
}

test "win32 session persistence schema round-trips multi-window selected indices" {
    const nodes = [_]schema.Node{.{ .pane = .{ .cwd = "C:\\src\\noctty" } }};
    const first_tabs = [_]schema.Tab{
        .{ .selected_leaf = 0, .layout = .{ .root = 0, .nodes = &nodes } },
        .{ .selected_leaf = 0, .layout = .{ .root = 0, .nodes = &nodes } },
    };
    const second_tabs = [_]schema.Tab{.{ .selected_leaf = 0, .layout = .{ .root = 0, .nodes = &nodes } }};
    const windows = [_]schema.Window{
        .{ .selected_tab = 1, .tabs = &first_tabs },
        .{ .selected_tab = 0, .tabs = &second_tabs },
    };
    const encoded = try schema.encodeAlloc(std.testing.allocator, .{ .windows = &windows });
    defer std.testing.allocator.free(encoded);
    var parsed = try schema.parseAlloc(std.testing.allocator, encoded);
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 2), parsed.value.windows.len);
    try std.testing.expectEqual(@as(usize, 1), parsed.value.windows[0].selected_tab);
    try std.testing.expectEqual(@as(usize, 0), parsed.value.windows[1].selected_tab);
}

test "win32 session persistence named layout load owns pane strings after the read buffer is freed" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Deliberately escape-free values: `std.json` borrows those directly from
    // the read buffer that `loadLayoutAlloc` frees before it returns.
    const raw =
        \\{"schema_version":1,"windows":[{"selected_tab":0,"tabs":[{"selected_leaf":0,"layout":{"root":0,"nodes":[{"pane":{"cwd":"C:/src/noctty","profile":"pwsh.exe","title_override":"Build","tab_title_override":"Project"}}]}}]}]}
    ;
    {
        var file = try tmp.dir.createFile(std.testing.io, "layout.json", .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, raw);
    }
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "layout.json", std.testing.allocator);
    defer std.testing.allocator.free(path);

    var result = loadLayoutAlloc(std.testing.allocator, path, max_layout_state_bytes);
    defer result.deinit();
    const parsed = switch (result) {
        .loaded => |value| value.value,
        else => return error.TestExpectedEqual,
    };

    // Recycle the freed read buffer. A borrowed string would now observe this
    // scratch fill instead of its persisted value.
    const scratch = try std.testing.allocator.alloc(u8, raw.len);
    defer std.testing.allocator.free(scratch);
    @memset(scratch, 'Z');

    const pane = parsed.windows[0].tabs[0].layout.nodes[0].pane;
    try std.testing.expectEqualStrings("C:/src/noctty", pane.cwd.?);
    try std.testing.expectEqualStrings("pwsh.exe", pane.profile.?);
    try std.testing.expectEqualStrings("Build", pane.title_override.?);
    try std.testing.expectEqualStrings("Project", pane.tab_title_override.?);
}

test "win32 session persistence load owns pane scrollback after the read buffer is freed" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const lines = [_][]const u8{"ordinary unescaped snapshot text"};
    const nodes = [_]schema.Node{.{ .pane = .{ .scrollback = .{
        .captured_at_unix_ms = 1_777_777_777_123,
        .lines = &lines,
    } } }};
    const tabs = [_]schema.Tab{.{
        .selected_leaf = 0,
        .layout = .{ .root = 0, .nodes = &nodes },
    }};
    const windows = [_]schema.Window{.{ .selected_tab = 0, .tabs = &tabs }};
    const encoded = try schema.encodeAlloc(std.testing.allocator, .{ .windows = &windows });
    defer std.testing.allocator.free(encoded);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "session-state.json", .data = encoded });

    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "session-state.json", std.testing.allocator);
    defer std.testing.allocator.free(path);
    var result = loadAlloc(std.testing.allocator, path, default_max_state_bytes);
    defer result.deinit();

    switch (result) {
        .loaded => |parsed| {
            const scrollback = parsed.value.windows[0].tabs[0].layout.nodes[0].pane.scrollback.?;
            try std.testing.expectEqualStrings(lines[0], scrollback.lines[0]);
        },
        else => return error.TestUnexpectedResult,
    }
}
