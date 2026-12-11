//! Starts the editor `editor-command` names (`config/editor_command.zig`) on
//! a file a link named: CreateProcessW with the editor's full path as the
//! application name, so nothing searches PATH or PATHEXT and no shell reads
//! the command line (std's `process.spawn` would run a `.bat` or `.cmd` it
//! resolved through cmd.exe). The arguments are quoted as the C runtime and
//! `CommandLineToArgvW` read them back. Nothing here logs an argument.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const windows = std.os.windows;
const os_windows = @import("windows.zig");
const windows_ext = @import("windows_ext.zig");

/// An editor start a link queued for the message loop: the checked file and
/// the editor's argv for it (`EditorCommand.expand`). Owned by the allocator
/// it was made with.
pub const Launch = struct {
    /// The file, as the link opener's gate returned it.
    file: []const u8,
    /// The editor's full path, then its arguments.
    argv: []const []const u8,

    pub fn deinit(self: Launch, alloc: Allocator) void {
        for (self.argv) |arg| alloc.free(arg);
        alloc.free(self.argv);
        alloc.free(self.file);
    }
};

/// `argv` as one Windows command line, the program first and quoted, each
/// argument quoted when it is empty or holds a space, a tab, a newline or a
/// `"`, with the backslashes before a quote doubled: the line the C runtime
/// and `CommandLineToArgvW` split back into `argv`.
pub fn commandLine(alloc: Allocator, argv: []const []const u8) Allocator.Error![:0]u16 {
    var buf: std.Io.Writer.Allocating = .init(alloc);
    defer buf.deinit();
    const writer = &buf.writer;
    for (argv, 0..) |arg, i| {
        if (i != 0) writer.writeByte(' ') catch return error.OutOfMemory;
        // A program path is read up to its closing quote, with no escapes,
        // and holds no `"`: quote it whole.
        if (i == 0) {
            writer.print("\"{s}\"", .{arg}) catch return error.OutOfMemory;
            continue;
        }
        writeArgument(writer, arg) catch return error.OutOfMemory;
    }
    return std.unicode.wtf8ToWtf16LeAllocZ(alloc, buf.written()) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        // Every argument is UTF-8: the link opener's gate and the config
        // reader refuse anything else.
        error.InvalidWtf8 => unreachable,
    };
}

fn writeArgument(writer: *std.Io.Writer, arg: []const u8) std.Io.Writer.Error!void {
    if (arg.len > 0 and std.mem.indexOfAny(u8, arg, " \t\n\x0b\"") == null) return writer.writeAll(arg);
    try writer.writeByte('"');
    var backslashes: usize = 0;
    for (arg) |byte| switch (byte) {
        '\\' => backslashes += 1,
        '"' => {
            try writer.splatByteAll('\\', backslashes * 2 + 1);
            try writer.writeByte('"');
            backslashes = 0;
        },
        else => {
            try writer.splatByteAll('\\', backslashes);
            try writer.writeByte(byte);
            backslashes = 0;
        },
    };
    try writer.splatByteAll('\\', backslashes * 2);
    try writer.writeByte('"');
}

/// Starts `argv[0]`, the program's full path, with `argv` as its command
/// line, inheriting no handle, and does not wait for it. The child starts on
/// noctty's desktop, in noctty's directory and environment.
pub fn start(alloc: Allocator, argv: []const []const u8) !void {
    const application = try std.unicode.wtf8ToWtf16LeAllocZ(alloc, argv[0]);
    defer alloc.free(application);
    const line = try commandLine(alloc, argv);
    defer alloc.free(line);
    var startup = std.mem.zeroes(windows.STARTUPINFOW);
    startup.cb = @sizeOf(windows.STARTUPINFOW);
    var process: os_windows.PROCESS_INFORMATION = undefined;
    if (windows_ext.CreateProcessW(application.ptr, line.ptr, null, null, 0, .{}, null, null, &startup, &process) == 0) {
        return switch (windows.GetLastError()) {
            .FILE_NOT_FOUND, .PATH_NOT_FOUND => error.FileNotFound,
            // A file with no PE image: 216 on x64 Windows 11, where 193
            // might be expected.
            .BAD_EXE_FORMAT, .EXE_MACHINE_TYPE_MISMATCH => error.InvalidExe,
            else => error.StartFailed,
        };
    }
    windows.CloseHandle(process.hThread);
    windows.CloseHandle(process.hProcess);
}

test "editor launch: the command line splits back into the same argv" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    for ([_][]const []const u8{
        &.{ "C:\\Program Files\\Microsoft VS Code\\Code.exe", "-g", "C:\\src\\main.zig:142:9" },
        &.{ "C:\\Tools\\zed.exe", "C:\\a b\\c d.zig:1:1" },
        &.{ "C:\\Program Files\\Notepad++\\notepad++.exe", "-n12", "C:\\x\\100%PATH%&^!'.txt" },
        // Quotes, backslashes before a quote and at the end, an empty
        // argument, tabs, and text that is not ASCII.
        &.{ "C:\\x\\e.exe", "a\"b", "a\\\"b", "a\\\\\"b", "C:\\dir\\", "C:\\dir with space\\", "", "a\tb", "\u{4E2D}\u{6587} \u{1F600}", "\\\\x" },
    }) |argv| {
        const line = try commandLine(alloc, argv);
        defer alloc.free(line);
        var iter = try std.process.Args.Iterator.Windows.init(alloc, line);
        defer iter.deinit();
        for (argv) |want| {
            const got = iter.next() orelse return error.TestExpectedArgument;
            try std.testing.expectEqualStrings(want, got);
        }
        try std.testing.expect(iter.next() == null);
    }
    // The program is always quoted: CreateProcessW is given it separately,
    // and the program reads its own name from the line.
    const line = try commandLine(alloc, &.{ "C:\\x\\e.exe", "{path}" });
    defer alloc.free(line);
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("\"C:\\x\\e.exe\" {path}"), line);
}

test "editor launch: a program that is not there is an error, and nothing else starts" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // A batch file beside the missing name is never tried: the application
    // name is the whole path, with no PATHEXT search.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "editor.exe.cmd", .data = "@echo off\r\necho ran> \"%~dp0ran.txt\"\r\n" });
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir);
    const missing = try std.fs.path.join(std.testing.allocator, &.{ dir, "editor.exe" });
    defer std.testing.allocator.free(missing);
    try std.testing.expectError(error.FileNotFound, start(std.testing.allocator, &.{ missing, "x" }));
    // A file that is no Windows program is refused by CreateProcessW.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "script.exe", .data = "@echo off\r\necho ran> \"%~dp0ran.txt\"\r\n" });
    const script = try std.fs.path.join(std.testing.allocator, &.{ dir, "script.exe" });
    defer std.testing.allocator.free(script);
    try std.testing.expectError(error.InvalidExe, start(std.testing.allocator, &.{ script, "x" }));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "ran.txt", .{}));
}
