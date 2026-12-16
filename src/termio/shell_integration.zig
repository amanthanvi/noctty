const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const EnvMap = std.process.Environ.Map;
const win32_powershell_install = @import("../apprt/win32_powershell_install.zig");
const windows_shell = @import("../config/windows_shell.zig");
const visual_studio = @import("../config/windows_visual_studio.zig");
const config = @import("../config.zig");
const homedir = @import("../os/homedir.zig");
const internal_os = @import("../os/main.zig");
const global = @import("../global.zig");

const log = std.log.scoped(.shell_integration);

/// Shell types we support
pub const Shell = enum {
    bash,
    elvish,
    fish,
    nushell,
    zsh,
    /// PowerShell 5.1+ / pwsh 7+. Detection covers `pwsh`, `pwsh.exe`,
    /// `powershell`, `powershell.exe`. Automatic injection only wraps
    /// interactive shell launches; explicit `-Command` / `-File` entry
    /// points are left untouched so exit behavior and payload semantics
    /// are preserved.
    powershell,
    /// Windows Command Prompt. `PROMPT` supplies prompt/cwd marks, and an
    /// optional Clink script supplies command-start/command-finish marks.
    cmd,
};

/// The result of setting up a shell integration.
pub const ShellIntegration = struct {
    /// The successfully-integrated shell.
    shell: Shell,

    /// The command to use to start the shell with the integration.
    /// In most cases this is identical to the command given but for
    /// bash in particular it may be different.
    ///
    /// The memory is allocated in the arena given to setup.
    command: config.Command,
};

/// Set up the command execution environment for automatic
/// integrated shell integration and return a ShellIntegration
/// struct describing the integration.  If integration fails
/// (shell type couldn't be detected, etc.), this will return null.
///
/// The allocator is used for temporary values and to allocate values
/// in the ShellIntegration result. It is expected to be an arena to
/// simplify cleanup.
///
/// `utf8_console` is Windows-only and only reaches PowerShell: it asks the
/// injected integration script to force UTF-8 console encodings.
pub fn setup(
    alloc_arena: Allocator,
    resource_dir: []const u8,
    command_: config.Command,
    env: *EnvMap,
    force_shell: ?Shell,
    utf8_console: bool,
) !?ShellIntegration {
    var command = if (builtin.os.tag == .windows)
        try windows_shell.executableCommand(alloc_arena, command_)
    else
        command_;
    const detected = if (builtin.os.tag != .windows and force_shell != null)
        null
    else
        try detectShell(alloc_arena, command);
    const shell: Shell = shell: {
        if (builtin.os.tag == .windows) {
            var iter = try command.argIterator(alloc_arena);
            defer iter.deinit();
            const exe = std.fs.path.basename(iter.next() orelse return null);
            if (std.ascii.eqlIgnoreCase(exe, "wsl") or
                std.ascii.eqlIgnoreCase(exe, "wsl.exe") or
                std.ascii.eqlIgnoreCase(exe, "ssh") or
                std.ascii.eqlIgnoreCase(exe, "ssh.exe")) return null;
            // A forced mode may identify a custom wrapper, but never replace
            // a recognized shell's integration in another Windows profile.
            if (detected) |v| break :shell v;
        }
        break :shell force_shell orelse detected orelse return null;
    };

    var shell_fallback = false;
    // Only these integrations rebuild argv. Cmd/zsh/Elvish keep the string
    // intact, so their expansion and quoting remain cmd's responsibility.
    if (builtin.os.tag == .windows and
        (shell == .bash or shell == .nushell or shell == .powershell))
    {
        if (command == .shell and windowsCommandNeedsShell(command.shell)) return null;
        var iter = try command.argIterator(alloc_arena);
        defer iter.deinit();
        const exe = iter.next() orelse return null;
        const bare = std.mem.indexOfAny(u8, exe, "\\/:") == null;
        // Explicit relative paths in a cmd string are relative to the pane's
        // cwd. CreateProcess's application name uses the app's cwd instead.
        if (command == .shell and !bare and !windows_shell.isDriveAbsolutePath(exe)) return null;
        // The program `command` starts.
        var program = exe;
        if (bare) {
            if (try windows_shell.lookupChildExecutable(alloc_arena, exe, env)) |path| {
                var argv: std.ArrayList([:0]const u8) = .empty;
                try argv.append(alloc_arena, path);
                while (iter.next()) |arg| try argv.append(alloc_arena, try alloc_arena.dupeSentinel(u8, arg, 0));
                command = .{ .direct = try argv.toOwnedSlice(alloc_arena) };
                program = path;
            } else if (command == .shell) {
                // Preserve main's integrated launch form when lookup cannot
                // resolve a native file: PowerShell was direct, Bash/Nu cmd.
                shell_fallback = shell != .powershell;
            }
        }

        // WSL's bash.exe launcher starts a Linux distribution, which neither
        // sees the ENV and GHOSTTY_* variables injection relies on (WSLENV
        // does not list them) nor leaves the `--posix` it would be given.
        if (shell == .bash and try windows_shell.isWslBashLauncherPath(alloc_arena, program)) return null;
    }

    const new_command: config.Command = switch (shell) {
        .bash => try setupBashWithLaunchForm(
            alloc_arena,
            command,
            resource_dir,
            env,
            shell_fallback,
        ),

        .nushell => try setupNushell(
            alloc_arena,
            command,
            resource_dir,
            env,
        ),

        .zsh => try setupZsh(
            alloc_arena,
            command,
            resource_dir,
            env,
        ),

        .elvish, .fish => xdg: {
            // Fish's MSYS/Cygwin loader needs a POSIX path list, unlike
            // native Elvish. Leave manual integration available until that
            // host-to-POSIX resource conversion can be verified.
            if (builtin.os.tag == .windows and shell == .fish) return null;
            if (!try setupXdgDataDirs(alloc_arena, resource_dir, env)) return null;
            break :xdg try command.clone(alloc_arena);
        },

        .powershell => try setupPowerShell(
            alloc_arena,
            command,
            resource_dir,
            utf8_console,
        ),

        .cmd => try setupCmd(
            alloc_arena,
            command,
            resource_dir,
            env,
        ),
    } orelse return null;

    return .{
        .shell = shell,
        .command = if (shell_fallback and shell == .nushell)
            (try windowsIntegratedShellCommand(alloc_arena, new_command.direct)) orelse return null
        else
            new_command,
    };
}

fn windowsIntegratedShellCommand(alloc: Allocator, argv: []const [:0]const u8) !?config.Command {
    var buf: std.Io.Writer.Allocating = .init(alloc);
    defer buf.deinit();
    for (argv, 0..) |arg, i| {
        if (i != 0) try buf.writer.writeByte(' ');
        try config.Command.writeDirectArg(&buf.writer, arg);
    }
    // Cmd still parses the serialized tail. Never turn quoted literal data
    // or an injected resource path into expansion or an exposed operator.
    if (windowsCommandNeedsShell(buf.written())) return null;
    return .{ .shell = try buf.toOwnedSliceSentinel(0) };
}

fn windowsCommandNeedsShell(value: []const u8) bool {
    var quoted = false;
    for (value) |c| {
        if (c == '"') quoted = !quoted;
        // Cmd expands these inside quotes too. A caret outside quotes can
        // escape a quote or operator, which an argv tokenizer cannot retain.
        // A newline terminates cmd's command line even inside quotes.
        if (c == '%' or c == '!' or c == '\r' or c == '\n' or
            (!quoted and std.mem.indexOfScalar(u8, "&|<>^()@", c) != null)) return true;
    }
    return quoted;
}

test "force shell" {
    const testing = std.testing;

    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var env = EnvMap.init(alloc);
    defer env.deinit();

    inline for (@typeInfo(Shell).@"enum".field_names) |field| {
        const shell = @field(Shell, field);

        var res: TmpResourcesDir = try .init(std.testing.allocator, shell);
        defer res.deinit();

        const command: config.Command = switch (shell) {
            .powershell => .{ .direct = &.{"pwsh.exe"} },
            .cmd => .{ .direct = &.{"cmd.exe"} },
            else => if (builtin.os.tag == .windows) .{ .direct = &.{"sh"} } else .{ .shell = "sh" },
        };

        const result = try setup(
            alloc,
            res.path,
            command,
            &env,
            shell,
            false,
        );
        if (((shell == .powershell or shell == .cmd) and
            builtin.os.tag != .windows) or
            (shell == .fish and builtin.os.tag == .windows))
        {
            try testing.expect(result == null);
        } else {
            try testing.expectEqual(shell, result.?.shell);
        }
    }
}

test "shell integration failure" {
    const testing = std.testing;

    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var env = EnvMap.init(alloc);
    defer env.deinit();

    const result = try setup(
        alloc,
        "/nonexistent",
        .{ .shell = "sh" },
        &env,
        null,
        false,
    );

    try testing.expect(result == null);
    try testing.expectEqual(0, env.count());
}

fn shellNameMatches(expected: []const u8, actual: []const u8) bool {
    return if (builtin.os.tag == .windows)
        std.ascii.eqlIgnoreCase(expected, actual)
    else
        std.mem.eql(u8, expected, actual);
}

pub fn detectShell(alloc: Allocator, command: config.Command) !?Shell {
    var arg_iter = try command.argIterator(alloc);
    defer arg_iter.deinit();

    const arg0 = arg_iter.next() orelse return null;
    const basename = std.fs.path.basename(arg0);
    const exe = if (builtin.os.tag == .windows and
        std.ascii.endsWithIgnoreCase(basename, ".exe"))
        basename[0 .. basename.len - 4]
    else
        basename;

    const shell = shellNamed(exe) orelse return null;
    if (shell == .bash) {
        // Apple distributes their own patched version of Bash 3.2
        // on macOS that disables the ENV-based POSIX startup path.
        // This means we're unable to perform our automatic shell
        // integration sequence in this specific environment.
        //
        // If we're running "/bin/bash" on Darwin, we can assume
        // we're using Apple's Bash because /bin is non-writable
        // on modern macOS due to System Integrity Protection.
        if (comptime builtin.target.os.tag.isDarwin()) {
            if (std.mem.eql(u8, "/bin/bash", arg0)) {
                return null;
            }
        }
    }
    return shell;
}

/// The shell a program's file name names, without `.exe` on Windows: the
/// names `detectShell` knows. `editor-command` refuses each of them
/// (`config/editor_command.zig`).
pub fn shellNamed(exe: []const u8) ?Shell {
    if (std.ascii.eqlIgnoreCase(exe, "bash") or std.ascii.eqlIgnoreCase(exe, "bash.exe")) return .bash;
    if (shellNameMatches("elvish", exe)) return .elvish;
    if (shellNameMatches("fish", exe)) return .fish;
    if (shellNameMatches("nu", exe)) return .nushell;
    if (shellNameMatches("zsh", exe)) return .zsh;

    // PowerShell — both Windows PowerShell (5.1) and pwsh (7+). Case-
    // insensitive match on the basename so `pwsh.EXE` from Explorer
    // drag-drop still resolves.
    if (std.ascii.eqlIgnoreCase(exe, "pwsh") or
        std.ascii.eqlIgnoreCase(exe, "pwsh.exe") or
        std.ascii.eqlIgnoreCase(exe, "powershell") or
        std.ascii.eqlIgnoreCase(exe, "powershell.exe"))
    {
        return .powershell;
    }

    if (std.ascii.eqlIgnoreCase(exe, "cmd") or
        std.ascii.eqlIgnoreCase(exe, "cmd.exe"))
    {
        return .cmd;
    }

    return null;
}

test "PKG08 full executable config path is detected before integration" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var arena = ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var res: TmpResourcesDir = try .init(alloc, .powershell);
    defer res.deinit();
    try res.tmp_dir.dir.createDir(std.testing.io, "PowerShell 7", .default_dir);
    try res.tmp_dir.dir.writeFile(std.testing.io, .{ .sub_path = "PowerShell 7/pwsh.exe", .data = "" });
    const path = try res.tmp_dir.dir.realPathFileAlloc(std.testing.io, "PowerShell 7/pwsh.exe", alloc);
    var env = EnvMap.init(alloc);
    const result = (try setup(alloc, res.path, .{
        .shell = try alloc.dupeSentinel(u8, path, 0),
    }, &env, null, false)).?;
    try std.testing.expectEqual(Shell.powershell, result.shell);
    try std.testing.expect(result.command == .direct);
    try std.testing.expectEqualStrings(path, result.command.direct[0]);
}

test "PKG08 native executable detection" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const cases = .{
        .{ "C:\\Program Files\\Fish\\fish.exe", Shell.fish },
        .{ "NU.EXE", Shell.nushell },
        .{ "ZSH.EXE", Shell.zsh },
        .{ "Elvish.exe", Shell.elvish },
    };
    inline for (cases) |case| {
        try std.testing.expectEqual(case[1], try detectShell(std.testing.allocator, .{ .direct = &.{case[0]} }));
    }
}

test "PKG08 forced modes preserve other Windows shell profiles" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var arena = ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var res: TmpResourcesDir = try .init(alloc, .bash);
    defer res.deinit();
    for ([_]Shell{ .bash, .zsh, .fish, .elvish, .nushell }) |forced| {
        for ([_][:0]const u8{ "pwsh.exe", "powershell.exe", "cmd.exe", "wsl.exe", "ssh.exe" }) |exe| {
            var env = EnvMap.init(alloc);
            const result = try setup(alloc, res.path, .{ .direct = &.{exe} }, &env, forced, false);
            try std.testing.expect(result == null or result.?.shell == .powershell or result.?.shell == .cmd);
            try std.testing.expect(env.get("GHOSTTY_BASH_INJECT") == null);
            try std.testing.expect(env.get("XDG_DATA_DIRS") == null);
        }
    }
}

test "PKG08 quoted bash invocation keeps argv while cmd strings keep expansion" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var arena = ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var res: TmpResourcesDir = try .init(alloc, .bash);
    defer res.deinit();
    var env = EnvMap.init(alloc);
    const result = (try setup(alloc, res.path, .{
        .shell = "\"C:\\Program Files\\Git\\bin\\bash.exe\" --login -i -- \"a b\"",
    }, &env, null, false)).?;
    try std.testing.expect(result.command == .direct);
    const expected = [_][]const u8{ "C:\\Program Files\\Git\\bin\\bash.exe", "--posix", "--login", "-i", "--", "a b" };
    try std.testing.expectEqual(expected.len, result.command.direct.len);
    for (expected, result.command.direct) |want, got| try std.testing.expectEqualStrings(want, got);
    var plain_env = EnvMap.init(alloc);
    try std.testing.expect(try setup(alloc, res.path, .{
        .shell = "bash --login && echo %USERPROFILE%",
    }, &plain_env, null, false) == null);
    try std.testing.expectEqual(@as(u32, 0), plain_env.count());
    try std.testing.expect(try setup(alloc, res.path, .{
        .shell = "bash.exe --rcfile !BASH_RCFILE! -i",
    }, &plain_env, null, false) == null);
    for ([_][:0]const u8{
        ".\\bash.exe --login -i", "C:bash.exe -i",         "\\bash.exe -i",
        "@bash.exe --login -i",   "(bash.exe --login -i)",
    }) |value| {
        try std.testing.expect(try setup(alloc, res.path, .{ .shell = value }, &plain_env, .bash, false) == null);
    }
}

test "PKG08 round2 quoted x86 bash path integrates" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var arena = ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var res: TmpResourcesDir = try .init(alloc, .bash);
    defer res.deinit();
    var env = EnvMap.init(alloc);
    const result = try setup(alloc, res.path, .{
        .shell = "\"C:\\Program Files (x86)\\Git\\bin\\bash.exe\" --login -i",
    }, &env, null, false);
    try std.testing.expect(result != null);
    try std.testing.expectEqualStrings("C:\\Program Files (x86)\\Git\\bin\\bash.exe", result.?.command.direct[0]);
}

test "PKG08 round2 quoted x86 powershell path integrates" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var arena = ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var res: TmpResourcesDir = try .init(alloc, .powershell);
    defer res.deinit();
    var env = EnvMap.init(alloc);
    const result = try setup(alloc, res.path, .{
        .shell = "\"C:\\Program Files (x86)\\PowerShell\\7\\pwsh.exe\" -NoLogo",
    }, &env, null, false);
    try std.testing.expect(result != null);
    try std.testing.expectEqualStrings("C:\\Program Files (x86)\\PowerShell\\7\\pwsh.exe", result.?.command.direct[0]);
}

test "PKG08 round2 cmd expansion keeps prompt integration" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var arena = ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var env = EnvMap.init(alloc);
    const value = "cmd.exe /k %X%\\a.cmd";
    const result = try setup(alloc, "C:\\unused", .{ .shell = value }, &env, null, false);
    try std.testing.expect(result != null);
    try std.testing.expectEqualStrings(value, result.?.command.shell);
    try std.testing.expect(std.mem.indexOf(u8, env.get("PROMPT").?, "133;A") != null);
    var bash_env = EnvMap.init(alloc);
    try std.testing.expect(try setup(alloc, "C:\\unused", .{
        .shell = "bash -i & echo x",
    }, &bash_env, null, false) == null);
    try std.testing.expectEqual(@as(u32, 0), bash_env.count());
}

test "PKG08 round2 bare bash uses child PATH" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var arena = ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var res: TmpResourcesDir = try .init(alloc, .bash);
    defer res.deinit();
    try res.tmp_dir.dir.writeFile(std.testing.io, .{ .sub_path = "bash.exe", .data = "child" });
    const expected = try res.tmp_dir.dir.realPathFileAlloc(std.testing.io, "bash.exe", alloc);
    var env = EnvMap.init(alloc);
    try env.put("PATH", try res.tmp_dir.dir.realPathFileAlloc(std.testing.io, ".", alloc));
    try env.put("PATHEXT", ".exe;.com");
    const result = (try setup(alloc, res.path, .{ .shell = "bash -i" }, &env, null, false)).?;
    try std.testing.expectEqualStrings(expected, result.command.direct[0]);
    try std.testing.expectEqualStrings("--posix", result.command.direct[1]);
}

test "PKG08 round2 bare powershell uses child PATH" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var arena = ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var res: TmpResourcesDir = try .init(alloc, .powershell);
    defer res.deinit();
    try res.tmp_dir.dir.writeFile(std.testing.io, .{ .sub_path = "pwsh.exe", .data = "child" });
    const expected = try res.tmp_dir.dir.realPathFileAlloc(std.testing.io, "pwsh.exe", alloc);
    var env = EnvMap.init(alloc);
    try env.put("Path", try res.tmp_dir.dir.realPathFileAlloc(std.testing.io, ".", alloc));
    try env.put("Pathext", ".exe;.com");
    const result = (try setup(alloc, res.path, .{ .shell = "pwsh -NoLogo" }, &env, null, false)).?;
    try std.testing.expectEqualStrings(expected, result.command.direct[0]);
}

test "PKG08 round3 unresolved shells retain their integrated launch forms" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var arena = ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    inline for (.{ Shell.bash, Shell.nushell, Shell.powershell }) |shell| {
        var env = EnvMap.init(alloc);
        try env.put("PATH", "relative;\\\\server\\share;\\??\\UNC\\server\\share");
        var res: TmpResourcesDir = try .init(alloc, shell);
        defer res.deinit();
        const value: [:0]const u8 = switch (shell) {
            .bash => "bash -i",
            .nushell => "nu",
            .powershell => "pwsh -NoLogo",
            else => unreachable,
        };
        const result = try setup(alloc, res.path, .{ .shell = value }, &env, null, false);
        try std.testing.expect(result != null);
        try std.testing.expectEqual(shell, result.?.shell);
        if (shell == .powershell) {
            try std.testing.expect(result.?.command == .direct);
            try std.testing.expectEqualStrings("pwsh", result.?.command.direct[0]);
            try std.testing.expectEqualStrings("-Command", result.?.command.direct[result.?.command.direct.len - 2]);
        } else {
            try std.testing.expect(result.?.command == .shell);
            try std.testing.expect(std.mem.startsWith(u8, result.?.command.shell, if (shell == .bash) "bash --posix -i" else "nu --execute "));
            if (shell == .bash) try std.testing.expect(env.get("GHOSTTY_BASH_INJECT") != null);
        }
    }
}

test "PKG08 round3 rejected bash fallback preserves environment" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var arena = ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var env = EnvMap.init(alloc);
    try env.put("PATH", "relative");
    try env.put("ENV", "user-env.sh");
    const before = env.count();
    var res: TmpResourcesDir = try .init(alloc, .bash);
    defer res.deinit();
    try std.testing.expect(try setup(alloc, res.path, .{
        .shell = "bash -i -- \"file&name.sh\"",
    }, &env, null, false) == null);
    try std.testing.expectEqualStrings("user-env.sh", env.get("ENV").?);
    try std.testing.expect(env.get("HISTFILE") == null);
    try std.testing.expectEqual(before, env.count());
}

test "PKG08 round2 cmd syntax screen respects double quotes" {
    for ([_][]const u8{
        "bash \"a&b|c<d>e^f(g)@h\"", "\"C:\\Program Files (x86)\\bash.exe\" -i",
    }) |value| try std.testing.expect(!windowsCommandNeedsShell(value));
    for ([_][]const u8{
        "bash -i & echo x",     "bash \"%X%\"",    "bash \"!X!\"",        "bash ^\"x\"",
        "bash (x)",             "bash @x",         "bash \"unterminated", "bash\r\necho x",
        "bash \"a\\\"& echo x", "bash \"a\r\nb\"",
    }) |value| try std.testing.expect(windowsCommandNeedsShell(value));
}

test detectShell {
    const testing = std.testing;
    const alloc = testing.allocator;

    try testing.expect(try detectShell(alloc, .{ .shell = "sh" }) == null);
    try testing.expectEqual(.bash, try detectShell(alloc, .{ .shell = "bash" }));
    try testing.expectEqual(.bash, try detectShell(alloc, .{ .shell = "BASH" }));
    try testing.expectEqual(.bash, try detectShell(alloc, .{
        .direct = &.{ "bash.exe", "--login", "-i" },
    }));
    if (builtin.target.os.tag == .windows) {
        try testing.expectEqual(.bash, try detectShell(alloc, .{
            .direct = &.{ "C:\\Program Files\\Git\\bin\\bash.exe", "--login", "-i" },
        }));
    }
    try testing.expectEqual(.elvish, try detectShell(alloc, .{ .shell = "elvish" }));
    try testing.expectEqual(.fish, try detectShell(alloc, .{ .shell = "fish" }));
    try testing.expectEqual(.nushell, try detectShell(alloc, .{ .shell = "nu" }));
    try testing.expectEqual(.zsh, try detectShell(alloc, .{ .shell = "zsh" }));
    try testing.expectEqual(.powershell, try detectShell(alloc, .{ .shell = "pwsh" }));
    try testing.expectEqual(.powershell, try detectShell(alloc, .{ .shell = "pwsh.exe" }));
    try testing.expectEqual(.powershell, try detectShell(alloc, .{ .shell = "powershell" }));
    try testing.expectEqual(.powershell, try detectShell(alloc, .{ .shell = "PowerShell.EXE" }));
    try testing.expectEqual(.powershell, try detectShell(alloc, .{ .shell = "\"C:\\Program Files\\PowerShell\\7\\pwsh.exe\" -NoProfile" }));
    try testing.expectEqual(.cmd, try detectShell(alloc, .{ .shell = "cmd" }));
    try testing.expectEqual(.cmd, try detectShell(alloc, .{ .shell = "cmd.exe" }));
    try testing.expectEqual(.cmd, try detectShell(alloc, .{
        .direct = &.{"C:\\Windows\\System32\\cmd.exe"},
    }));

    if (comptime builtin.target.os.tag.isDarwin()) {
        try testing.expect(try detectShell(alloc, .{ .shell = "/bin/bash" }) == null);
    }

    try testing.expectEqual(.bash, try detectShell(alloc, .{ .shell = "bash -c 'command'" }));
    try testing.expectEqual(.bash, try detectShell(alloc, .{ .shell = "\"/a b/bash\"" }));
}

const expected_powershell_bootstrap_suffix = "'; try { if ($ExecutionContext.SessionState.LanguageMode -ne 'FullLanguage') { Microsoft.PowerShell.Utility\\Write-Warning 'noctty PowerShell integration skipped: unsupported language mode.' -WarningAction Continue } else { $__ghostty_load_error_head = $null; if ($Error.Count) { $__ghostty_load_error_head = $Error[0] }; Microsoft.PowerShell.Core\\Import-Module ([Reflection.Assembly]::Load('Microsoft.PowerShell.Security').Location) -ErrorAction Stop; if ((Microsoft.PowerShell.Security\\Get-ExecutionPolicy -ErrorAction Stop) -eq 'AllSigned') { . $__ghostty_integration_path } else { . ([scriptblock]::Create([IO.File]::ReadAllText($__ghostty_integration_path))) } } } catch { while ($Error.Count -gt 0 -and -not [object]::ReferenceEquals($Error[0], $__ghostty_load_error_head)) { $Error.RemoveAt(0) }; Microsoft.PowerShell.Utility\\Write-Warning 'noctty PowerShell integration could not load (execution policy or script error).' -WarningAction Continue } }";

test "setup powershell: interactive direct command auto injects" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;

    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var env = EnvMap.init(alloc);
    defer env.deinit();

    var res: TmpResourcesDir = try .init(alloc, .powershell);
    defer res.deinit();

    const command: config.Command = .{ .direct = &.{ "pwsh.exe", "-NoProfile" } };
    const result = (try setup(alloc, res.path, command, &env, .powershell, false)).?;

    const expected_path = try std.fs.path.join(alloc, &.{ res.path, "shell-integration", "powershell", "integration.ps1" });
    defer alloc.free(expected_path);
    const expected_command = try std.fmt.allocPrint(
        alloc,
        "& {{ $__ghostty_utf8_console = $false; $__ghostty_integration_path = '{s}{s}",
        .{ expected_path, expected_powershell_bootstrap_suffix },
    );
    defer alloc.free(expected_command);

    try testing.expectEqual(.powershell, result.shell);
    try testing.expect(result.command == .direct);
    try testing.expectEqual(@as(usize, 5), result.command.direct.len);
    try testing.expectEqualStrings("pwsh.exe", result.command.direct[0]);
    try testing.expectEqualStrings("-NoProfile", result.command.direct[1]);
    try testing.expectEqualStrings("-NoExit", result.command.direct[2]);
    try testing.expectEqualStrings("-Command", result.command.direct[3]);
    try testing.expectEqualStrings(expected_command, result.command.direct[4]);
}

test "a user profile's PowerShell line is quoted again once integration rewrites its argv" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var env = EnvMap.init(alloc);
    defer env.deinit();
    var res: TmpResourcesDir = try .init(alloc, .powershell);
    defer res.deinit();

    // An interactive line gets the integration's `-NoExit -Command` appended,
    // so the line no longer describes the argv and is not used.
    const interactive = "pwsh.exe -NoLogo";
    const interactive_argv = try windows_shell.splitWindowsCommandLine(alloc, interactive);
    const integrated = (try setup(alloc, res.path, .{ .direct = interactive_argv }, &env, null, false)).?;
    try testing.expect(integrated.command.direct.len > interactive_argv.len);
    try testing.expect((try windows_shell.verbatimCommandLine(alloc, interactive, integrated.command.direct, false)) == null);

    // A `-Command` line is left alone (no integration, as in Windows
    // Terminal), so it runs exactly as written.
    const scripted = "pwsh.exe -NoExit -Command \"& { 'a b' }\"";
    const scripted_argv = try windows_shell.splitWindowsCommandLine(alloc, scripted);
    try testing.expect((try setup(alloc, res.path, .{ .direct = scripted_argv }, &env, null, false)) == null);
    try testing.expectEqualStrings(scripted, (try windows_shell.verbatimCommandLine(alloc, scripted, scripted_argv, false)).?);
}

test "setup powershell: a Developer PowerShell runs its script, then the integration" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var env = EnvMap.init(alloc);
    defer env.deinit();
    var res: TmpResourcesDir = try .init(alloc, .powershell);
    defer res.deinit();
    const integration_path = try std.fs.path.join(alloc, &.{ res.path, "shell-integration", "powershell", "integration.ps1" });
    const bootstrap = try std.fmt.allocPrint(
        alloc,
        "& {{ $__ghostty_utf8_console = $true; $__ghostty_integration_path = '{s}{s}",
        .{ integration_path, expected_powershell_bootstrap_suffix },
    );

    const instance: visual_studio.Instance = .{ .id = "6bb7cfd9", .path = "", .version_text = "", .version = visual_studio.version(18, 10), .install_date = 0, .suffix = "18" };
    const script = try visual_studio.devShellScript(alloc, "C:\\Program Files\\Microsoft Visual Studio\\18\\Community\\Common7\\Tools\\Microsoft.VisualStudio.DevShell.dll", instance, .x64);
    const shell = "C:\\Program Files\\PowerShell\\7\\pwsh.exe";
    // What `windows_shell.appendVisualStudioInstance` gives the profile.
    const profile_argv = [_][:0]const u8{ shell, "-NoExit", "-Command", try alloc.dupeSentinel(u8, script, 0) };
    const result = (try setup(alloc, res.path, .{ .direct = &profile_argv }, &env, null, true)).?;
    try testing.expectEqual(.powershell, result.shell);
    try testing.expectEqual(@as(usize, 4), result.command.direct.len);
    try testing.expectEqualStrings(shell, result.command.direct[0]);
    try testing.expectEqualStrings("-NoExit", result.command.direct[1]);
    try testing.expectEqualStrings("-Command", result.command.direct[2]);
    try testing.expectEqualStrings(try std.mem.concat(alloc, u8, &.{ script, "; ", bootstrap }), result.command.direct[3]);

    // A user profile that writes the same line gets the same; the line no
    // longer describes the argv, so the argv is quoted again (the script
    // holds no `"`, so nothing changes in that).
    const line = try std.fmt.allocPrint(alloc, "\"{s}\" -NoExit -Command \"{s}\"", .{ shell, script });
    const line_argv = try windows_shell.splitWindowsCommandLine(alloc, line);
    const from_line = (try setup(alloc, res.path, .{ .direct = line_argv }, &env, null, true)).?;
    try testing.expectEqualStrings(result.command.direct[3], from_line.command.direct[3]);
    try testing.expect((try windows_shell.verbatimCommandLine(alloc, line, from_line.command.direct, false)) == null);

    // A variant of the line is the user's own script, run as written.
    for ([_][]const [:0]const u8{
        &.{ shell, "-NoLogo", "-NoExit", "-Command", profile_argv[3] },
        &.{ shell, "-NoExit", "-Command", try std.mem.concatWithSentinel(alloc, u8, &.{ script, "; Set-Location C:\\src" }, 0) },
        &.{ shell, "-Command", profile_argv[3] },
    }) |argv| {
        try testing.expect((try setup(alloc, res.path, .{ .direct = argv }, &env, null, true)) == null);
    }
}

test "setup powershell: interactive shell command auto injects" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;

    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var env = EnvMap.init(alloc);
    defer env.deinit();

    var res: TmpResourcesDir = try .init(alloc, .powershell);
    defer res.deinit();
    try res.tmp_dir.dir.writeFile(std.testing.io, .{ .sub_path = "powershell.exe", .data = "" });
    try env.put("PATH", res.path);
    try env.put("PATHEXT", ".exe");
    const exe_path = try res.tmp_dir.dir.realPathFileAlloc(std.testing.io, "powershell.exe", alloc);

    const command: config.Command = .{ .shell = "powershell.exe -NoProfile" };
    const result = (try setup(alloc, res.path, command, &env, .powershell, false)).?;

    const expected_path = try std.fs.path.join(alloc, &.{ res.path, "shell-integration", "powershell", "integration.ps1" });
    defer alloc.free(expected_path);
    const expected_command = try std.fmt.allocPrint(
        alloc,
        "& {{ $__ghostty_utf8_console = $false; $__ghostty_integration_path = '{s}{s}",
        .{ expected_path, expected_powershell_bootstrap_suffix },
    );
    defer alloc.free(expected_command);

    try testing.expectEqual(.powershell, result.shell);
    try testing.expect(result.command == .direct);
    try testing.expectEqual(@as(usize, 5), result.command.direct.len);
    try testing.expectEqualStrings(exe_path, result.command.direct[0]);
    try testing.expectEqualStrings("-NoProfile", result.command.direct[1]);
    try testing.expectEqualStrings("-NoExit", result.command.direct[2]);
    try testing.expectEqualStrings("-Command", result.command.direct[3]);
    try testing.expectEqualStrings(expected_command, result.command.direct[4]);
}

test "setup powershell: interactive shell command with quoted exe path auto injects" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;

    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var env = EnvMap.init(alloc);
    defer env.deinit();

    var res: TmpResourcesDir = try .init(alloc, .powershell);
    defer res.deinit();

    const command: config.Command = .{ .shell = "\"C:\\Program Files\\PowerShell\\7\\pwsh.exe\" -NoProfile" };
    const result = (try setup(alloc, res.path, command, &env, .powershell, false)).?;

    const expected_path = try std.fs.path.join(alloc, &.{ res.path, "shell-integration", "powershell", "integration.ps1" });
    defer alloc.free(expected_path);
    const expected_command = try std.fmt.allocPrint(
        alloc,
        "& {{ $__ghostty_utf8_console = $false; $__ghostty_integration_path = '{s}{s}",
        .{ expected_path, expected_powershell_bootstrap_suffix },
    );
    defer alloc.free(expected_command);

    try testing.expectEqual(.powershell, result.shell);
    try testing.expect(result.command == .direct);
    try testing.expectEqual(@as(usize, 5), result.command.direct.len);
    try testing.expectEqualStrings("C:\\Program Files\\PowerShell\\7\\pwsh.exe", result.command.direct[0]);
    try testing.expectEqualStrings("-NoProfile", result.command.direct[1]);
    try testing.expectEqualStrings("-NoExit", result.command.direct[2]);
    try testing.expectEqualStrings("-Command", result.command.direct[3]);
    try testing.expectEqualStrings(expected_command, result.command.direct[4]);
}

test "setup powershell: explicit command launch is not wrapped" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;

    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var env = EnvMap.init(alloc);
    defer env.deinit();

    var res: TmpResourcesDir = try .init(alloc, .powershell);
    defer res.deinit();

    const result = try setup(
        alloc,
        res.path,
        .{ .direct = &.{ "pwsh.exe", "-Command", "Get-Date" } },
        &env,
        .powershell,
        false,
    );

    try testing.expect(result == null);
}

test "setup powershell: explicit short command launch is not wrapped" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;

    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var env = EnvMap.init(alloc);
    defer env.deinit();

    var res: TmpResourcesDir = try .init(alloc, .powershell);
    defer res.deinit();
    try res.tmp_dir.dir.writeFile(std.testing.io, .{ .sub_path = "pwsh.exe", .data = "" });
    try env.put("PATH", res.path);

    const result = try setup(
        alloc,
        res.path,
        .{ .shell = "pwsh.exe -c Get-Date" },
        &env,
        .powershell,
        false,
    );

    try testing.expect(result == null);
}

test "setup powershell: explicit command prefix launch is not wrapped" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;

    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var env = EnvMap.init(alloc);
    defer env.deinit();

    var res: TmpResourcesDir = try .init(alloc, .powershell);
    defer res.deinit();
    try res.tmp_dir.dir.writeFile(std.testing.io, .{ .sub_path = "powershell.exe", .data = "" });
    try env.put("PATH", res.path);

    const result = try setup(
        alloc,
        res.path,
        .{ .shell = "powershell.exe -Com Get-Date" },
        &env,
        .powershell,
        false,
    );

    try testing.expect(result == null);
}

test "setup powershell: slash-prefixed interactive launch auto injects" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;

    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var env = EnvMap.init(alloc);
    defer env.deinit();

    var res: TmpResourcesDir = try .init(alloc, .powershell);
    defer res.deinit();
    try res.tmp_dir.dir.writeFile(std.testing.io, .{ .sub_path = "pwsh.exe", .data = "" });
    try env.put("PATH", res.path);
    const exe_path = try res.tmp_dir.dir.realPathFileAlloc(std.testing.io, "pwsh.exe", alloc);

    const command: config.Command = .{ .shell = "pwsh.exe /NoProfile" };
    const result = (try setup(alloc, res.path, command, &env, .powershell, false)).?;

    const expected_path = try std.fs.path.join(alloc, &.{ res.path, "shell-integration", "powershell", "integration.ps1" });
    defer alloc.free(expected_path);
    const expected_command = try std.fmt.allocPrint(
        alloc,
        "& {{ $__ghostty_utf8_console = $false; $__ghostty_integration_path = '{s}{s}",
        .{ expected_path, expected_powershell_bootstrap_suffix },
    );
    defer alloc.free(expected_command);

    try testing.expectEqual(.powershell, result.shell);
    try testing.expect(result.command == .direct);
    try testing.expectEqual(@as(usize, 5), result.command.direct.len);
    try testing.expectEqualStrings(exe_path, result.command.direct[0]);
    try testing.expectEqualStrings("/NoProfile", result.command.direct[1]);
    try testing.expectEqualStrings("-NoExit", result.command.direct[2]);
    try testing.expectEqualStrings("-Command", result.command.direct[3]);
    try testing.expectEqualStrings(expected_command, result.command.direct[4]);
}

test "setup powershell: slash version launch is not wrapped" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;

    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var env = EnvMap.init(alloc);
    defer env.deinit();

    var res: TmpResourcesDir = try .init(alloc, .powershell);
    defer res.deinit();
    try res.tmp_dir.dir.writeFile(std.testing.io, .{ .sub_path = "powershell.exe", .data = "" });
    try env.put("PATH", res.path);

    const result = try setup(
        alloc,
        res.path,
        .{ .shell = "powershell.exe /Version" },
        &env,
        .powershell,
        false,
    );

    try testing.expect(result == null);
}

fn setupPowerShell(
    alloc: Allocator,
    command: config.Command,
    resource_dir: []const u8,
    utf8_console: bool,
) !?config.Command {
    if (builtin.os.tag != .windows) return null;

    const integration_path = try std.fs.path.join(
        alloc,
        &.{ resource_dir, "shell-integration", "powershell", "integration.ps1" },
    );
    defer alloc.free(integration_path);

    std.Io.Dir.accessAbsolute(global.io(), integration_path, .{}) catch return null;

    var arg_iter = try command.argIterator(alloc);
    defer arg_iter.deinit();

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(alloc);
    while (arg_iter.next()) |arg| {
        try argv.append(alloc, arg);
    }

    // A Developer PowerShell profile's `-Command` script runs first, as it
    // does on its own, and the integration loads after it. No other
    // `-Command` line is wrapped (`visual_studio.devShellPrelude`).
    const prelude = visual_studio.devShellPrelude(argv.items);
    const injected = (try win32_powershell_install.buildInjectedArgvAfter(
        alloc,
        // The shell and its `-NoExit`, without `-Command` and the script.
        if (prelude != null) argv.items[0 .. argv.items.len - 2] else argv.items,
        prelude,
        integration_path,
        utf8_console,
    )) orelse return null;

    return .{ .direct = injected };
}

const cmd_default_prompt = "$P$G";
// `redraw=0` tells the terminal that cmd will not redraw its prompt after a
// resize. Without it the terminal clears the prompt rows on every resize,
// expecting the shell to paint them again. Plain cmd never does and ConPTY
// sends nothing after a resize, so the prompt vanished and left the cursor
// alone on a blank row.
const cmd_prompt_osc_a = "$E]133;A;redraw=0$E\\";
// A prompt that already carries this bare start mark brings its own
// integration, and is left alone as it always has been.
const cmd_prompt_user_osc_a = "$E]133;A$E\\";
// OSC 9;9 feeds the same cwd handler as OSC 7, so use its accepted URI form.
// The kitty scheme keeps cmd's unescaped `$P` Windows path intact.
const cmd_prompt_cwd = "$E]9;9;kitty-shell-cwd://localhost/$P$E\\";
const cmd_prompt_mark_prefix = cmd_prompt_osc_a ++ cmd_prompt_cwd;
// cmd never requests Kitty keys, modifyOtherKeys or Kitty paste events (mode
// 5522). Recover modes left by an abnormally exited TUI when the shell next
// owns the terminal: a paste would otherwise reach the prompt as an OSC 5522
// event. Do not reset on generic OSC 133 A: Kitty-aware shells use it too.
const cmd_prompt_prefix = "$E[<99u$E[>4;0m$E[?5522l" ++ cmd_prompt_mark_prefix;
// What releases before the paste-event reset put in front of the prompt. A
// cmd started from one of them inherits it through PROMPT, and gets today's
// prefix in its place rather than a second set of resets.
const cmd_prompt_keyboard_prefix = "$E[<99u$E[>4;0m" ++ cmd_prompt_mark_prefix;
// What releases before `redraw=0` put in front of the prompt. A cmd started
// from one of them inherits it through PROMPT, and gets today's prefix in its
// place rather than a second wrapping.
const cmd_prompt_legacy_prefix = cmd_prompt_user_osc_a ++ cmd_prompt_cwd;
const cmd_prompt_suffix = "$E]133;B$E\\";
/// cmd's PROMPT parser consumes `$` plus the character that follows it as a
/// single code, and `$$` is a literal `$`. A user prompt ending in an odd
/// number of `$` therefore pairs its dangling `$` with the `$E` that opens our
/// suffix: `E]133;B` would print as visible text and the prompt region would
/// never be closed. `$S` expands to one space, so it absorbs the dangling `$`
/// without dropping any of the user's prompt.
/// https://learn.microsoft.com/en-us/windows-server/administration/windows-commands/prompt
const cmd_prompt_dollar_separator = "S";

fn cmdPromptEndsInDanglingDollar(prompt: []const u8) bool {
    var trailing: usize = 0;
    while (trailing < prompt.len and
        prompt[prompt.len - 1 - trailing] == '$') : (trailing += 1)
    {}
    return trailing % 2 == 1;
}

/// Build a cmd PROMPT value that preserves the user's prompt while adding
/// prompt boundaries and the current working directory. `$E` is ESC in cmd's
/// PROMPT syntax; ESC followed by `\\` terminates each OSC sequence.
fn buildCmdPrompt(alloc: Allocator, existing: ?[]const u8) ![]u8 {
    if (existing) |current| {
        if (std.mem.indexOf(u8, current, cmd_prompt_prefix) != null) {
            return try alloc.dupe(u8, current);
        }
        // The keyboard-only prefix ends in the mark prefix, so it is looked
        // for first.
        for ([_][]const u8{
            cmd_prompt_keyboard_prefix,
            cmd_prompt_mark_prefix,
            cmd_prompt_legacy_prefix,
        }) |old_prefix| {
            if (std.mem.indexOf(u8, current, old_prefix)) |at| {
                return try std.mem.concat(alloc, u8, &.{
                    current[0..at],
                    cmd_prompt_prefix,
                    current[at + old_prefix.len ..],
                });
            }
        }
        if (std.mem.indexOf(u8, current, cmd_prompt_user_osc_a) != null) {
            return try alloc.dupe(u8, current);
        }
    }

    const body = existing orelse cmd_default_prompt;
    const separator: []const u8 = if (cmdPromptEndsInDanglingDollar(body))
        cmd_prompt_dollar_separator
    else
        "";

    return try std.fmt.allocPrint(
        alloc,
        "{s}{s}{s}{s}",
        .{ cmd_prompt_prefix, body, separator, cmd_prompt_suffix },
    );
}

fn composeCmdClinkPath(
    alloc: Allocator,
    existing: ?[]const u8,
    integration_dir: []const u8,
) ![]u8 {
    const current = existing orelse "";
    if (current.len == 0) return try alloc.dupe(u8, integration_dir);

    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(alloc);
    try result.appendSlice(alloc, integration_dir);

    var dirs = std.mem.splitScalar(u8, current, ';');
    while (dirs.next()) |raw_dir| {
        const dir = std.mem.trim(u8, raw_dir, " \t\"");
        if (std.ascii.eqlIgnoreCase(dir, integration_dir)) continue;
        try result.append(alloc, ';');
        try result.appendSlice(alloc, raw_dir);
    }

    return try result.toOwnedSlice(alloc);
}

fn cmdClinkIntegrationDirSafe(integration_dir: []const u8) bool {
    return std.mem.indexOfScalar(u8, integration_dir, ';') == null;
}

fn setupCmd(
    alloc: Allocator,
    command: config.Command,
    resource_dir: []const u8,
    env: *EnvMap,
) !?config.Command {
    if (builtin.os.tag != .windows) return null;
    if (!isInteractiveCmd(alloc, command)) return null;

    const prompt = try buildCmdPrompt(alloc, env.get("PROMPT"));
    defer alloc.free(prompt);
    try env.put("PROMPT", prompt);

    const integration_dir = try std.fs.path.join(alloc, &.{
        resource_dir,
        "shell-integration",
        "cmd",
    });
    defer alloc.free(integration_dir);

    if (!cmdClinkIntegrationDirSafe(integration_dir)) {
        log.warn(
            "cmd Clink integration disabled because its path contains a semicolon path={s}",
            .{integration_dir},
        );
        return try command.clone(alloc);
    }

    const script_path = try std.fs.path.join(alloc, &.{
        integration_dir,
        "noctty-shell-integration.lua",
    });
    defer alloc.free(script_path);

    // Clink can be activated by AutoRun or a launcher without being on PATH.
    // Only active Clink reads CLINK_PATH; it is inert in a plain cmd session.
    if (fileExistsAbsolute(script_path)) {
        const clink_path = try composeCmdClinkPath(
            alloc,
            env.get("CLINK_PATH"),
            integration_dir,
        );
        defer alloc.free(clink_path);
        try env.put("CLINK_PATH", clink_path);
    } else {
        log.warn("cmd Clink integration script is unavailable path={s}", .{script_path});
    }
    return try command.clone(alloc);
}

fn isInteractiveCmd(alloc: Allocator, command: config.Command) bool {
    var arg_iter = command.argIterator(alloc) catch return false;
    defer arg_iter.deinit();

    _ = arg_iter.next() orelse return false;
    while (arg_iter.next()) |arg| {
        if (cmdMode(arg)) |keep_open| return keep_open;
    }
    return true;
}

fn cmdMode(arg: []const u8) ?bool {
    if (arg.len < 2 or arg[0] != '/') return null;

    var index: usize = 0;
    while (index + 1 < arg.len) : (index += 1) {
        if (arg[index] != '/') continue;
        switch (std.ascii.toLower(arg[index + 1])) {
            'c', 'r' => return false,
            'k' => return true,
            else => {},
        }
    }

    return null;
}

fn fileExistsAbsolute(path: []const u8) bool {
    std.Io.Dir.accessAbsolute(global.io(), path, .{}) catch return false;
    return true;
}

test "cmd prompt construction defaults and preserves escapes" {
    const testing = std.testing;

    const prompt = try buildCmdPrompt(testing.allocator, null);
    defer testing.allocator.free(prompt);

    try testing.expectEqualStrings(
        "$E[<99u$E[>4;0m$E[?5522l$E]133;A;redraw=0$E\\$E]9;9;kitty-shell-cwd://localhost/$P$E\\$P$G$E]133;B$E\\",
        prompt,
    );
}

test "cmd prompt construction preserves user prompt" {
    const testing = std.testing;

    const prompt = try buildCmdPrompt(testing.allocator, "[$T] $P$_$$ ");
    defer testing.allocator.free(prompt);

    try testing.expectEqualStrings(
        "$E[<99u$E[>4;0m$E[?5522l$E]133;A;redraw=0$E\\$E]9;9;kitty-shell-cwd://localhost/$P$E\\[$T] $P$_$$ $E]133;B$E\\",
        prompt,
    );
}

test "cmd prompt construction separates a dangling trailing dollar" {
    const testing = std.testing;

    try testing.expect(cmdPromptEndsInDanglingDollar("$P$G$"));
    try testing.expect(cmdPromptEndsInDanglingDollar("$"));
    try testing.expect(cmdPromptEndsInDanglingDollar("$P$$$"));
    try testing.expect(!cmdPromptEndsInDanglingDollar("$P$G"));
    try testing.expect(!cmdPromptEndsInDanglingDollar("$P$$"));
    try testing.expect(!cmdPromptEndsInDanglingDollar("$P$$$$"));
    try testing.expect(!cmdPromptEndsInDanglingDollar("$P$G "));
    try testing.expect(!cmdPromptEndsInDanglingDollar(""));

    // Without the separator this would emit `$$E]133;B`, which cmd renders as
    // a literal `$` followed by the visible text `E]133;B`.
    const dangling = try buildCmdPrompt(testing.allocator, "$P$G$");
    defer testing.allocator.free(dangling);
    try testing.expectEqualStrings(
        "$E[<99u$E[>4;0m$E[?5522l$E]133;A;redraw=0$E\\$E]9;9;kitty-shell-cwd://localhost/$P$E\\$P$G$S$E]133;B$E\\",
        dangling,
    );

    // An even trailing run is already self-escaping and is left alone.
    const balanced = try buildCmdPrompt(testing.allocator, "$P$G$$");
    defer testing.allocator.free(balanced);
    try testing.expectEqualStrings(
        "$E[<99u$E[>4;0m$E[?5522l$E]133;A;redraw=0$E\\$E]9;9;kitty-shell-cwd://localhost/$P$E\\$P$G$$$E]133;B$E\\",
        balanced,
    );

    // Re-wrapping the separated prompt must still be a no-op.
    const repeated = try buildCmdPrompt(testing.allocator, dangling);
    defer testing.allocator.free(repeated);
    try testing.expectEqualStrings(dangling, repeated);
}

test "cmd prompt construction is idempotent" {
    const testing = std.testing;

    const prompt = try buildCmdPrompt(testing.allocator, "[$T] $P$_$$ ");
    defer testing.allocator.free(prompt);
    const repeated = try buildCmdPrompt(testing.allocator, prompt);
    defer testing.allocator.free(repeated);
    const clink_prefixed = try std.fmt.allocPrint(
        testing.allocator,
        "C\x08L\x08I\x08N\x08K\x08 \x08{s}",
        .{prompt},
    );
    defer testing.allocator.free(clink_prefixed);
    const prefixed_repeated = try buildCmdPrompt(
        testing.allocator,
        clink_prefixed,
    );
    defer testing.allocator.free(prefixed_repeated);

    try testing.expectEqualStrings(prompt, repeated);
    try testing.expectEqualStrings(clink_prefixed, prefixed_repeated);
}

test "PKG16 cmd prompt upgrades inherited marks without duplicating them" {
    const alloc = std.testing.allocator;
    const old = "clink:" ++ cmd_prompt_mark_prefix ++ "$P$G" ++ cmd_prompt_suffix;
    const upgraded = try buildCmdPrompt(alloc, old);
    defer alloc.free(upgraded);
    const expected = "clink:" ++ cmd_prompt_prefix ++ "$P$G" ++ cmd_prompt_suffix;
    try std.testing.expectEqualStrings(expected, upgraded);
    const repeated = try buildCmdPrompt(alloc, upgraded);
    defer alloc.free(repeated);
    try std.testing.expectEqualStrings(expected, repeated);
}

test "cmd prompt construction upgrades a prompt wrapped before the paste-event reset" {
    const alloc = std.testing.allocator;

    // A cmd started from a release that reset only the keyboard modes
    // inherits that PROMPT: it gets the whole reset once, not a second set.
    const keyboard_only = "$E[<99u$E[>4;0m$E]133;A;redraw=0$E\\$E]9;9;kitty-shell-cwd://localhost/$P$E\\[$T] $P$_$$ $E]133;B$E\\";
    const upgraded = try buildCmdPrompt(alloc, keyboard_only);
    defer alloc.free(upgraded);
    const fresh = try buildCmdPrompt(alloc, "[$T] $P$_$$ ");
    defer alloc.free(fresh);
    try std.testing.expectEqualStrings(fresh, upgraded);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, upgraded, "$E[<99u"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, upgraded, "$E[?5522l"));

    // In place behind Clink's own prefix, and stable once upgraded.
    const clink = "C\x08L\x08I\x08N\x08K\x08 \x08";
    const clink_upgraded = try buildCmdPrompt(alloc, clink ++ keyboard_only);
    defer alloc.free(clink_upgraded);
    const clink_fresh = try std.mem.concat(alloc, u8, &.{ clink, fresh });
    defer alloc.free(clink_fresh);
    try std.testing.expectEqualStrings(clink_fresh, clink_upgraded);
    const repeated = try buildCmdPrompt(alloc, upgraded);
    defer alloc.free(repeated);
    try std.testing.expectEqualStrings(upgraded, repeated);
}

test "cmd prompt construction upgrades a prompt wrapped before redraw=0" {
    const testing = std.testing;

    // A cmd started from a release that wrapped the prompt without
    // `redraw=0` inherits that PROMPT. Wrapping it again would double every
    // mark, and leaving it alone would keep erasing it on every resize.
    const legacy = "$E]133;A$E\\$E]9;9;kitty-shell-cwd://localhost/$P$E\\[$T] $P$_$$ $E]133;B$E\\";
    const upgraded = try buildCmdPrompt(testing.allocator, legacy);
    defer testing.allocator.free(upgraded);
    const fresh = try buildCmdPrompt(testing.allocator, "[$T] $P$_$$ ");
    defer testing.allocator.free(fresh);
    try testing.expectEqualStrings(fresh, upgraded);

    // Clink hands the prompt back with its own prefix in front, so the
    // upgrade happens in place.
    const clink = "C\x08L\x08I\x08N\x08K\x08 \x08";
    const clink_upgraded = try buildCmdPrompt(testing.allocator, clink ++ legacy);
    defer testing.allocator.free(clink_upgraded);
    const clink_fresh = try std.mem.concat(testing.allocator, u8, &.{ clink, fresh });
    defer testing.allocator.free(clink_fresh);
    try testing.expectEqualStrings(clink_fresh, clink_upgraded);
}

test "cmd prompt construction leaves a user's own prompt marks alone" {
    const testing = std.testing;

    const own = "$E]133;A$E\\$P$G$E]133;B$E\\";
    const kept = try buildCmdPrompt(testing.allocator, own);
    defer testing.allocator.free(kept);
    try testing.expectEqualStrings(own, kept);
}

/// Draw `prompt` the way cmd would at `C:\work`, into a fresh terminal, then
/// resize it and return what is left on screen.
fn cmdPromptAfterResizeForTest(alloc: Allocator, prompt: []const u8) ![]const u8 {
    const terminalpkg = @import("../terminal/main.zig");

    var drawn: std.ArrayList(u8) = .empty;
    defer drawn.deinit(alloc);
    var i: usize = 0;
    while (i < prompt.len) : (i += 1) {
        if (prompt[i] != '$') {
            try drawn.append(alloc, prompt[i]);
            continue;
        }
        i += 1;
        switch (prompt[i]) {
            'E' => try drawn.append(alloc, 0x1b),
            'P' => try drawn.appendSlice(alloc, "C:\\work"),
            'G' => try drawn.append(alloc, '>'),
            else => return error.UnexpectedPromptCode,
        }
    }

    var t: terminalpkg.Terminal = try .init(std.testing.io, alloc, .{ .cols = 20, .rows = 5 });
    defer t.deinit(alloc);
    var stream = t.vtStream();
    defer stream.deinit();
    stream.nextSlice("dir\r\nsome output\r\n");
    stream.nextSlice(drawn.items);

    try t.resize(alloc, .{ .cols = 20, .rows = 8 });
    return try t.plainString(alloc);
}

test "cmd prompt survives a resize because it declares redraw=0" {
    const testing = std.testing;

    const prompt = try buildCmdPrompt(testing.allocator, null);
    defer testing.allocator.free(prompt);
    const screen = try cmdPromptAfterResizeForTest(testing.allocator, prompt);
    defer testing.allocator.free(screen);
    try testing.expectEqualStrings("dir\nsome output\nC:\\work>", screen);

    // The control: the same prompt without `redraw=0`, which is what cmd
    // got before. The terminal clears it expecting a redraw that never
    // comes, leaving the cursor on an empty row.
    const legacy = "$E]133;A$E\\$E]9;9;kitty-shell-cwd://localhost/$P$E\\$P$G$E]133;B$E\\";
    const legacy_screen = try cmdPromptAfterResizeForTest(testing.allocator, legacy);
    defer testing.allocator.free(legacy_screen);
    try testing.expectEqualStrings("dir\nsome output", legacy_screen);
}

/// Like `cmdPromptAfterResizeForTest`, but reads cmd's PROMPT codes
/// case-insensitively, as cmd does (`$e` is `$E`), and can leave a command
/// running with output still arriving when the window is resized.
fn cmdScreenAfterResizeForTest(
    alloc: Allocator,
    prompt: []const u8,
    running_output: []const u8,
) ![]const u8 {
    const terminalpkg = @import("../terminal/main.zig");

    var drawn: std.ArrayList(u8) = .empty;
    defer drawn.deinit(alloc);
    var i: usize = 0;
    while (i < prompt.len) : (i += 1) {
        if (prompt[i] != '$') {
            try drawn.append(alloc, prompt[i]);
            continue;
        }
        i += 1;
        switch (std.ascii.toUpper(prompt[i])) {
            'E' => try drawn.append(alloc, 0x1b),
            'P' => try drawn.appendSlice(alloc, "C:\\work"),
            'G' => try drawn.append(alloc, '>'),
            else => return error.UnexpectedPromptCode,
        }
    }

    var t: terminalpkg.Terminal = try .init(std.testing.io, alloc, .{ .cols = 30, .rows = 8 });
    defer t.deinit(alloc);
    var stream = t.vtStream();
    defer stream.deinit();
    stream.nextSlice("dir\r\nsome output\r\n");
    stream.nextSlice(drawn.items);
    if (running_output.len > 0) {
        stream.nextSlice("ping -t x");
        // noctty writes Enter; cmd has no C mark.
        t.screens.active.semanticPromptInputSubmitted();
        stream.nextSlice(running_output);
    }

    try t.resize(alloc, .{ .cols = 24, .rows = 8 });
    return try t.plainString(alloc);
}

// The prompt the Windows Terminal shell-integration docs tell cmd users to
// `setx`. Its `$e` is lowercase, so `buildCmdPrompt` does not recognise the
// marks as the user's own and wraps it, and each prompt then carries
// noctty's A;redraw=0 followed by the docs' D and bare A.
const wt_docs_cmd_prompt = "$e]133;D$e\\$e]133;A$e\\$e]9;9;$P$e\\$P$G$e]133;B$e\\";

test "cmd: the Windows Terminal docs' PROMPT survives a resize" {
    const testing = std.testing;

    const prompt = try buildCmdPrompt(testing.allocator, wt_docs_cmd_prompt);
    defer testing.allocator.free(prompt);
    try testing.expect(std.mem.startsWith(u8, prompt, cmd_prompt_prefix));

    const screen = try cmdScreenAfterResizeForTest(testing.allocator, prompt, "");
    defer testing.allocator.free(screen);
    try testing.expect(std.mem.indexOf(u8, screen, "C:\\work>") != null);
}

test "cmd: the Windows Terminal docs' PROMPT keeps a running command's output through a resize" {
    // cmd has no C mark, so a running command's output is still inside the
    // prompt's input region. If the docs' bare A had switched prompt
    // clearing back on, a resize would erase everything since the prompt.
    const testing = std.testing;

    const prompt = try buildCmdPrompt(testing.allocator, wt_docs_cmd_prompt);
    defer testing.allocator.free(prompt);

    const screen = try cmdScreenAfterResizeForTest(
        testing.allocator,
        prompt,
        "\r\nReply one\r\nReply two\r\n",
    );
    defer testing.allocator.free(screen);
    try testing.expect(std.mem.indexOf(u8, screen, "Reply two") != null);
}

test "cmd Clink path composition prepends once and rejects semicolons" {
    const testing = std.testing;

    const empty = try composeCmdClinkPath(testing.allocator, "", "C:\\noctty\\cmd");
    defer testing.allocator.free(empty);
    try testing.expectEqualStrings("C:\\noctty\\cmd", empty);

    const existing = try composeCmdClinkPath(
        testing.allocator,
        "C:\\user\\clink;D:\\shared\\clink",
        "C:\\noctty\\cmd",
    );
    defer testing.allocator.free(existing);
    try testing.expectEqualStrings(
        "C:\\noctty\\cmd;C:\\user\\clink;D:\\shared\\clink",
        existing,
    );

    const idempotent = try composeCmdClinkPath(
        testing.allocator,
        existing,
        "C:\\noctty\\cmd",
    );
    defer testing.allocator.free(idempotent);
    try testing.expectEqualStrings(existing, idempotent);

    const repeated = try composeCmdClinkPath(
        testing.allocator,
        "C:\\user\\clink;C:\\noctty\\cmd;D:\\shared\\clink",
        "C:\\noctty\\cmd",
    );
    defer testing.allocator.free(repeated);
    try testing.expectEqualStrings(
        "C:\\noctty\\cmd;C:\\user\\clink;D:\\shared\\clink",
        repeated,
    );

    try testing.expect(cmdClinkIntegrationDirSafe("C:\\noctty\\cmd"));
    try testing.expect(!cmdClinkIntegrationDirSafe("C:\\unsafe;path\\cmd"));
}

test "cmd Clink setup fails closed for semicolon integration path" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    try tmp_dir.dir.createDirPath(std.testing.io, "resources;unsafe/shell-integration/cmd");
    try tmp_dir.dir.writeFile(std.testing.io, .{
        .sub_path = "resources;unsafe/shell-integration/cmd/noctty-shell-integration.lua",
        .data = "",
    });

    const root = try tmp_dir.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    const resource_dir = try std.fs.path.join(alloc, &.{ root, "resources;unsafe" });

    var env = EnvMap.init(alloc);
    defer env.deinit();
    try env.put("CLINK_PATH", "C:\\trusted\\clink");

    _ = (try setupCmd(
        alloc,
        .{ .direct = &.{"cmd.exe"} },
        resource_dir,
        &env,
    )).?;
    try testing.expectEqualStrings("C:\\trusted\\clink", env.get("CLINK_PATH").?);
}

test "PKG48 cmd exposes Clink script without an installed executable" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var resources = try TmpResourcesDir.init(alloc, .cmd);
    defer resources.deinit();
    var env = EnvMap.init(alloc);
    defer env.deinit();
    // No PATH or LOCALAPPDATA: a Clink launched through AutoRun need not be
    // discoverable there, and plain cmd must receive the same inert variable.
    try env.put("CLINK_PATH", "C:\\user\\scripts");
    const integration_dir = try std.fs.path.join(alloc, &.{ resources.path, "shell-integration", "cmd" });
    const expected = try std.fmt.allocPrint(alloc, "{s};C:\\user\\scripts", .{integration_dir});
    _ = (try setupCmd(alloc, .{ .direct = &.{"cmd.exe"} }, resources.path, &env)).?;
    try testing.expectEqualStrings(expected, env.get("CLINK_PATH").?);
    _ = (try setupCmd(alloc, .{ .direct = &.{"cmd.exe"} }, resources.path, &env)).?;
    try testing.expectEqualStrings(expected, env.get("CLINK_PATH").?);

    try resources.tmp_dir.dir.deleteFile(std.testing.io, "shell-integration/cmd/noctty-shell-integration.lua");
    try env.put("CLINK_PATH", "C:\\trusted\\scripts");
    _ = (try setupCmd(alloc, .{ .direct = &.{"cmd.exe"} }, resources.path, &env)).?;
    try testing.expectEqualStrings("C:\\trusted\\scripts", env.get("CLINK_PATH").?);
}

test "cmd integration follows cmd slash switch modes" {
    const testing = std.testing;

    try testing.expect(!isInteractiveCmd(testing.allocator, .{
        .direct = &.{ "cmd.exe", "/C", "payload" },
    }));
    try testing.expect(!isInteractiveCmd(testing.allocator, .{
        .direct = &.{ "cmd.exe", "/Cpayload" },
    }));
    try testing.expect(!isInteractiveCmd(testing.allocator, .{
        .direct = &.{ "cmd.exe", "/D", "/Q", "/C", "payload" },
    }));
    try testing.expect(!isInteractiveCmd(testing.allocator, .{
        .direct = &.{ "cmd.exe", "/d/q/c", "payload" },
    }));
    try testing.expect(!isInteractiveCmd(testing.allocator, .{
        .direct = &.{ "cmd.exe", "/R", "payload" },
    }));
    try testing.expect(!isInteractiveCmd(testing.allocator, .{
        .direct = &.{ "cmd.exe", "/C/K", "payload" },
    }));
    try testing.expect(isInteractiveCmd(testing.allocator, .{
        .direct = &.{ "cmd.exe", "/K" },
    }));
    try testing.expect(isInteractiveCmd(testing.allocator, .{
        .direct = &.{ "cmd.exe", "/D", "/Q", "/K" },
    }));
    try testing.expect(isInteractiveCmd(testing.allocator, .{
        .direct = &.{ "cmd.exe", "/K", "chcp 65001 >nul" },
    }));
    try testing.expect(isInteractiveCmd(testing.allocator, .{
        .direct = &.{ "cmd.exe", "/K/C", "payload" },
    }));
    try testing.expect(isInteractiveCmd(testing.allocator, .{
        .direct = &.{ "cmd.exe", "-c", "payload" },
    }));
    try testing.expect(isInteractiveCmd(testing.allocator, .{
        .direct = &.{"cmd.exe"},
    }));
}

/// Set up the shell integration features environment variable.
pub fn setupFeatures(
    env: *EnvMap,
    features: config.ShellIntegrationFeatures,
    cursor_blink: bool,
) !void {
    const field_names = @typeInfo(@TypeOf(features)).@"struct".field_names;
    const capacity: usize = capacity: {
        comptime var n: usize = field_names.len - 1; // commas
        inline for (field_names) |name| n += name.len;
        n += ":steady".len; // cursor value
        break :capacity n;
    };

    var buf: [capacity]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);

    // Sort the fields so that the output is deterministic. This is
    // done at comptime so it has no runtime cost
    const fields_sorted: [field_names.len][]const u8 = comptime fields: {
        var fields_sorted: [field_names.len][]const u8 = field_names.*;
        std.mem.sortUnstable(
            []const u8,
            &fields_sorted,
            {},
            (struct {
                fn lessThan(_: void, lhs: []const u8, rhs: []const u8) bool {
                    return std.ascii.orderIgnoreCase(lhs, rhs) == .lt;
                }
            }).lessThan,
        );
        break :fields fields_sorted;
    };

    inline for (fields_sorted) |name| {
        if (@field(features, name)) {
            if (writer.end > 0) try writer.writeByte(',');
            try writer.writeAll(name);

            if (std.mem.eql(u8, name, "cursor")) {
                try writer.writeAll(if (cursor_blink) ":blink" else ":steady");
            }
        }
    }

    if (writer.end > 0) {
        try env.put("GHOSTTY_SHELL_FEATURES", buf[0..writer.end]);
    }
}

test "setup features" {
    const testing = std.testing;

    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // Test: all features enabled
    {
        var env = EnvMap.init(alloc);
        defer env.deinit();

        try setupFeatures(&env, .{ .cursor = true, .sudo = true, .title = true, .@"ssh-env" = true, .@"ssh-terminfo" = true, .path = true }, true);
        try testing.expectEqualStrings("cursor:blink,path,ssh-env,ssh-terminfo,sudo,title", env.get("GHOSTTY_SHELL_FEATURES").?);
    }

    // Test: all features disabled
    {
        var env = EnvMap.init(alloc);
        defer env.deinit();

        try setupFeatures(&env, std.mem.zeroes(config.ShellIntegrationFeatures), true);
        try testing.expect(env.get("GHOSTTY_SHELL_FEATURES") == null);
    }

    // Test: mixed features
    {
        var env = EnvMap.init(alloc);
        defer env.deinit();

        try setupFeatures(&env, .{ .cursor = false, .sudo = true, .title = false, .@"ssh-env" = true, .@"ssh-terminfo" = false, .path = false }, true);
        try testing.expectEqualStrings("ssh-env,sudo", env.get("GHOSTTY_SHELL_FEATURES").?);
    }

    // Test: blinking cursor
    {
        var env = EnvMap.init(alloc);
        defer env.deinit();
        try setupFeatures(&env, .{ .cursor = true, .sudo = false, .title = false, .@"ssh-env" = false, .@"ssh-terminfo" = false, .path = false }, true);
        try testing.expectEqualStrings("cursor:blink", env.get("GHOSTTY_SHELL_FEATURES").?);
    }

    // Test: steady cursor
    {
        var env = EnvMap.init(alloc);
        defer env.deinit();
        try setupFeatures(&env, .{ .cursor = true, .sudo = false, .title = false, .@"ssh-env" = false, .@"ssh-terminfo" = false, .path = false }, false);
        try testing.expectEqualStrings("cursor:steady", env.get("GHOSTTY_SHELL_FEATURES").?);
    }
}

/// Keep Windows argv structured until Command quotes it for CreateProcess.
/// POSIX retains the existing shell-string launch contract.
const IntegrationCommandBuilder = struct {
    alloc: Allocator,
    args: std.ArrayList([:0]const u8) = .empty,

    fn init(alloc: Allocator) IntegrationCommandBuilder {
        return .{ .alloc = alloc };
    }

    fn deinit(self: *IntegrationCommandBuilder) void {
        self.args.deinit(self.alloc);
    }

    fn appendArg(self: *IntegrationCommandBuilder, arg: []const u8) !void {
        if (builtin.os.tag != .windows and arg.len == 0) return;
        try self.args.append(self.alloc, try self.alloc.dupeSentinel(u8, arg, 0));
    }

    fn finish(self: *IntegrationCommandBuilder) !config.Command {
        if (builtin.os.tag == .windows)
            return .{ .direct = try self.args.toOwnedSlice(self.alloc) };
        return .{ .shell = try std.mem.joinZ(self.alloc, " ", self.args.items) };
    }
};

fn expectIntegratedCommand(expected: [:0]const u8, actual: config.Command) !void {
    if (actual == .shell) return std.testing.expectEqualStrings(expected, actual.shell);
    var iter = try (config.Command{ .shell = expected }).argIterator(std.testing.allocator);
    defer iter.deinit();
    for (actual.direct) |arg| {
        try std.testing.expectEqualStrings(iter.next() orelse return error.ExtraArgument, arg);
    }
    try std.testing.expect(iter.next() == null);
}

/// Setup the bash automatic shell integration. This works by
/// starting bash in POSIX mode and using the ENV environment
/// variable to load our bash integration script. This prevents
/// bash from loading its normal startup files, which becomes
/// our script's responsibility (along with disabling POSIX
/// mode).
///
/// This returns a new (allocated) shell command string that
/// enables the integration or null if integration failed.
fn setupBash(
    alloc: Allocator,
    command: config.Command,
    resource_dir: []const u8,
    env: *EnvMap,
) !?config.Command {
    return setupBashWithLaunchForm(alloc, command, resource_dir, env, false);
}

fn setupBashWithLaunchForm(
    alloc: Allocator,
    command: config.Command,
    resource_dir: []const u8,
    env: *EnvMap,
    shell_fallback: bool,
) !?config.Command {
    var cmd = IntegrationCommandBuilder.init(alloc);
    defer cmd.deinit();

    // Iterator that yields each argument in the original command line.
    // This will allocate once proportionate to the command line length.
    var iter = try command.argIterator(alloc);
    defer iter.deinit();

    // Start accumulating arguments with the executable and initial flags.
    if (iter.next()) |exe| {
        try cmd.appendArg(exe);
    } else return null;
    try cmd.appendArg("--posix");

    // Stores the list of intercepted command line flags that will be passed
    // to our shell integration script: --norc --noprofile
    // We always include at least "1" so the script can differentiate between
    // being manually sourced or automatically injected (from here).
    var buf: [32]u8 = undefined;
    var inject: std.Io.Writer = .fixed(&buf);
    try inject.writeAll("1");

    // Walk through the rest of the given arguments. If we see an option that
    // would require complex or unsupported integration behavior, we bail out
    // and skip loading our shell integration. Users can still manually source
    // the shell integration script.
    //
    // Unsupported options:
    //  -c          -c is always non-interactive
    //  --posix     POSIX mode (a la /bin/sh)
    var rcfile: ?[]const u8 = null;
    while (iter.next()) |arg| {
        if (std.mem.eql(u8, arg, "--posix")) {
            return null;
        } else if (std.mem.eql(u8, arg, "--norc")) {
            try inject.writeAll(" --norc");
        } else if (std.mem.eql(u8, arg, "--noprofile")) {
            try inject.writeAll(" --noprofile");
        } else if (std.mem.eql(u8, arg, "--rcfile") or std.mem.eql(u8, arg, "--init-file")) {
            rcfile = iter.next();
        } else if (arg.len > 1 and arg[0] == '-' and arg[1] != '-') {
            // '-c command' is always non-interactive
            if (std.mem.indexOfScalar(u8, arg, 'c') != null) {
                return null;
            }
            try cmd.appendArg(arg);
        } else if (std.mem.eql(u8, arg, "-") or std.mem.eql(u8, arg, "--")) {
            // All remaining arguments should be passed directly to the shell
            // command. We shouldn't perform any further option processing.
            try cmd.appendArg(arg);
            while (iter.next()) |remaining_arg| {
                try cmd.appendArg(remaining_arg);
            }
            break;
        } else {
            try cmd.appendArg(arg);
        }
    }

    // Validate cmd fallback before changing ENV or history settings. A
    // rejected rebuild must leave the original command's environment intact.
    const integrated_command = try cmd.finish();
    const launch_command = if (shell_fallback)
        (try windowsIntegratedShellCommand(alloc, integrated_command.direct)) orelse return null
    else
        integrated_command;

    // Preserve an existing ENV value. We're about to overwrite it.
    if (env.get("ENV")) |v| {
        try env.put("GHOSTTY_BASH_ENV", v);
    }

    // Set our new ENV to point to our integration script.
    var script_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const script_path = try std.mem.print(
        &script_path_buf,
        "{s}/shell-integration/bash/ghostty.bash",
        .{resource_dir},
    );
    if (std.Io.Dir.openFileAbsolute(global.io(), script_path, .{ .allow_directory = false })) |file| {
        file.close(global.io());
        try env.put("ENV", script_path);
    } else |err| {
        log.warn("unable to open {s}: {}", .{ script_path, err });
        _ = env.swapRemove("GHOSTTY_BASH_ENV");
        return null;
    }

    try env.put("GHOSTTY_BASH_INJECT", buf[0..inject.end]);
    if (rcfile) |v| {
        try env.put("GHOSTTY_BASH_RCFILE", v);
    }

    // In POSIX mode, HISTFILE defaults to ~/.sh_history, so unless we're
    // staying in POSIX mode (--posix), change it back to ~/.bash_history.
    if (env.get("HISTFILE") == null) {
        var environ_map = try global.environMap();
        defer environ_map.deinit();
        var home_buf: [1024]u8 = undefined;
        if (try homedir.home(global.io(), &environ_map, &home_buf)) |home| {
            var histfile_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const histfile = try std.mem.print(
                &histfile_buf,
                "{s}/.bash_history",
                .{home},
            );
            try env.put("HISTFILE", histfile);
            try env.put("GHOSTTY_BASH_UNEXPORT_HISTFILE", "1");
        }
    }

    // Return a copy of our modified command line to use as the shell command.
    return launch_command;
}

test "PKG17 WSL's bash.exe launcher gets no bash injection" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var arena = ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var res: TmpResourcesDir = try .init(alloc, .bash);
    defer res.deinit();
    const system_root = try std.testing.environ.getAlloc(alloc, "SystemRoot");
    const launchers = [_][]const u8{
        try std.fs.path.join(alloc, &.{ system_root, "System32", "bash.exe" }),
        "C:\\Users\\me\\AppData\\Local\\Microsoft\\WindowsApps\\bash.exe",
    };
    for (launchers) |launcher| {
        var env = EnvMap.init(alloc);
        const result = try setup(alloc, res.path, .{
            .direct = &.{ try alloc.dupeSentinel(u8, launcher, 0), "--login", "-i" },
        }, &env, null, false);
        try std.testing.expect(result == null);
        // Nothing was injected, so the launcher's environment is untouched.
        try std.testing.expectEqual(@as(usize, 0), env.count());
    }

    // The same launch of Git's bash is integrated.
    var env = EnvMap.init(alloc);
    const result = (try setup(alloc, res.path, .{
        .direct = &.{ "C:\\Program Files\\Git\\bin\\bash.exe", "--login", "-i" },
    }, &env, null, false)).?;
    try std.testing.expectEqual(Shell.bash, result.shell);
    try std.testing.expect(env.get("ENV") != null);
}

test "PKG08 bash direct argv preserves Program Files and quoted arguments" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var arena = ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var res: TmpResourcesDir = try .init(alloc, .bash);
    defer res.deinit();
    var env = EnvMap.init(alloc);
    const result = (try setupBash(alloc, .{ .direct = &.{
        "C:\\Program Files\\Git\\bin\\bash.exe", "--login", "-i", "--",
        "a b",                                   "a\"b",    "",   "100% & literal",
        "C:\\a b\\",
    } }, res.path, &env)).?;
    try std.testing.expect(result == .direct);
    const expected = [_][]const u8{
        "C:\\Program Files\\Git\\bin\\bash.exe", "--posix", "--login", "-i",             "--",
        "a b",                                   "a\"b",    "",        "100% & literal", "C:\\a b\\",
    };
    try std.testing.expectEqual(expected.len, result.direct.len);
    for (expected, result.direct) |want, got| try std.testing.expectEqualStrings(want, got);
}

test "bash" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var res: TmpResourcesDir = try .init(std.testing.allocator, .bash);
    defer res.deinit();

    var env = EnvMap.init(alloc);
    defer env.deinit();

    const command = try setupBash(alloc, .{ .shell = "bash" }, res.path, &env);
    try expectIntegratedCommand("bash --posix", command.?);
    try testing.expectEqualStrings("1", env.get("GHOSTTY_BASH_INJECT").?);

    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try testing.expectEqualStrings(
        try std.mem.print(&path_buf, "{s}/ghostty.bash", .{res.shell_path}),
        env.get("ENV").?,
    );
}

test "bash: unsupported options" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var res: TmpResourcesDir = try .init(std.testing.allocator, .bash);
    defer res.deinit();

    const cmdlines = [_][:0]const u8{
        "bash --posix",
        "bash --rcfile script.sh --posix",
        "bash --init-file script.sh --posix",
        "bash -c script.sh",
        "bash -ic script.sh",
    };

    for (cmdlines) |cmdline| {
        var env = EnvMap.init(alloc);
        defer env.deinit();

        try testing.expect(try setupBash(alloc, .{ .shell = cmdline }, res.path, &env) == null);
        try testing.expectEqual(0, env.count());
    }
}

test "bash: inject flags" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var res: TmpResourcesDir = try .init(std.testing.allocator, .bash);
    defer res.deinit();

    // bash --norc
    {
        var env = EnvMap.init(alloc);
        defer env.deinit();

        const command = try setupBash(alloc, .{ .shell = "bash --norc" }, res.path, &env);
        try expectIntegratedCommand("bash --posix", command.?);
        try testing.expectEqualStrings("1 --norc", env.get("GHOSTTY_BASH_INJECT").?);
    }

    // bash --noprofile
    {
        var env = EnvMap.init(alloc);
        defer env.deinit();

        const command = try setupBash(alloc, .{ .shell = "bash --noprofile" }, res.path, &env);
        try expectIntegratedCommand("bash --posix", command.?);
        try testing.expectEqualStrings("1 --noprofile", env.get("GHOSTTY_BASH_INJECT").?);
    }
}

test "bash: rcfile" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var res: TmpResourcesDir = try .init(std.testing.allocator, .bash);
    defer res.deinit();

    var env = EnvMap.init(alloc);
    defer env.deinit();

    // bash --rcfile
    {
        const command = try setupBash(alloc, .{ .shell = "bash --rcfile profile.sh" }, res.path, &env);
        try expectIntegratedCommand("bash --posix", command.?);
        try testing.expectEqualStrings("profile.sh", env.get("GHOSTTY_BASH_RCFILE").?);
    }

    // bash --init-file
    {
        const command = try setupBash(alloc, .{ .shell = "bash --init-file profile.sh" }, res.path, &env);
        try expectIntegratedCommand("bash --posix", command.?);
        try testing.expectEqualStrings("profile.sh", env.get("GHOSTTY_BASH_RCFILE").?);
    }
}

test "bash: HISTFILE" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var res: TmpResourcesDir = try .init(std.testing.allocator, .bash);
    defer res.deinit();

    // HISTFILE unset
    {
        var env = EnvMap.init(alloc);
        defer env.deinit();

        _ = try setupBash(alloc, .{ .shell = "bash" }, res.path, &env);
        try testing.expect(std.mem.endsWith(u8, env.get("HISTFILE").?, ".bash_history"));
        try testing.expectEqualStrings("1", env.get("GHOSTTY_BASH_UNEXPORT_HISTFILE").?);
    }

    // HISTFILE set
    {
        var env = EnvMap.init(alloc);
        defer env.deinit();

        try env.put("HISTFILE", "my_history");

        _ = try setupBash(alloc, .{ .shell = "bash" }, res.path, &env);
        try testing.expectEqualStrings("my_history", env.get("HISTFILE").?);
        try testing.expect(env.get("GHOSTTY_BASH_UNEXPORT_HISTFILE") == null);
    }
}

test "bash: ENV" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var res: TmpResourcesDir = try .init(std.testing.allocator, .bash);
    defer res.deinit();

    var env = EnvMap.init(alloc);
    defer env.deinit();

    try env.put("ENV", "env.sh");

    _ = try setupBash(alloc, .{ .shell = "bash" }, res.path, &env);
    try testing.expectEqualStrings("env.sh", env.get("GHOSTTY_BASH_ENV").?);

    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try testing.expectEqualStrings(
        try std.mem.print(&path_buf, "{s}/ghostty.bash", .{res.shell_path}),
        env.get("ENV").?,
    );
}

test "bash: additional arguments" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var res: TmpResourcesDir = try .init(std.testing.allocator, .bash);
    defer res.deinit();

    var env = EnvMap.init(alloc);
    defer env.deinit();

    // "-" argument separator
    {
        const command = try setupBash(alloc, .{ .shell = "bash - --arg file1 file2" }, res.path, &env);
        try expectIntegratedCommand("bash --posix - --arg file1 file2", command.?);
    }

    // "--" argument separator
    {
        const command = try setupBash(alloc, .{ .shell = "bash -- --arg file1 file2" }, res.path, &env);
        try expectIntegratedCommand("bash --posix -- --arg file1 file2", command.?);
    }
}

test "bash: missing resources" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const resources_dir = try tmp_dir.dir.realPathFileAlloc(testing.io, ".", alloc);
    defer alloc.free(resources_dir);

    var env = EnvMap.init(alloc);
    defer env.deinit();

    try testing.expect(try setupBash(alloc, .{ .shell = "bash" }, resources_dir, &env) == null);
    try testing.expectEqual(0, env.count());
}

/// Setup automatic shell integration for shells that include
/// their modules from paths in `XDG_DATA_DIRS` env variable.
///
/// The shell-integration path is prepended to `XDG_DATA_DIRS`.
/// It is also saved in the `GHOSTTY_SHELL_INTEGRATION_XDG_DIR` variable
/// so that the shell can refer to it and safely remove this directory
/// from `XDG_DATA_DIRS` when integration is complete.
fn setupXdgDataDirs(
    alloc: Allocator,
    resource_dir: []const u8,
    env: *EnvMap,
) !bool {
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;

    // Get our path to the shell integration directory.
    const integ_path = try std.mem.print(
        &path_buf,
        "{s}/shell-integration",
        .{resource_dir},
    );
    var integ_dir = std.Io.Dir.openDirAbsolute(
        global.io(),
        integ_path,
        .{},
    ) catch |err| {
        log.warn("unable to open {s}: {}", .{ integ_path, err });
        return false;
    };
    integ_dir.close(global.io());

    // Set an env var so we can remove this from XDG_DATA_DIRS later.
    // This happens in the shell integration config itself. We do this
    // so that our modifications don't interfere with other commands.
    try env.put("GHOSTTY_SHELL_INTEGRATION_XDG_DIR", integ_path);

    // We attempt to avoid allocating by using the stack up to 4K.
    // Max stack size is considerably larger on mac
    // 4K is a reasonable size for this for most cases. However, env
    // vars can be significantly larger so if we have to we fall
    // back to a heap allocated value.
    var stack_alloc_state_buf: [4096]u8 = undefined;
    var stack_alloc_state: std.heap.BufferFirstAllocator = .init(&stack_alloc_state_buf, alloc);
    const stack_alloc = stack_alloc_state.allocator();

    // If no XDG_DATA_DIRS set use the default value as specified.
    // This ensures that the default directories aren't lost by setting
    // our desired integration dir directly. See #2711.
    // <https://specifications.freedesktop.org/basedir-spec/0.6/#variables>
    const xdg_data_dirs_key = "XDG_DATA_DIRS";
    try env.put(
        xdg_data_dirs_key,
        try prependEnv(
            stack_alloc,
            env.get(xdg_data_dirs_key) orelse
                (if (builtin.os.tag == .windows) "" else "/usr/local/share:/usr/share"),
            integ_path,
        ),
    );

    return true;
}

/// Prepend a value to an environment variable such as PATH.
/// The returned value is always allocated so it must be freed.
fn prependEnv(
    alloc: Allocator,
    current: []const u8,
    value: []const u8,
) Allocator.Error![]u8 {
    // If there is no prior value, we return it as-is
    if (current.len == 0) return try alloc.dupe(u8, value);

    return try alloc.print("{s}{c}{s}", .{
        value,
        std.fs.path.delimiter,
        current,
    });
}

test "xdg: empty XDG_DATA_DIRS" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;

    const testing = std.testing;

    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var res: TmpResourcesDir = try .init(std.testing.allocator, .fish);
    defer res.deinit();

    var env = EnvMap.init(alloc);
    defer env.deinit();

    try testing.expect(try setupXdgDataDirs(alloc, res.path, &env));

    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try testing.expectEqualStrings(
        try std.mem.print(&path_buf, "{s}/shell-integration", .{res.path}),
        env.get("GHOSTTY_SHELL_INTEGRATION_XDG_DIR").?,
    );
    try testing.expectEqualStrings(
        try std.mem.print(&path_buf, "{s}/shell-integration:/usr/local/share:/usr/share", .{res.path}),
        env.get("XDG_DATA_DIRS").?,
    );
}

test "xdg: existing XDG_DATA_DIRS" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;

    const testing = std.testing;

    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var res: TmpResourcesDir = try .init(std.testing.allocator, .fish);
    defer res.deinit();

    var env = EnvMap.init(alloc);
    defer env.deinit();

    try env.put("XDG_DATA_DIRS", "/opt/share");

    try testing.expect(try setupXdgDataDirs(alloc, res.path, &env));

    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try testing.expectEqualStrings(
        try std.mem.print(&path_buf, "{s}/shell-integration", .{res.path}),
        env.get("GHOSTTY_SHELL_INTEGRATION_XDG_DIR").?,
    );
    try testing.expectEqualStrings(
        try std.mem.print(&path_buf, "{s}/shell-integration:/opt/share", .{res.path}),
        env.get("XDG_DATA_DIRS").?,
    );
}

test "PKG08 native Elvish path list and Fish manual fallback" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var arena = ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var res: TmpResourcesDir = try .init(alloc, .elvish);
    defer res.deinit();
    var env = EnvMap.init(alloc);
    try env.put("XDG_DATA_DIRS", "C:\\custom one;D:\\custom two");
    const result = (try setup(alloc, res.path, .{ .direct = &.{"elvish.exe"} }, &env, null, false)).?;
    try std.testing.expectEqual(Shell.elvish, result.shell);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(alloc, "{s}/shell-integration;C:\\custom one;D:\\custom two", .{res.path}), env.get("XDG_DATA_DIRS").?);
    var empty_env = EnvMap.init(alloc);
    try std.testing.expect(try setupXdgDataDirs(alloc, res.path, &empty_env));
    try std.testing.expectEqualStrings(empty_env.get("GHOSTTY_SHELL_INTEGRATION_XDG_DIR").?, empty_env.get("XDG_DATA_DIRS").?);
    var fish_env = EnvMap.init(alloc);
    try std.testing.expect(try setup(alloc, res.path, .{ .direct = &.{"fish.exe"} }, &fish_env, null, false) == null);
    try std.testing.expectEqual(@as(u32, 0), fish_env.count());
}

test "xdg: missing resources" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const resources_dir = try tmp_dir.dir.realPathFileAlloc(testing.io, ".", alloc);
    defer alloc.free(resources_dir);

    var env = EnvMap.init(alloc);
    defer env.deinit();

    try testing.expect(!try setupXdgDataDirs(alloc, resources_dir, &env));
    try testing.expectEqual(0, env.count());
}

/// Set up automatic Nushell shell integration. This works by adding our
/// shell resource directory to the `XDG_DATA_DIRS` environment variable,
/// which Nushell will use to load `nushell/vendor/autoload/ghostty.nu`.
///
/// We then add `--execute 'use ghostty ...'` to the nu command line to
/// automatically enable our shelll features.
fn setupNushell(
    alloc: Allocator,
    command: config.Command,
    resource_dir: []const u8,
    env: *EnvMap,
) !?config.Command {
    // Add our XDG_DATA_DIRS entry (for nushell/vendor/autoload/). This
    // makes our 'ghostty' module automatically available, even if any
    // of the later checks abort the rest of our automatic integration.
    const native_module: ?[]const u8 = if (builtin.os.tag == .windows) module: {
        const path = try std.fs.path.join(alloc, &.{
            resource_dir, "shell-integration", "nushell", "vendor", "autoload", "ghostty.nu",
        });
        const file = std.Io.Dir.openFileAbsolute(global.io(), path, .{ .allow_directory = false }) catch return null;
        file.close(global.io());
        break :module path;
    } else null;
    if (builtin.os.tag != .windows and !try setupXdgDataDirs(alloc, resource_dir, env)) return null;

    var cmd = IntegrationCommandBuilder.init(alloc);
    defer cmd.deinit();

    // Iterator that yields each argument in the original command line.
    // This will allocate once proportionate to the command line length.
    var iter = try command.argIterator(alloc);
    defer iter.deinit();

    // Start accumulating arguments with the executable and initial flags.
    if (iter.next()) |exe| {
        try cmd.appendArg(exe);
    } else return null;

    // Tell nu to immediately "use" all of the exported functions in our
    // 'ghostty' module.
    //
    // We can consider making this more specific based on the set of
    // enabled shell features (e.g. `use ghostty sudo`). At the moment,
    // shell features are all runtime-guarded in the nushell script.
    if (builtin.os.tag == .windows) {
        try cmd.appendArg("--execute");
        // Native Nu ignores XDG_DATA_DIRS. Source our module explicitly so
        // the user's existing vendor autoload directory stays intact.
        const path_literal = try std.json.Stringify.valueAlloc(alloc, native_module.?, .{});
        try cmd.appendArg(try std.fmt.allocPrint(alloc, "source {s}; use ghostty *", .{path_literal}));
    } else {
        try cmd.appendArg("--execute 'use ghostty *'");
    }

    // Walk through the rest of the given arguments. If we see an option that
    // would require complex or unsupported integration behavior, we bail out
    // and skip loading our shell integration. Users can still manually source
    // the shell integration module.
    //
    // Unsupported options:
    //  -c / --command      -c is always non-interactive
    //  --lsp               --lsp starts the language server
    while (iter.next()) |arg| {
        if (std.mem.eql(u8, arg, "--command") or std.mem.eql(u8, arg, "--lsp")) {
            return null;
        } else if (arg.len > 1 and arg[0] == '-' and arg[1] != '-') {
            if (std.mem.indexOfScalar(u8, arg, 'c') != null) {
                return null;
            }
            try cmd.appendArg(arg);
        } else if (std.mem.eql(u8, arg, "-") or std.mem.eql(u8, arg, "--")) {
            // All remaining arguments should be passed directly to the shell
            // command. We shouldn't perform any further option processing.
            try cmd.appendArg(arg);
            while (iter.next()) |remaining_arg| {
                try cmd.appendArg(remaining_arg);
            }
            break;
        } else {
            try cmd.appendArg(arg);
        }
    }

    // Return a copy of our modified command line to use as the shell command.
    return try cmd.finish();
}

test "PKG08 nushell direct argv keeps module code as one argument" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var arena = ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var res: TmpResourcesDir = try .init(alloc, .nushell);
    defer res.deinit();
    var env = EnvMap.init(alloc);
    const result = (try setupNushell(alloc, .{ .direct = &.{
        "C:\\Program Files\\Nushell\\nu.exe", "--config", "C:\\a b\\config.nu",
    } }, res.path, &env)).?;
    try std.testing.expect(result == .direct);
    try std.testing.expectEqual(@as(usize, 5), result.direct.len);
    try std.testing.expectEqualStrings("C:\\Program Files\\Nushell\\nu.exe", result.direct[0]);
    try std.testing.expectEqualStrings("--execute", result.direct[1]);
    try std.testing.expectStringStartsWith(result.direct[2], "source \"");
    try std.testing.expect(std.mem.endsWith(u8, result.direct[2], "; use ghostty *"));
    try std.testing.expectEqualStrings("--config", result.direct[3]);
    try std.testing.expectEqualStrings("C:\\a b\\config.nu", result.direct[4]);
    try std.testing.expect(env.get("XDG_DATA_DIRS") == null);
}

test "nushell" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var res: TmpResourcesDir = try .init(std.testing.allocator, .nushell);
    defer res.deinit();

    var env = EnvMap.init(alloc);
    defer env.deinit();

    const command = try setupNushell(alloc, .{ .shell = "nu" }, res.path, &env);
    if (builtin.os.tag == .windows) {
        try testing.expect(command.? == .direct);
        try testing.expectEqualStrings("--execute", command.?.direct[1]);
        try testing.expect(env.get("XDG_DATA_DIRS") == null);
        return;
    }
    try expectIntegratedCommand("nu --execute 'use ghostty *'", command.?);

    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try testing.expectEqualStrings(
        try std.mem.print(&path_buf, "{s}/shell-integration", .{res.path}),
        env.get("GHOSTTY_SHELL_INTEGRATION_XDG_DIR").?,
    );
    try testing.expectStringStartsWith(
        env.get("XDG_DATA_DIRS").?,
        try std.mem.print(&path_buf, "{s}/shell-integration", .{res.path}),
    );
}

test "nushell: unsupported options" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var res: TmpResourcesDir = try .init(std.testing.allocator, .nushell);
    defer res.deinit();

    const cmdlines = [_][:0]const u8{
        "nu --command exit",
        "nu --lsp",
        "nu -c script.sh",
        "nu -ic script.sh",
    };

    for (cmdlines) |cmdline| {
        var env = EnvMap.init(alloc);
        defer env.deinit();

        try testing.expect(try setupNushell(alloc, .{ .shell = cmdline }, res.path, &env) == null);
        try testing.expectEqual(builtin.os.tag != .windows, env.get("XDG_DATA_DIRS") != null);
        try testing.expectEqual(builtin.os.tag != .windows, env.get("GHOSTTY_SHELL_INTEGRATION_XDG_DIR") != null);
    }
}

test "nushell: missing resources" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const resources_dir = try tmp_dir.dir.realPathFileAlloc(testing.io, ".", alloc);
    defer alloc.free(resources_dir);

    var env = EnvMap.init(alloc);
    defer env.deinit();

    try testing.expect(try setupNushell(alloc, .{ .shell = "nu" }, resources_dir, &env) == null);
    try testing.expectEqual(0, env.count());
}

/// Setup the zsh automatic shell integration. This works by setting
/// ZDOTDIR to our resources dir so that zsh will load our config. This
/// config then loads the true user config.
fn setupZsh(
    alloc: Allocator,
    command: config.Command,
    resource_dir: []const u8,
    env: *EnvMap,
) !?config.Command {
    // Preserve an existing ZDOTDIR value. We're about to overwrite it.
    if (env.get("ZDOTDIR")) |old| {
        try env.put("GHOSTTY_ZSH_ZDOTDIR", old);
    }

    // Set our new ZDOTDIR to point to our shell resource directory.
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const integ_path = try std.mem.print(
        &path_buf,
        "{s}/shell-integration/zsh",
        .{resource_dir},
    );
    var integ_dir = std.Io.Dir.openDirAbsolute(
        global.io(),
        integ_path,
        .{},
    ) catch |err| {
        log.warn("unable to open {s}: {}", .{ integ_path, err });
        return null;
    };
    integ_dir.close(global.io());
    try env.put("ZDOTDIR", integ_path);

    return try command.clone(alloc);
}

test "zsh" {
    const testing = std.testing;

    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var res: TmpResourcesDir = try .init(std.testing.allocator, .zsh);
    defer res.deinit();

    var env = EnvMap.init(testing.allocator);
    defer env.deinit();

    const command = try setupZsh(alloc, .{ .shell = "zsh" }, res.path, &env);
    try testing.expectEqualStrings("zsh", command.?.shell);
    try testing.expectEqualStrings(res.shell_path, env.get("ZDOTDIR").?);
    try testing.expect(env.get("GHOSTTY_ZSH_ZDOTDIR") == null);
}

test "zsh: ZDOTDIR" {
    const testing = std.testing;

    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var res: TmpResourcesDir = try .init(std.testing.allocator, .zsh);
    defer res.deinit();

    var env = EnvMap.init(testing.allocator);
    defer env.deinit();

    try env.put("ZDOTDIR", "$HOME/.config/zsh");

    const command = try setupZsh(alloc, .{ .shell = "zsh" }, res.path, &env);
    try testing.expectEqualStrings("zsh", command.?.shell);
    try testing.expectEqualStrings(res.shell_path, env.get("ZDOTDIR").?);
    try testing.expectEqualStrings("$HOME/.config/zsh", env.get("GHOSTTY_ZSH_ZDOTDIR").?);
}

test "zsh: missing resources" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const resources_dir = try tmp_dir.dir.realPathFileAlloc(testing.io, ".", alloc);
    defer alloc.free(resources_dir);

    var env = EnvMap.init(alloc);
    defer env.deinit();

    try testing.expect(try setupZsh(alloc, .{ .shell = "zsh" }, resources_dir, &env) == null);
    try testing.expectEqual(0, env.count());
}

test "the shell-integration scripts have LF line endings in every checkout" {
    // The release package ships these files as they are. `.gitattributes`
    // pins them to LF; without that pin, a checkout with `core.autocrlf=true`
    // (Git for Windows' default) ships CRLF, as v1.3.131 did, and a strict
    // bash rejects the CR. The PowerShell script is pinned by `*.ps1`.
    const scripts = .{
        .{ "bash/ghostty.bash", @embedFile("../shell-integration/bash/ghostty.bash") },
        .{ "cmd/noctty-shell-integration.lua", @embedFile("../shell-integration/cmd/noctty-shell-integration.lua") },
        .{ "elvish/lib/ghostty-integration.elv", @embedFile("../shell-integration/elvish/lib/ghostty-integration.elv") },
        .{ "fish/vendor_conf.d/ghostty-shell-integration.fish", @embedFile("../shell-integration/fish/vendor_conf.d/ghostty-shell-integration.fish") },
        .{ "nushell/vendor/autoload/ghostty.nu", @embedFile("../shell-integration/nushell/vendor/autoload/ghostty.nu") },
        .{ "zsh/.zshenv", @embedFile("../shell-integration/zsh/.zshenv") },
        .{ "zsh/ghostty-integration", @embedFile("../shell-integration/zsh/ghostty-integration") },
    };
    inline for (scripts) |script| {
        std.testing.expect(std.mem.indexOfScalar(u8, script[1], '\r') == null) catch |err| {
            std.debug.print("CR in shell-integration/{s}\n", .{script[0]});
            return err;
        };
    }
}

/// Test helper that creates a temporary resources directory with shell integration paths.
const TmpResourcesDir = struct {
    allocator: Allocator,
    tmp_dir: std.testing.TmpDir,
    path: [:0]const u8,
    shell_path: []const u8,

    fn init(allocator: Allocator, shell: Shell) !TmpResourcesDir {
        var tmp_dir = std.testing.tmpDir(.{});
        errdefer tmp_dir.cleanup();

        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const relative_shell_path = try std.mem.print(
            &path_buf,
            "shell-integration/{s}",
            .{@tagName(shell)},
        );
        try tmp_dir.dir.createDirPath(std.testing.io, relative_shell_path);

        const path = try tmp_dir.dir.realPathFileAlloc(std.testing.io, ".", allocator);
        errdefer allocator.free(path);

        const shell_path = try allocator.print(
            "{s}/{s}",
            .{ path, relative_shell_path },
        );
        errdefer allocator.free(shell_path);

        switch (shell) {
            .bash => try tmp_dir.dir.writeFile(std.testing.io, .{
                .sub_path = "shell-integration/bash/ghostty.bash",
                .data = "",
            }),
            .powershell => try tmp_dir.dir.writeFile(std.testing.io, .{
                .sub_path = "shell-integration/powershell/integration.ps1",
                .data = "",
            }),
            .cmd => try tmp_dir.dir.writeFile(std.testing.io, .{
                .sub_path = "shell-integration/cmd/noctty-shell-integration.lua",
                .data = "",
            }),
            .nushell => {
                try tmp_dir.dir.createDirPath(std.testing.io, "shell-integration/nushell/vendor/autoload");
                try tmp_dir.dir.writeFile(std.testing.io, .{
                    .sub_path = "shell-integration/nushell/vendor/autoload/ghostty.nu",
                    .data = "export module ghostty {}",
                });
            },
            else => {},
        }

        return .{
            .allocator = allocator,
            .tmp_dir = tmp_dir,
            .path = path,
            .shell_path = shell_path,
        };
    }

    fn deinit(self: *TmpResourcesDir) void {
        self.allocator.free(self.shell_path);
        self.allocator.free(self.path);
        self.tmp_dir.cleanup();
    }
};
