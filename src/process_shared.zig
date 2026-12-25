const std = @import("std");
const win32_sys = @import("apprt/win32/sys.zig");
const win32_types = @import("apprt/win32_types.zig");
const builtin = @import("builtin");
const windows = std.os.windows;

const cli = @import("cli.zig");
const global = @import("global.zig");

/// Enable Ctrl+C in children of the Windows GUI before any are started.
///
/// Windows-subsystem processes have no console when created, but still inherit
/// the launcher's Ctrl+C ignore attribute. Reset it once, before GUI startup,
/// rather than toggling process-wide state around concurrent child launches.
/// CLI actions can attach to a console and must exit before reaching this call.
/// Windows Terminal makes the same reset in its GUI entrypoint:
/// https://github.com/microsoft/terminal/blob/3b8c5606ee1866e7bf5c4e84e962798492282097/src/cascadia/WindowsTerminal/main.cpp#L97-L102
pub fn enableGuiChildCtrlC() !void {
    if (comptime builtin.os.tag != .windows) return;
    try win32_sys.setConsoleCtrlHandler(null, false);
}

test "GUI child Ctrl+C reset clears inherited ignore and is idempotent" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;

    // Only the test oracle reads this field; production uses the documented
    // API. Restore the runner's original ignore policy even if an assertion
    // fails, so this test cannot affect a later console-control test.
    const flags = &windows.peb().ProcessParameters.ConsoleFlags;
    const before = flags.*;
    defer win32_sys.setConsoleCtrlHandler(null, before & 1 != 0) catch unreachable;

    try win32_sys.setConsoleCtrlHandler(null, true);
    try std.testing.expect(flags.* & 1 != 0);
    try enableGuiChildCtrlC();
    try std.testing.expectEqual(before & ~@as(windows.ULONG, 1), flags.*);

    // An already enabled parent follows the same path, without a toggle or
    // a second per-launch state change.
    try enableGuiChildCtrlC();
    try std.testing.expectEqual(before & ~@as(windows.ULONG, 1), flags.*);
}

/// Give CLI output somewhere to go.
///
/// noctty.exe is a Windows-subsystem binary, so a shell that launches it
/// directly (`noctty.exe +version`) hands it no console and no standard
/// handles: every write fails and the action reports `WriteFailed` without
/// printing anything. Attaching to the launching process's console and binding
/// the missing handles to it makes CLI actions behave like a console program.
///
/// Handles that already work (a real console via noctty.com, or a redirection
/// such as `noctty.exe +version > out.txt`) are left exactly as they are.
pub fn attachParentConsole() void {
    if (comptime builtin.os.tag != .windows) return;

    const std_in = win32_types.STD_INPUT_HANDLE;
    const std_out = win32_types.STD_OUTPUT_HANDLE;
    const std_err = win32_types.STD_ERROR_HANDLE;

    // ATTACH_PARENT_PROCESS. Fails when the launcher has no console (started
    // from Explorer, a service, or a detached process), which is fine. A GUI
    // child can inherit valid console handles without being attached; attach
    // even then so console control events reach forwarded CLI actions.
    if (AttachConsole(0xFFFFFFFF) == 0) return;

    if (!stdHandleUsable(std_in)) bindStdHandleToConsole(std_in, "CONIN$");
    if (!stdHandleUsable(std_out)) bindStdHandleToConsole(std_out, "CONOUT$");
    if (!stdHandleUsable(std_err)) bindStdHandleToConsole(std_err, "CONOUT$");
}

/// Both helpers below are only ever reached from attachParentConsole, which has
/// already established that this is Windows.
fn stdHandleUsable(id: win32_types.DWORD) bool {
    const handle = win32_sys.GetStdHandle(id);
    if (handle == null or handle == windows.INVALID_HANDLE_VALUE) return false;
    // FILE_TYPE_UNKNOWN (0) is both the error return and a legitimate answer
    // for a valid handle whose type Windows cannot classify. `GetFileType`
    // documents the difference as "clear the last error first; on success it
    // is left at NO_ERROR", so a device redirection we cannot classify must
    // stay untouched rather than be replaced with CONOUT$.
    win32_sys.SetLastError(0);
    if (GetFileType(handle.?) != 0) return true;
    return GetLastError() == 0;
}

fn bindStdHandleToConsole(id: win32_types.DWORD, comptime name: []const u8) void {
    const path = std.unicode.utf8ToUtf16LeStringLiteral(name);
    const handle = win32_sys.CreateFileW(
        path,
        0x80000000 | 0x40000000, // GENERIC_READ | GENERIC_WRITE
        0x00000001 | 0x00000002, // FILE_SHARE_READ | FILE_SHARE_WRITE
        null,
        3, // OPEN_EXISTING
        0,
        null,
    );
    if (handle == windows.INVALID_HANDLE_VALUE) return;
    _ = SetStdHandle(id, handle);
}

extern "kernel32" fn AttachConsole(dwProcessId: u32) callconv(.winapi) win32_types.BOOL;
// GetStdHandle, SetLastError and CreateFileW are win32/sys.zig's (council P6:
// this file's GetStdHandle took an i32, the SDK's takes a DWORD).
extern "kernel32" fn SetStdHandle(nStdHandle: win32_types.DWORD, hHandle: windows.HANDLE) callconv(.winapi) win32_types.BOOL;
extern "kernel32" fn GetFileType(hFile: windows.HANDLE) callconv(.winapi) u32;
extern "kernel32" fn GetLastError() callconv(.winapi) u32;

pub fn reportStateInitError(err: anyerror) !void {
    attachParentConsole();
    var buffer: [1024]u8 = undefined;
    // Streaming, as every CLI writer on stdout or stderr is: a positional one
    // starts at offset 0 and overwrites what a redirected file already holds
    // (`>> log.txt`, or two commands sharing one `>`).
    // The global state failed to initialize, so its Io may not exist.
    var stderr_writer = std.Io.File.stderr().writerStreaming(std.Io.Threaded.global_single_threaded.io(), &buffer);
    const stderr = &stderr_writer.interface;

    const ErrSet = @TypeOf(err) || error{Unknown};
    switch (@as(ErrSet, @errorCast(err))) {
        error.MultipleActions => try stderr.print(
            "Error: multiple CLI actions specified. You must specify only one\n" ++
                "action starting with the `+` character.\n",
            .{},
        ),

        error.InvalidAction => try stderr.print(
            "Error: unknown CLI action specified. CLI actions are specified with\n" ++
                "the '+' character.\n\n" ++
                "All valid CLI actions can be listed with `noctty +help`\n",
            .{},
        ),

        else => try stderr.print("invalid CLI invocation err={}\n", .{err}),
    }

    try stderr.flush();
}

pub fn runCliAction(action: cli.ghostty.Action, alloc: std.mem.Allocator) u8 {
    attachParentConsole();
    return cli.ghostty.run(action, alloc) catch |err| err: {
        reportCliActionFailure(action, err);
        break :err 1;
    };
}

pub fn reportCliActionFailure(action: cli.ghostty.Action, err: anyerror) void {
    var message_buf: [512]u8 = undefined;
    const message = formatCliActionFailureMessage(&message_buf, action, err);
    if (writePlainStderr(message)) return;
    showWindowsCliFailureDialog(message);
}

fn formatCliActionFailureMessage(
    buf: []u8,
    action: cli.ghostty.Action,
    err: anyerror,
) []const u8 {
    if (comptime builtin.os.tag == .windows) {
        if (err == error.ActionHelpOutputUnavailable) {
            return std.fmt.bufPrint(
                buf,
                "noctty +{s} could not write help text. Launch it from Command Prompt, PowerShell, or Windows Terminal, or redirect the output to a file.\n",
                .{@tagName(action)},
            ) catch "noctty CLI action failed.\n";
        }
    }

    // What `args.parse` returns for an option it cannot take. Deeper code
    // returns the last two as well, so this suggests and does not assert.
    switch (err) {
        error.InvalidField, error.InvalidValue, error.ValueRequired => return std.fmt.bufPrint(
            buf,
            "noctty +{0s} failed: {1s}\n" ++
                "If an option is the problem: options are written as --name=value, and `noctty +{0s} --help` lists the ones this command takes.\n",
            .{ @tagName(action), @errorName(err) },
        ) catch "noctty CLI action failed.\n",
        else => {},
    }

    return std.fmt.bufPrint(
        buf,
        "noctty +{s} failed: {s}\n",
        .{ @tagName(action), @errorName(err) },
    ) catch "noctty CLI action failed.\n";
}

fn writePlainStderr(message: []const u8) bool {
    var buffer: [1024]u8 = undefined;
    var stderr_writer = std.Io.File.stderr().writerStreaming(global.io(), &buffer);
    const stderr = &stderr_writer.interface;
    stderr.writeAll(message) catch return false;
    stderr.flush() catch return false;
    return true;
}

fn showWindowsCliFailureDialog(message: []const u8) void {
    if (comptime builtin.os.tag != .windows) return;

    const caption = std.unicode.utf8ToUtf16LeStringLiteral("noctty CLI action failed");
    const fallback = std.unicode.utf8ToUtf16LeStringLiteral("noctty CLI action failed.");

    const message_w = std.unicode.utf8ToUtf16LeAllocZ(std.heap.page_allocator, message) catch {
        _ = MessageBoxW(null, fallback, caption, MB_OK | MB_ICONERROR);
        return;
    };
    defer std.heap.page_allocator.free(message_w);

    _ = MessageBoxW(null, message_w, caption, MB_OK | MB_ICONERROR);
}

const MB_OK: u32 = 0x0000;
const MB_ICONERROR: u32 = 0x0010;

extern "user32" fn MessageBoxW(
    hwnd: ?windows.HWND,
    text: [*:0]const u16,
    caption: [*:0]const u16,
    flags: u32,
) callconv(.winapi) c_int;

/// What a log line starts with: the level as `std.log.Level.asText` writes it
/// (`.warn` is `warning`), then the scope. The hidden-desktop GUI suite reads
/// renderer lines by these prefixes (gui-hidden-runner.ps1); the test below
/// names the ones it reads, and its contract takes them from there.
fn logPrefix(comptime level: std.log.Level, comptime scope: @TypeOf(.EnumLiteral)) []const u8 {
    const level_txt = comptime level.asText();
    const prefix = if (scope == .default) ": " else "(" ++ @tagName(scope) ++ "): ";
    return level_txt ++ prefix;
}

fn logFn(
    comptime level: std.log.Level,
    comptime scope: @TypeOf(.EnumLiteral),
    comptime format: []const u8,
    args: anytype,
) void {
    stderr: {
        if (comptime builtin.mode != .debug and level == .debug) break :stderr;
        // A line logged before `global.init` (process-origin capture, the
        // portable update helper) has no state to read: Zig 0.15's zeroed
        // `state` read false there, so it skips stderr as it did.
        const logging = global.loggingIfInitialized() orelse break :stderr;
        if (!logging.stderr) break :stderr;

        var buf: [64]u8 = undefined;
        const stderr = std.debug.lockStderr(&buf);
        defer std.debug.unlockStderr();

        nosuspend stderr.file_writer.interface.print(comptime logPrefix(level, scope) ++ format ++ "\n", args) catch break :stderr;
        nosuspend stderr.file_writer.interface.flush() catch break :stderr;
    }
}

// The prefixes of the renderer lines the hidden-desktop GUI suite reads
// (gui-hidden-runner.ps1, Get-GuiHiddenRendererStartups), and the start line
// #738's hosted probe reads for its log control (gui-hosted-probe.ps1);
// Contracts.99-GuiHiddenLaunch.ps1 takes each from this test, checks the
// runner's matchers start with it, and builds its log fixtures from them. A
// warning is `warning(...)`, not `warn(...)`.
test "log prefixes the hidden-desktop suite reads" {
    try std.testing.expectEqualStrings("info(renderer_start): ", comptime logPrefix(.info, .renderer_start));
    try std.testing.expectEqualStrings("warning(renderer_windows): ", comptime logPrefix(.warn, .renderer_windows));
    try std.testing.expectEqualStrings("debug(opengl): ", comptime logPrefix(.debug, .opengl));
    try std.testing.expectEqualStrings("info(d3d11): ", comptime logPrefix(.info, .d3d11));
    try std.testing.expectEqualStrings("info(win32): ", comptime logPrefix(.info, .win32));
}

pub const std_options: std.Options = .{
    .log_level = switch (builtin.mode) {
        .debug => .debug,
        else => .info,
    },
    .logFn = logFn,
};

/// The application's panic handler (the thin console launcher uses no_panic).
/// Debug and ReleaseSafe keep Zig's
/// default: the message and a symbolized stack trace. ReleaseFast and
/// ReleaseSmall print the message and trap, because the default handler pulls
/// std.debug's whole PDB/DWARF symbolizer into any image that keeps debug
/// info (-Dstrip=false, which is how the release symbols zip is built): about
/// 114 KB of .text that a stripped build replaces with "Unable to dump stack
/// trace: debug info stripped". The trap raises an exception, so the minidump
/// filter still writes a dump, and the dump is what the symbols zip reads.
pub const panic = switch (builtin.mode) {
    .debug, .safe => std.debug.FullPanic(std.debug.defaultPanic),
    .fast, .small => std.debug.FullPanic(releasePanic),
};

fn releasePanic(msg: []const u8, _: ?usize) noreturn {
    @branchHint(.cold);
    // A panic can come from any thread, before or after the global state.
    const io = std.Io.Threaded.global_single_threaded.io();
    const stderr = std.Io.File.stderr();
    stderr.writeStreamingAll(io, "panic: ") catch {};
    stderr.writeStreamingAll(io, msg) catch {};
    stderr.writeStreamingAll(io, "\n") catch {};
    @trap();
}

// The attach must never disturb a handle that already works, or redirection
// (`noctty.exe +version > out.txt`) and the noctty.com launcher would break.
// The test runner's own stdout is a live handle, so it stands in for both.
test "cli console attach leaves working std handles alone" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;

    const std_out = win32_types.STD_OUTPUT_HANDLE;
    try std.testing.expect(stdHandleUsable(std_out));

    const before = win32_sys.GetStdHandle(std_out);
    attachParentConsole();
    try std.testing.expectEqual(before, win32_sys.GetStdHandle(std_out));
}

// A std `File.writer` starts positional at offset 0, so on a stdout or stderr
// redirected to a file it overwrites what is there (`>>`, two commands in one
// `( ... ) > file`, `> file 2>&1`). `writerStreaming` writes where the handle
// is. test/windows/cli-com-forwarder.ps1 shows it end to end under cmd.
test "cli actions write stdout and stderr as streams" {
    @setEvalBranchQuota(10_000);
    inline for (@typeInfo(cli.ghostty.Action).@"enum".field_names) |name| {
        try expectStreamingStdio(name, @embedFile(comptime @field(cli.ghostty.Action, name).file()));
    }
    try expectStreamingStdio("pager", @embedFile("cli/Pager.zig"));
    try expectStreamingStdio("process_shared", @embedFile("process_shared.zig"));

    // The scan finds what it looks for.
    try std.testing.expect(positionalStdioLine("a\n    var w = stdout_file" ++ ".writer(global.io(), &buf);\n") == 2);
}

fn expectStreamingStdio(name: []const u8, source: []const u8) !void {
    const line = positionalStdioLine(source) orelse return;
    std.debug.print("{s} line {d}: use writerStreaming for stdout and stderr\n", .{ name, line });
    return error.PositionalStdioWriter;
}

/// The first line that opens a positional writer on stdout or stderr.
fn positionalStdioLine(source: []const u8) ?usize {
    var lines = std.mem.splitScalar(u8, source, '\n');
    var number: usize = 1;
    while (lines.next()) |line| : (number += 1) {
        // Sample code the theme preview draws, not a writer.
        if (std.mem.indexOf(u8, line, "init.io") != null) continue;
        for ([_][]const u8{ "stdout()", "stderr()", "stdout", "stderr", "stdout_file", "stderr_file" }) |file| {
            var rest = line;
            while (std.mem.indexOf(u8, rest, file)) |at| {
                rest = rest[at + file.len ..];
                if (std.mem.startsWith(u8, rest, ".writer(")) return number;
            }
        }
    }
    return null;
}

test "cli help output failures get a text output hint" {
    var buffer: [512]u8 = undefined;
    const message = formatCliActionFailureMessage(&buffer, .version, error.ActionHelpOutputUnavailable);

    if (builtin.os.tag == .windows) {
        try std.testing.expect(std.mem.indexOf(u8, message, "+version") != null);
        try std.testing.expect(std.mem.indexOf(u8, message, "write help text") != null);
    } else {
        try std.testing.expectEqualStrings(
            "noctty +version failed: ActionHelpOutputUnavailable\n",
            message,
        );
    }
}

test "cli invalid handle errors stay generic" {
    const actions = [_]cli.ghostty.Action{
        .@"list-keybinds",
        .@"list-themes",
        .@"list-colors",
    };

    for (actions) |action| {
        var buffer: [256]u8 = undefined;
        const message = formatCliActionFailureMessage(&buffer, action, error.InvalidHandle);

        try std.testing.expect(std.mem.indexOf(u8, message, @tagName(action)) != null);
        try std.testing.expect(std.mem.indexOf(u8, message, "InvalidHandle") != null);
        try std.testing.expect(std.mem.indexOf(u8, message, "interactive terminal") == null);
    }
}

test "cli option failures say how options are written and where the help is" {
    inline for (@typeInfo(cli.ghostty.Action).@"enum".field_names) |name| {
        for ([_]anyerror{ error.InvalidField, error.InvalidValue, error.ValueRequired }) |err| {
            var buffer: [512]u8 = undefined;
            const message = formatCliActionFailureMessage(&buffer, @field(cli.ghostty.Action, name), err);
            try std.testing.expect(std.mem.startsWith(u8, message, "noctty +" ++ name ++ " failed: "));
            try std.testing.expect(std.mem.indexOf(u8, message, @errorName(err)) != null);
            try std.testing.expect(std.mem.indexOf(u8, message, "If an option is the problem") != null);
            try std.testing.expect(std.mem.indexOf(u8, message, "--name=value") != null);
            try std.testing.expect(std.mem.indexOf(u8, message, "`noctty +" ++ name ++ " --help`") != null);
        }
    }

    // Any other error keeps its one line.
    var buffer: [512]u8 = undefined;
    try std.testing.expectEqualStrings(
        "noctty +show-config failed: AccessDenied\n",
        formatCliActionFailureMessage(&buffer, .@"show-config", error.AccessDenied),
    );
}

test "cli generic failures still mention action and error name" {
    var buffer: [256]u8 = undefined;
    const message = formatCliActionFailureMessage(&buffer, .help, error.AccessDenied);

    try std.testing.expect(std.mem.indexOf(u8, message, "+help") != null);
    try std.testing.expect(std.mem.indexOf(u8, message, "AccessDenied") != null);
}
