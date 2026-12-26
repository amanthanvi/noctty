//! Disposable FreeType inspection results. A cache entry has no authority
//! to name a file. Only a path from the live scan, opened successfully
//! during that scan, can supply a key. Coverage is never persisted.
const Cache = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const global = @import("../global.zig");
const build_config = @import("../build_config.zig");
const xdg = @import("../os/xdg.zig");
const isDriveAbsolutePath = @import("../os/path.zig").isDriveAbsolutePath;
const sys = @import("../apprt/win32/sys.zig");
const win = @import("../apprt/win32_types.zig");
const windows_ext = @import("../os/windows_ext.zig");
const local_path = @import("../os/local_path.zig");
const Record = @import("discovery_windows.zig").Windows.Record;
const Hash = std.crypto.hash.Blake3;
const Key = [Hash.digest_length]u8;

pub const filename = "font-discovery.bin";
// Bump the format for any change to the records or inspection rules.
// Also invalidate across upgrades (including changes to FreeType).
const header = "noctty-fonts-v2\x00" ++ build_config.version_string ++ "\x00";
const max_bytes = 8 * 1024 * 1024;
const max_faces = 65536;
const max_collection = 512;

arena: std.heap.ArenaAllocator,
entries: std.AutoHashMapUnmanaged(Key, []const Record) = .empty,
groups: std.ArrayList(Group) = .empty,
writable: bool = true,
changed: bool = false,

const Group = struct { key: Key, first: usize, count: usize };

pub fn openDir(alloc: Allocator) !std.Io.Dir {
    const io = global.io();
    var env = try global.environMap();
    defer env.deinit();
    const path = try xdg.cache(io, alloc, &env, .{ .subdir = build_config.data_dir_name ++ "/" ++ filename });
    defer alloc.free(path);
    const root = std.fs.path.dirname(path) orelse return error.InvalidCacheRoot;
    return openCacheDir(root);
}

fn openCacheDir(root: []const u8) !std.Io.Dir {
    if (!isDriveAbsolutePath(root) or root.len > std.os.windows.PATH_MAX_WIDE)
        return error.InvalidCacheRoot;
    switch (windows_ext.driveTypeForLetter(root[0])) {
        windows_ext.DRIVE_FIXED, windows_ext.DRIVE_REMOVABLE, windows_ext.DRIVE_RAMDISK => {},
        else => return error.InvalidCacheRoot,
    }
    // Even a local drive can redirect an ancestor to a share. Create only
    // the cache leaf under an existing root, with the same guard as an open.
    var handle: std.os.windows.HANDLE = undefined;
    const status = local_path.ntCreateDontReparse(
        root,
        win.FILE_READ_ATTRIBUTES | win.SYNCHRONIZE,
        .OPEN_IF,
        win.FILE_DIRECTORY_FILE | win.FILE_SYNCHRONOUS_IO_NONALERT,
        &handle,
    ) orelse return error.InvalidCacheRoot;
    if (status != .SUCCESS) return error.InvalidCacheRoot;
    return .{ .handle = handle };
}

pub fn init(alloc: Allocator, dir: ?std.Io.Dir) Cache {
    var cache: Cache = .{ .arena = .init(alloc) };
    if (dir) |d| cache.load(d) catch {
        // A bad trailing entry must not turn the prefix into a cache hit.
        cache.deinit();
        return .{ .arena = .init(alloc) };
    };
    return cache;
}

pub fn deinit(self: *Cache) void {
    self.arena.deinit();
}

const Probe = struct { file: std.Io.File, key: Key };

/// Hold a read handle without write/delete sharing through FreeType's open
/// so a concurrent replacement cannot seed a later launch with a mismatched
/// key. Busy, non-regular and unusual paths take the original uncached path.
/// Do not use std's retrying open on the startup path.
pub fn probe(path: []const u8) ?Probe {
    if (!isDriveAbsolutePath(path) or path.len > std.os.windows.PATH_MAX_WIDE) return null;
    const wide = std.Io.Threaded.sliceToPrefixedFileW(null, path, .{}) catch return null;
    const file: std.Io.File = .{
        .handle = sys.openFileOnce(wide.span(), .{
            .access_mask = win.GENERIC_READ,
            .share_access = win.FILE_SHARE_READ,
            .creation = win.FILE_OPEN,
            .follow_symlinks = false,
        }) catch return null,
        .flags = .{ .nonblocking = true },
    };
    const io = global.io();
    const stat = file.stat(io) catch {
        file.close(io);
        return null;
    };
    if (stat.kind != .file or stat.inode == 0 or stat.size == 0) {
        file.close(io);
        return null;
    }

    var hash = Hash.init(.{});
    hash.update(path);
    // Io.Timestamp uses i96. Hash whole i128 values to exclude padding.
    const stamp = [_]i128{ stat.inode, stat.size, stat.mtime.nanoseconds, stat.ctime.nanoseconds };
    hash.update(std.mem.asBytes(&stamp));
    var key: Key = undefined;
    hash.final(&key);
    return .{ .file = file, .key = key };
}

/// Capture ranges, not pointers into the growing scan result. Only complete
/// files are noted, in live order. A missing group is dropped on rewrite.
pub fn note(self: *Cache, key: Key, first: usize, faces: []const Record) void {
    if (!self.writable or faces.len == 0 or faces.len > max_collection) return;
    if (!self.entries.contains(key)) {
        // Retry odd names next time without rewriting all the other files.
        for (faces) |face| {
            for (names(face)) |name| if (name) |n| {
                if (!validName(n)) return;
            };
        }
        self.changed = true;
    }
    self.groups.append(self.arena.allocator(), .{ .key = key, .first = first, .count = faces.len }) catch {
        self.writable = false;
    };
}

fn load(self: *Cache, dir: std.Io.Dir) !void {
    const io = global.io();
    const alloc = self.arena.allocator();
    const file: std.Io.File = .{
        .handle = try sys.openFileOnce(std.unicode.utf8ToUtf16LeStringLiteral(filename), .{
            .dir = dir.handle,
            .access_mask = win.GENERIC_READ,
            .creation = win.FILE_OPEN,
            .follow_symlinks = false,
        }),
        .flags = .{ .nonblocking = true },
    };
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file or stat.size > max_bytes or stat.size < header.len + Hash.digest_length)
        return error.InvalidCache;
    const data = try alloc.alloc(u8, @intCast(stat.size));
    if (try file.readPositionalAll(io, data, 0) != data.len) return error.InvalidCache;
    try self.decode(data);
}

// Header, then one key and a count followed by that file's faces in face
// index order, then a checksum. The checksum detects accidental corruption,
// not forgery. Bound and validate all input independently.
fn decode(self: *Cache, data: []const u8) !void {
    if (data.len < header.len + Hash.digest_length or !std.mem.startsWith(u8, data, header))
        return error.InvalidCache;
    const end = data.len - Hash.digest_length;
    var checksum: Key = undefined;
    Hash.hash(data[0..end], &checksum, .{});
    if (!std.mem.eql(u8, &checksum, data[end..])) return error.InvalidCache;

    const alloc = self.arena.allocator();
    var r = std.Io.Reader.fixed(data[header.len..end]);
    var remaining: usize = max_faces;
    while (r.bufferedLen() != 0) {
        const key = (try r.takeArray(Hash.digest_length)).*;
        const count = try r.takeInt(u16, .little);
        if (count == 0 or count > max_collection or count > remaining or self.entries.contains(key))
            return error.InvalidCache;
        remaining -= count;
        const faces = try alloc.alloc(Record, count);
        for (faces, 0..) |*face, index| face.* = try readFace(alloc, &r, @intCast(index));
        try self.entries.putNoClobber(alloc, key, faces);
    }
}

pub fn save(self: *Cache, dir: std.Io.Dir, records: []const Record) !void {
    if (!self.writable or records.len > max_faces) return;
    if (!self.changed and self.groups.items.len == self.entries.count()) return;
    var output = std.Io.Writer.Allocating.init(self.arena.child_allocator);
    defer output.deinit();
    const w = &output.writer;
    try w.writeAll(header);
    for (self.groups.items) |group| {
        try w.writeAll(&group.key);
        try w.writeInt(u16, @intCast(group.count), .little);
        for (records[group.first..][0..group.count]) |face| {
            try writeFace(w, face);
            if (output.written().len > max_bytes - Hash.digest_length) return;
        }
    }
    var checksum: Key = undefined;
    Hash.hash(output.written(), &checksum, .{});
    try w.writeAll(&checksum);

    // No writer lock required. The next scan validates every entry even
    // if two instances saw different snapshots and raced to replace it.
    try replaceOnce(dir, output.written());
}

/// std.Io's Windows rename retries access denied for several seconds.
/// Publish through the same exclusive handle, or leave the old cache alone.
fn replaceOnce(dir: std.Io.Dir, data: []const u8) !void {
    const w = std.os.windows;
    const io = global.io();
    var random: [8]u8 = undefined;
    io.random(&random);
    var leaf: [16]u16 = undefined;
    for (std.fmt.bytesToHex(random, .lower), &leaf) |c, *unit| unit.* = c;
    const tmp: std.Io.File = .{
        .handle = try sys.openFileOnce(&leaf, .{
            .dir = dir.handle,
            .access_mask = win.SYNCHRONIZE | win.GENERIC_WRITE | windows_ext.DELETE,
            .share_access = 0,
            .creation = @backingInt(w.FILE.CREATE_DISPOSITION.CREATE),
        }),
        .flags = .{ .nonblocking = false },
    };
    defer tmp.close(io);
    var status: w.IO_STATUS_BLOCK = undefined;
    errdefer {
        var delete: w.FILE.DISPOSITION.INFORMATION = .{ .DeleteFile = .TRUE };
        _ = w.ntdll.NtSetInformationFile(tmp.handle, &status, &delete, @sizeOf(@TypeOf(delete)), .Disposition);
    }
    try tmp.writeStreamingAll(io, data);
    var rename: w.FILE.RENAME_INFORMATION = .init(.{
        .Flags = .{ .REPLACE_IF_EXISTS = true },
        .RootDirectory = dir.handle,
        .FileName = std.unicode.utf8ToUtf16LeStringLiteral(filename),
    });
    const buf = rename.toBuffer();
    if (w.ntdll.NtSetInformationFile(tmp.handle, &status, buf.ptr, @intCast(buf.len), .Rename) != .SUCCESS)
        return error.CacheWriteFailed;
}

const Flags = packed struct(u8) {
    monospace: bool,
    bold: bool,
    italic: bool,
    color: bool,
    variable: bool,
    weight_axis: bool,
    typographic_family: bool,
    typographic_style: bool,
};

pub fn validName(name: []const u8) bool {
    if (name.len > 4096 or !std.unicode.utf8ValidateSlice(name)) return false;
    for (name) |c| if (std.ascii.isControl(c)) return false;
    return true;
}

fn readName(r: *std.Io.Reader) ![:0]const u8 {
    const name = try r.takeSentinel(0);
    if (!validName(name)) return error.InvalidCache;
    return name;
}

fn readNames(alloc: Allocator, r: *std.Io.Reader) ![]const [:0]const u8 {
    const count = try r.takeInt(u16, .little);
    // Each takes at least its terminator.
    if (count > r.bufferedLen()) return error.InvalidCache;
    const result = try alloc.alloc([:0]const u8, count);
    for (result) |*name| {
        name.* = try readName(r);
        if (name.len == 0) return error.InvalidCache;
    }
    return result;
}

fn readFace(alloc: Allocator, r: *std.Io.Reader, index: i32) !Record {
    const flags: Flags = @bitCast(try r.takeByte());
    const weight = try r.takeInt(u16, .little);
    if (weight != 0 and (weight < 100 or weight > 1000)) return error.InvalidCache;
    var face: Record = .{
        .path = "", // Always filled in from the live scan before copying.
        .face_index = index,
        .family_name = try readName(r),
        .style_name = try readName(r),
        .full_name = try readName(r),
        .typographic_family = if (flags.typographic_family) try readName(r) else null,
        .typographic_style = if (flags.typographic_style) try readName(r) else null,
        .localized_families = try readNames(alloc, r),
        .weight = weight,
        .monospace = flags.monospace,
        .bold = flags.bold,
        .italic = flags.italic,
        .color = flags.color,
        .variable = flags.variable,
        .coverage = null,
    };
    if (flags.weight_axis) {
        // FreeType's FT_Fixed bounds are signed 16.16. No unchecked
        // floating-point payload can reach clamp or the ranking code.
        const min = try r.takeInt(i32, .little);
        const max = try r.takeInt(i32, .little);
        if (!flags.variable or min > max) return error.InvalidCache;
        face.weight_axis = .{
            .minimum = @as(f64, @floatFromInt(min)) / 65536,
            .maximum = @as(f64, @floatFromInt(max)) / 65536,
        };
    }
    return face;
}

fn names(face: Record) [5]?[:0]const u8 {
    return .{ face.family_name, face.style_name, face.full_name, face.typographic_family, face.typographic_style };
}

fn writeFace(w: *std.Io.Writer, face: Record) !void {
    const flags: Flags = .{
        .monospace = face.monospace,
        .bold = face.bold,
        .italic = face.italic,
        .color = face.color,
        .variable = face.variable,
        .weight_axis = face.weight_axis != null,
        .typographic_family = face.typographic_family != null,
        .typographic_style = face.typographic_style != null,
    };
    try w.writeByte(@bitCast(flags));
    try w.writeInt(u16, face.weight, .little);
    for (names(face)) |maybe| {
        const name = maybe orelse continue;
        try w.writeAll(name[0 .. name.len + 1]);
    }
    // A name table has at most 65535 entries.
    try w.writeInt(u16, @intCast(face.localized_families.len), .little);
    for (face.localized_families) |name| try w.writeAll(name[0 .. name.len + 1]);
    if (face.weight_axis) |axis| {
        try w.writeInt(i32, @intFromFloat(axis.minimum * 65536), .little);
        try w.writeInt(i32, @intFromFloat(axis.maximum * 65536), .little);
    }
}

test "font cache opens and creates locally but refuses linked ancestors" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "real", .default_dir);
    const base = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(base);
    const local = try std.fs.path.join(alloc, &.{ base, "real", "noctty" });
    defer alloc.free(local);
    {
        const dir = try openCacheDir(local);
        defer dir.close(io);
        try replaceOnce(dir, "first");
    }
    {
        const dir = try openCacheDir(local);
        defer dir.close(io);
        var buf: [8]u8 = undefined;
        try std.testing.expectEqualStrings("first", try dir.readFile(io, filename, &buf));
    }
    // A junction exercises the ancestor guard without symlink privileges.
    try tmp.dir.createDir(io, "link", .default_dir);
    const link = try std.fs.path.join(alloc, &.{ base, "link" });
    defer alloc.free(link);
    const target = try std.fmt.allocPrint(alloc, "\\??\\{s}\\real", .{base});
    defer alloc.free(target);
    try local_path.test_links.junction(alloc, link, target);
    defer tmp.dir.deleteDir(io, "link") catch {};
    for ([_][]const u8{ "noctty", "missing" }) |leaf| {
        const redirected = try std.fs.path.join(alloc, &.{ base, "link", leaf });
        defer alloc.free(redirected);
        if (openCacheDir(redirected)) |dir| {
            dir.close(io);
            return error.TestUnexpectedResult;
        } else |err| try std.testing.expectEqual(error.InvalidCacheRoot, err);
    }
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "real/missing", .{}));
}

test "font cache detects a same-size rewrite with the old last-write time" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "font.ttf", .data = "old" });
    const path = try tmp.dir.realPathFileAlloc(io, "font.ttf", std.testing.allocator);
    defer std.testing.allocator.free(path);
    const original = probe(path) orelse return error.TestUnexpectedResult;
    const before = blk: {
        defer original.file.close(io);
        break :blk try original.file.stat(io);
    };
    try io.sleep(.fromMilliseconds(32), .awake);
    {
        const file = try tmp.dir.createFile(io, "font.ttf", .{});
        defer file.close(io);
        try file.writeStreamingAll(io, "new");
        try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = before.mtime } });
    }
    const rewritten = probe(path) orelse return error.TestUnexpectedResult;
    defer rewritten.file.close(io);
    const after = try rewritten.file.stat(io);
    try std.testing.expectEqual(before.inode, after.inode);
    try std.testing.expectEqual(before.size, after.size);
    try std.testing.expectEqual(before.mtime, after.mtime);
    if (before.ctime.nanoseconds == after.ctime.nanoseconds) return error.SkipZigTest;
    try std.testing.expect(!std.mem.eql(u8, &original.key, &rewritten.key));
}

test "font cache leaves a busy destination intact and cleans up the temporary file" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try replaceOnce(tmp.dir, "old");
    {
        const held = try sys.openFileOnce(std.unicode.utf8ToUtf16LeStringLiteral(filename), .{
            .dir = tmp.dir.handle,
            .access_mask = win.GENERIC_READ | win.SYNCHRONIZE,
            .share_access = win.FILE_SHARE_READ,
            .creation = win.FILE_OPEN,
        });
        defer std.os.windows.CloseHandle(held);
        try std.testing.expectError(error.CacheWriteFailed, replaceOnce(tmp.dir, "new"));
    }
    var iter = tmp.dir.iterate();
    const entry = try iter.next(io) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(filename, entry.name);
    try std.testing.expect(try iter.next(io) == null);
    var buf: [8]u8 = undefined;
    try std.testing.expectEqualStrings("old", try tmp.dir.readFile(io, filename, &buf));
    try replaceOnce(tmp.dir, "new");
    try std.testing.expectEqualStrings("new", try tmp.dir.readFile(io, filename, &buf));
}

test "font cache validates collection sizes and fields even with a valid checksum" {
    const testing = std.testing;
    var buffer: [1024]u8 = undefined;
    var w = std.Io.Writer.fixed(&buffer);
    const key: Key = @splat(0x42);
    try w.writeAll(header);
    try w.writeAll(&key);
    const count_at = w.end;
    try w.writeInt(u16, 2, .little);
    const first = w.end;
    const face: Record = .{
        .path = "never serialized",
        .face_index = 0,
        .family_name = "Example",
        .style_name = "Regular",
        .full_name = "Example",
        .typographic_family = null,
        .typographic_style = "Light",
        .localized_families = &.{ "例", "예" },
        .weight = 300,
        .weight_axis = .{ .minimum = 100.5, .maximum = 700 },
        .monospace = true,
        .bold = false,
        .italic = false,
        .color = true,
        .variable = true,
        .coverage = null,
    };
    var uncacheable = face;
    uncacheable.family_name = "Invalid\x1b";
    var skipped = Cache.init(testing.allocator, null);
    defer skipped.deinit();
    skipped.note(key, 0, &.{ face, uncacheable });
    try testing.expect(!skipped.changed and skipped.groups.items.len == 0);
    try writeFace(&w, face);
    try writeFace(&w, face);
    const end = w.end;
    const checksum = try w.writableArray(Hash.digest_length);
    Hash.hash(buffer[0..end], checksum, .{});
    {
        var cache = Cache.init(testing.allocator, null);
        defer cache.deinit();
        try cache.decode(w.buffered());
        const faces = cache.entries.get(key) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(2, faces.len);
        var second = face;
        second.path = "";
        second.face_index = 1;
        try testing.expectEqualDeep(second, faces[1]);
    }
    // Excessive count, out-of-range weight, control in the family name,
    // and an inverted weight axis on the final face.
    for ([_]usize{ count_at + 1, first + 2, first + 3, end - 1 }) |index| {
        const saved = buffer[index];
        defer buffer[index] = saved;
        buffer[index] = if (index == first + 3) 0x1b else 0xff;
        Hash.hash(buffer[0..end], checksum, .{});
        var cache = Cache.init(testing.allocator, null);
        defer cache.deinit();
        try testing.expectError(error.InvalidCache, cache.decode(w.buffered()));
    }
}
