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
pub fn main() !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const args = try std.process.argsAlloc(allocator);
    if (args.len != 6) return error.InvalidArguments;
    const pin_text = try std.fs.cwd().readFileAlloc(allocator, args[1], 64 * 1024);
    const pin = try std.json.parseFromSliceLeaky(Pin, allocator, pin_text, .{ .ignore_unknown_fields = true });
    const entry = if (std.mem.eql(u8, args[2], "x64")) pin.files.x64 else if (std.mem.eql(u8, args[2], "arm64")) pin.files.arm64 else return error.UnsupportedArchitecture;
    var cache = try std.fs.cwd().makeOpenPath(args[3], .{});
    defer cache.close();
    const package_name = try std.fmt.allocPrint(allocator, "{s}.nupkg", .{pin.sha256});
    const package = cache.readFileAlloc(allocator, package_name, 16 * 1024 * 1024) catch |err| switch (err) {
        error.FileNotFound => download: {
            if (std.mem.eql(u8, args[5], "offline")) return error.AcrylicHelperUnavailableOffline;
            var client = std.http.Client{ .allocator = allocator };
            defer client.deinit();
            const download_buffer = try allocator.alloc(u8, 16 * 1024 * 1024);
            var body: std.Io.Writer = .fixed(download_buffer);
            const response = try client.fetch(.{ .location = .{ .url = pin.url }, .response_writer = &body });
            if (response.status != .ok) return error.AcrylicHelperDownloadFailed;
            const bytes = body.buffered();
            try assertHash(bytes, pin.sha256);
            var output = try cache.atomicFile(package_name, .{ .write_buffer = &.{} });
            defer output.deinit();
            try output.file_writer.interface.writeAll(bytes);
            try output.finish();
            break :download try allocator.dupe(u8, bytes);
        },
        else => return err,
    };
    try assertHash(package, pin.sha256);
    var token: [16]u8 = undefined;
    std.crypto.random.bytes(&token);
    const temporary_name = try std.fmt.allocPrint(allocator, "extract-{x}", .{token});
    var temporary = try cache.makeOpenPath(temporary_name, .{});
    defer {
        temporary.close();
        cache.deleteTree(temporary_name) catch {};
    }
    const archive = try cache.openFile(package_name, .{});
    defer archive.close();
    var input_buffer: [4096]u8 = undefined;
    var reader = archive.reader(&input_buffer);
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
        const dll = try temporary.readFileAlloc(allocator, entry.entry, 16 * 1024 * 1024);
        try assertHash(dll, entry.sha256);
        var parent = try std.fs.cwd().makeOpenPath(std.fs.path.dirname(args[4]) orelse ".", .{});
        defer parent.close();
        var output = try parent.atomicFile(std.fs.path.basename(args[4]), .{ .write_buffer = &.{} });
        defer output.deinit();
        try output.file_writer.interface.writeAll(dll);
        try output.finish();
        return;
    }
    return error.AcrylicHelperEntryMissing;
}
test "helper hashes reject changed payloads" {
    const hash = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad";
    try assertHash("abc", hash);
    try std.testing.expectError(error.AcrylicHelperHashMismatch, assertHash("abd", hash));
}
