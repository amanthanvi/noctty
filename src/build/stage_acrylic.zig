//! Fetch and verify the Windows Terminal helper used by the system XAML host.
const std = @import("std");
const Sha256 = std.crypto.hash.sha2.Sha256;
const Pin = struct {
    url: []const u8,
    sha256: []const u8,
    files: struct { x64: Entry, arm64: Entry },
    const Entry = struct { entry: []const u8, sha256: []const u8 };
};
fn assertHash(bytes: []const u8, expected: []const u8) !void {
    var digest: [32]u8 = undefined;
    const wanted = try std.fmt.hexToBytes(&digest, expected);
    var actual: [32]u8 = undefined;
    Sha256.hash(bytes, &actual, .{});
    if (!std.mem.eql(u8, wanted, &actual)) return error.AcrylicHelperHashMismatch;
}
pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const allocator = init.arena.allocator();
    const args = try init.minimal.args.toSlice(allocator);
    // Install paths are only resolved by Zig's make process, not configure.
    const test_app = args.len == 4 and std.mem.eql(u8, args[1], "test-app");
    if (test_app or (args.len == 3 and std.mem.eql(u8, args[1], "test-native"))) {
        var environ = try init.environ_map.clone(allocator);
        try environ.put("NOCTTY_ACRYLIC_NATIVE_TEST", "1");
        if (test_app) {
            try environ.put("NOCTTY_ACRYLIC_TEST_APP", args[3]);
        } else {
            _ = environ.swapRemove("NOCTTY_ACRYLIC_TEST_APP");
        }
        var child = try std.process.spawn(io, .{
            .argv = &.{args[2]},
            .environ_map = &environ,
        });
        switch (try child.wait(io)) {
            .exited => |code| std.process.exit(code),
            else => return error.AcrylicTestFailed,
        }
    }
    if (args.len != 6) return error.InvalidArguments;
    const pin_text = try std.Io.Dir.cwd().readFileAlloc(io, args[1], allocator, .limited(64 * 1024 + 1));
    const pin = try std.json.parseFromSliceLeaky(Pin, allocator, pin_text, .{ .ignore_unknown_fields = true });
    const entry = if (std.mem.eql(u8, args[2], "x64")) pin.files.x64 else if (std.mem.eql(u8, args[2], "arm64")) pin.files.arm64 else return error.UnsupportedArchitecture;
    var cache = try std.Io.Dir.cwd().createDirPathOpen(io, args[3], .{});
    defer cache.close(io);
    const package_name = try std.fmt.allocPrint(allocator, "{s}.nupkg", .{pin.sha256});
    const package = cache.readFileAlloc(io, package_name, allocator, .limited(16 * 1024 * 1024 + 1)) catch |err| switch (err) {
        error.FileNotFound => download: {
            if (std.mem.eql(u8, args[5], "offline")) return error.AcrylicHelperUnavailableOffline;
            var client = std.http.Client{ .allocator = allocator, .io = io };
            defer client.deinit();
            const download_buffer = try allocator.alloc(u8, 16 * 1024 * 1024);
            var body: std.Io.Writer = .fixed(download_buffer);
            const response = try client.fetch(.{ .location = .{ .url = pin.url }, .response_writer = &body });
            if (response.status != .ok) return error.AcrylicHelperDownloadFailed;
            const bytes = body.buffered();
            try assertHash(bytes, pin.sha256);
            try writeAtomic(io, cache, package_name, bytes);
            break :download try allocator.dupe(u8, bytes);
        },
        else => return err,
    };
    try assertHash(package, pin.sha256);
    var token: [16]u8 = undefined;
    try io.randomSecure(&token);
    const temporary_name = try std.fmt.allocPrint(allocator, "extract-{x}", .{token});
    var temporary = try cache.createDirPathOpen(io, temporary_name, .{});
    defer {
        temporary.close(io);
        cache.deleteTree(io, temporary_name) catch {};
    }
    const archive = try cache.openFile(io, package_name, .{ .allow_directory = false });
    defer archive.close(io);
    var input_buffer: [4096]u8 = undefined;
    var reader = archive.reader(io, &input_buffer);
    var iterator = try std.zip.Iterator.init(&reader);
    var name_buffer: [1024]u8 = undefined;
    while (try iterator.next()) |file| {
        if (file.filename_len > name_buffer.len) return error.AcrylicHelperInvalidArchive;
        try reader.seekTo(file.header_zip_offset + @sizeOf(std.zip.CentralDirectoryFileHeader));
        const name = name_buffer[0..file.filename_len];
        try reader.interface.readSliceAll(name);
        if (!std.mem.eql(u8, name, entry.entry)) continue;
        if (file.uncompressed_size > 16 * 1024 * 1024) return error.AcrylicHelperInvalidArchive;
        try file.extract(&reader, .{}, &name_buffer, temporary);
        const dll = try temporary.readFileAlloc(io, entry.entry, allocator, .limited(16 * 1024 * 1024 + 1));
        try assertHash(dll, entry.sha256);
        var parent = try std.Io.Dir.cwd().createDirPathOpen(io, std.fs.path.dirname(args[4]) orelse ".", .{});
        defer parent.close(io);
        try writeAtomic(io, parent, std.fs.path.basename(args[4]), dll);
        return;
    }
    return error.AcrylicHelperEntryMissing;
}
fn writeAtomic(io: std.Io, directory: std.Io.Dir, name: []const u8, bytes: []const u8) !void {
    var output = try directory.createFileAtomic(io, name, .{ .replace = true });
    defer output.deinit(io);
    var writer = output.file.writer(io, &.{});
    try writer.interface.writeAll(bytes);
    try writer.interface.flush();
    try output.replace(io);
}
test "helper hashes reject changed payloads" {
    const hash = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad";
    try assertHash("abc", hash);
    try std.testing.expectError(error.AcrylicHelperHashMismatch, assertHash("abd", hash));
}

test "helper publication atomically replaces an existing payload" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const io = std.testing.io;
    try writeAtomic(io, temporary.dir, "helper.dll", "old payload");
    try writeAtomic(io, temporary.dir, "helper.dll", "new payload");
    const bytes = try temporary.dir.readFileAlloc(io, "helper.dll", std.testing.allocator, .limited(1024));
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings("new payload", bytes);
}
