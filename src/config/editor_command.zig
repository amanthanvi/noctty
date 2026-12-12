//! `editor-command`: the editor a Ctrl+click or quick select opens a
//! compiler's file location in (`src/main.zig:12:5`). A Windows command line,
//! read once when the config loads, whose first word is the editor's full
//! path and whose arguments may hold `{path}`, `{line}` and `{col}`. The App
//! starts the program itself with `expand`'s argv (`os/editor_launch.zig`),
//! never through a shell.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const formatterpkg = @import("formatter.zig");
const LineIterator = @import("../cli/args.zig").LineIterator;
const global = @import("../global.zig");
const local_path = @import("../os/local_path.zig");
const os_path = @import("../os/path.zig");
const shell_integration = @import("../termio/shell_integration.zig");
const windows_ext = @import("../os/windows_ext.zig");

/// Why a value was refused. `src/cli/args.zig` turns each into a message
/// that quotes nothing of the value.
pub const Error = error{
    /// A control or invisible character, or text that is not UTF-8.
    EditorCommandText,
    /// The program is not a full path on a local drive: PATH is never searched.
    EditorProgramNotAbsolute,
    /// The program, or the name its folder stores, is no `.exe`, or the
    /// file is no Windows program this PC runs (`isProgramImage`, then
    /// Windows' own image check, then `machineRuns`).
    EditorProgramNotExe,
    /// The program runs what it is given (`runs_its_argument`), or is a
    /// Scoop shim, which starts another program, maybe through a shell.
    EditorProgramRefused,
    /// Nothing there, a folder, or a name Windows reads as another (a
    /// trailing dot or space).
    EditorProgramMissing,
    /// A placeholder in the program's path, an argument list without
    /// `{path}`, or a `{name}` that is no placeholder.
    EditorPlaceholders,
};

/// What `expand` puts in for the placeholders.
pub const Fill = struct {
    /// The checked, drive-absolute file.
    path: []const u8,
    line: u32,
    /// Null when the link named only a line: `{col}` is then 1.
    col: ?u32 = null,
};

pub const EditorCommand = struct {
    /// The value as written (trimmed), which the formatter writes back.
    text: [:0]const u8,
    /// The program, then each argument as written.
    argv: []const [:0]const u8,

    /// Splits a Windows command line as `CommandLineToArgvW` does and checks
    /// it, the program on disk too. `alloc` is the config's arena.
    pub fn parseCLI(self: *EditorCommand, alloc: Allocator, input_: ?[]const u8) !void {
        const input = std.mem.trim(u8, input_ orelse return error.ValueRequired, " \t");
        if (input.len == 0) return error.ValueRequired;
        // A tab may separate arguments, as a space does, and no more.
        if (!isPlainText(input, .{ .tab = true })) return error.EditorCommandText;

        const wide = try std.unicode.utf8ToUtf16LeAlloc(alloc, input);
        var iter = try std.process.Args.Iterator.Windows.init(alloc, wide);
        defer iter.deinit();
        var argv: std.ArrayList([:0]const u8) = .empty;
        while (iter.next()) |arg| {
            if (std.mem.indexOfScalar(u8, arg, '\t') != null) return error.EditorCommandText;
            try argv.append(alloc, try alloc.dupeSentinel(u8, arg, 0));
        }
        if (argv.items.len == 0 or argv.items[0].len == 0) return error.EditorProgramNotAbsolute;

        // A folder may be named `{anything}`: only placeholders are refused.
        for ([_][]const u8{ "{path}", "{line}", "{col}" }) |placeholder| {
            if (std.mem.indexOf(u8, argv.items[0], placeholder) != null) return error.EditorPlaceholders;
        }
        try checkProgram(alloc, argv.items[0]);
        var paths: usize = 0;
        for (argv.items[1..]) |arg| {
            var it: Placeholders = .{ .text = arg };
            while (try it.next()) |found| paths += @intFromBool(found.kind == .path);
        }
        if (paths == 0) return error.EditorPlaceholders;

        // Only now: a refused line leaves an earlier accepted value in force.
        self.* = .{ .text = try alloc.dupeSentinel(u8, input, 0), .argv = try argv.toOwnedSlice(alloc) };
    }

    pub fn clone(self: *const EditorCommand, alloc: Allocator) Allocator.Error!EditorCommand {
        const argv = try alloc.alloc([:0]const u8, self.argv.len);
        for (self.argv, argv) |arg, *copy| copy.* = try alloc.dupeSentinel(u8, arg, 0);
        return .{ .text = try alloc.dupeSentinel(u8, self.text, 0), .argv = argv };
    }

    pub fn equal(self: EditorCommand, other: EditorCommand) bool {
        return std.mem.eql(u8, self.text, other.text);
    }

    /// The value as written. The config reader takes one pair of quotes off
    /// a value that starts and ends with one, so such a value gets another.
    /// A line longer than the reader takes (`LineIterator.max_line_len`)
    /// drops its optional spaces, as `profile_map.writeLine` does: that form
    /// is never longer than the line the value was read from.
    pub fn formatEntry(self: EditorCommand, formatter: formatterpkg.EntryFormatter) !void {
        const quote: []const u8 = if (self.text.len >= 2 and self.text[0] == '"' and self.text[self.text.len - 1] == '"') "\"" else "";
        const spaced = formatter.name.len + " = ".len + 2 * quote.len + self.text.len <= LineIterator.max_line_len;
        const equals: []const u8 = if (spaced) " = " else "=";
        try formatter.writer.print("{s}{s}{s}{s}{s}\n", .{ formatter.name, equals, quote, self.text, quote });
    }

    /// The program and its arguments with each placeholder replaced inside
    /// its own argument, so a path with spaces stays one argument. Free each
    /// string and the list.
    pub fn expand(self: EditorCommand, alloc: Allocator, fill: Fill) Allocator.Error![]const []const u8 {
        var line_buf: [10]u8 = undefined;
        var col_buf: [10]u8 = undefined;
        const line = std.fmt.bufPrint(&line_buf, "{d}", .{fill.line}) catch unreachable;
        const col = std.fmt.bufPrint(&col_buf, "{d}", .{fill.col orelse 1}) catch unreachable;

        const argv = try alloc.alloc([]const u8, self.argv.len);
        var done: usize = 0;
        errdefer {
            for (argv[0..done]) |arg| alloc.free(arg);
            alloc.free(argv);
        }
        for (self.argv, argv, 0..) |template, *out, i| {
            var text: std.Io.Writer.Allocating = .init(alloc);
            defer text.deinit();
            var it: Placeholders = .{ .text = if (i == 0) "" else template };
            var last: usize = 0;
            // `parseCLI` checked every placeholder.
            while (it.next() catch unreachable) |found| {
                text.writer.writeAll(template[last..found.start]) catch return error.OutOfMemory;
                text.writer.writeAll(switch (found.kind) {
                    .path => fill.path,
                    .line => line,
                    .col => col,
                }) catch return error.OutOfMemory;
                last = found.end;
            }
            text.writer.writeAll(template[last..]) catch return error.OutOfMemory;
            out.* = try text.toOwnedSlice();
            done += 1;
        }
        return argv;
    }
};

/// Programs that run what they are given, by name without `.exe`, besides
/// the shells noctty knows (`shell_integration.shellNamed`: cmd, PowerShell,
/// bash, zsh, fish, Nushell, Elvish): opening a file with one could run the
/// file. Each also under a version-numbered name (`isVersion`). The refusals
/// of scripts and shims (`checkProgram`) cover the rest of the shells and
/// launchers on `PATH`.
const runs_its_argument = [_][]const u8{
    "wsl",      "sh",      "conhost",  "wt",      "wscript", "cscript", "mshta",  "rundll32",
    "regsvr32", "msiexec", "explorer", "sudo",    "runas",   "noctty",  "python", "pythonw",
    "py",       "pyw",     "node",     "bun",     "deno",    "perl",    "wperl",  "ruby",
    "rubyw",    "php",     "php-win",  "php-cgi", "lua",     "tclsh",   "wish",   "java",
    "javaw",
};

fn isExeName(name: []const u8) bool {
    return name.len > ".exe".len and std.ascii.endsWithIgnoreCase(name, ".exe");
}

fn runsItsArgument(exe_name: []const u8) bool {
    const stem = exe_name[0 .. exe_name.len - ".exe".len];
    // A shell too under a version-numbered name (`bash5`, `pwsh7.4`): no
    // shell's own name ends in a digit or a dot.
    if (shell_integration.shellNamed(std.mem.trimEnd(u8, stem, "0123456789.")) != null) return true;
    for (runs_its_argument) |name| {
        if (stem.len >= name.len and std.ascii.eqlIgnoreCase(stem[0..name.len], name) and isVersion(stem[name.len..]))
            return true;
    }
    return false;
}

/// Whether `text`, what follows a program's name, is nothing or a version:
/// digits and dots, as in `python3`, `python3.12`, `lua54` or `perl5.38.2`.
fn isVersion(text: []const u8) bool {
    for (text) |ch| if (!std.ascii.isDigit(ch) and ch != '.') return false;
    return true;
}

test "editor command: an interpreter is refused under a version-numbered name too" {
    for ([_]struct { []const u8, bool }{
        .{ "python.exe", true },      .{ "python3.exe", true },       .{ "PYTHON3.12.EXE", true },
        .{ "pythonw3.12.exe", true }, .{ "py3.exe", true },           .{ "lua54.exe", true },
        .{ "lua5.4.exe", true },      .{ "tclsh86.exe", true },       .{ "wish86.exe", true },
        .{ "perl5.38.2.exe", true },  .{ "ruby3.3.exe", true },       .{ "rubyw.exe", true },
        .{ "wperl.exe", true },       .{ "php-win.exe", true },       .{ "php8.3.exe", true },
        .{ "node20.exe", true },      .{ "pwsh.exe", true },
        // The shells too.
                 .{ "bash5.exe", true },
        .{ "pwsh7.4.exe", true },     .{ "ZSH5.9.exe", true },        .{ "nu0.99.exe", true },
        .{ "cmd2.exe", true },
        // A name that only starts like one is not that program.
               .{ "Code.exe", false },         .{ "notepad++.exe", false },
        .{ "shotcut.exe", false },    .{ "pycharm64.exe", false },    .{ "nodepad.exe", false },
        .{ "explorer++.exe", false }, .{ "sublime_text.exe", false }, .{ "wt-editor.exe", false },
        .{ "javafx.exe", false },
    }) |case| {
        std.testing.expectEqual(case[1], runsItsArgument(case[0])) catch |err| {
            std.debug.print("{s}\n", .{case[0]});
            return err;
        };
    }
}

/// Checks `path` as an editor noctty may start: a full path on a local
/// drive to an existing Windows program this PC runs that is no shell, no
/// `runs_its_argument` program and no Scoop shim. The file is opened
/// through `local_path.open`, which contacts no share and refuses a link
/// that leaves the local drives, and Windows maps it as a program image
/// without running it. The config load checks it, and the App again before
/// each start.
pub fn checkProgram(alloc: Allocator, path: []const u8) (Allocator.Error || Error)!void {
    if (!os_path.isDriveAbsolutePath(path) or std.mem.indexOfScalar(u8, path[2..], ':') != null)
        return error.EditorProgramNotAbsolute;
    // Windows drops a name's trailing dots and spaces (`Code.exe.` starts
    // `Code.exe`): check only the name that runs.
    var components = std.mem.tokenizeAny(u8, path[3..], "/\\");
    while (components.next()) |component| {
        if (std.mem.eql(u8, component, ".") or std.mem.eql(u8, component, "..")) continue;
        if (std.mem.indexOfScalar(u8, ". ", component[component.len - 1]) != null) return error.EditorProgramMissing;
    }
    const name = std.fs.path.basename(path);
    if (!isExeName(name)) return error.EditorProgramNotExe;
    if (runsItsArgument(name)) return error.EditorProgramRefused;
    if (comptime builtin.os.tag != .windows) return;

    // On the UI thread: a cloud placeholder is refused, not fetched.
    const found = switch (try local_path.open(alloc, path, .{ .data = true, .cloud = .refuse })) {
        .found => |hit| hit,
        .missing, .refused => return error.EditorProgramMissing,
    };
    defer found.deinit(alloc);
    const stat = found.file.stat(global.io()) catch return error.EditorProgramMissing;
    if (stat.kind != .file) return error.EditorProgramMissing;
    // The name the folder stores (`POWERS~1.EXE` is `powershell.exe`).
    const stored = found.storedName(alloc) orelse return error.EditorProgramMissing;
    defer alloc.free(stored);
    if (!isExeName(stored)) return error.EditorProgramNotExe;
    if (runsItsArgument(stored)) return error.EditorProgramRefused;
    // Anything but a Windows program can make CreateProcessW show Windows'
    // modal 16-bit box on the UI thread (EDITOR-LAUNCH-16BIT).
    var header: [image_header_len]u8 = undefined;
    const count = found.file.readPositionalAll(global.io(), &header, 0) catch return error.EditorProgramMissing;
    if (!isProgramImage(header[0..count])) return error.EditorProgramNotExe;
    // Windows' own answer, without running it: an image section refuses a
    // file whose headers pass but whose image does not (headers alone, a
    // truncated program). It needs the FILE_READ_DATA `.data` gives.
    const section = windows_ext.CreateFileMappingW(found.file.handle, null, windows_ext.PAGE_READONLY | windows_ext.SEC_IMAGE_NO_EXECUTE, 0, 0, null) orelse
        return error.EditorProgramNotExe;
    windows_ext.CloseHandle(section);
    // An image section takes any of the three machines on any PC.
    const machine = imageMachine(header[0..count]);
    if (!machineRuns(nativeMachine(), machine, windows_ext.machineTypeAttributes(machine))) return error.EditorProgramNotExe;
    // A Scoop shim reads `<name>.shim` beside it and starts what it names,
    // a `.cmd` or `.ps1` among them. Beside both names: a shim reached by
    // its 8.3 alias (`SHIMME~1.EXE`) keeps its `.shim` under the long one.
    const folder = std.fs.path.dirname(found.path) orelse return error.EditorProgramMissing;
    for ([_][]const u8{ std.fs.path.basename(found.path), stored }) |exe| {
        const leaf = try std.fmt.allocPrint(alloc, "{s}.shim", .{exe[0 .. exe.len - ".exe".len]});
        defer alloc.free(leaf);
        const shim = try std.fs.path.join(alloc, &.{ folder, leaf });
        defer alloc.free(shim);
        switch (try local_path.open(alloc, shim, .{ .cloud = .refuse })) {
            .missing => {},
            .found => |hit| {
                hit.deinit(alloc);
                return error.EditorProgramRefused;
            },
            // A `.shim` the open will not take (a cloud placeholder the shim
            // would fetch, a link off the local drives) is still one the
            // shim can read.
            .refused => return error.EditorProgramRefused,
        }
    }
}

/// How much of a program `checkProgram` reads: its PE headers must start
/// inside it.
const image_header_len = 4096;

/// Whether `header`, the start of a file, is a program CreateProcessW starts
/// as one: an `MZ` header whose `e_lfanew` (at 0x3C) points to `PE\0\0`
/// inside `header`, a file header for i386, AMD64 or ARM64 that marks an
/// executable image and no DLL, and a PE32 or PE32+ optional header for the
/// Windows GUI or console subsystem. A DOS program, a DLL, a native-subsystem
/// image or a damaged file is not.
fn isProgramImage(header: []const u8) bool {
    if (header.len < 0x40 or !std.mem.eql(u8, header[0..2], "MZ")) return false;
    const pe = std.mem.readInt(u32, header[0x3c..0x40], .little);
    // The signature, the 20-byte file header and the optional header up to
    // its Subsystem (at 0x44 in PE32 and PE32+ alike).
    if (header.len < image_headers_len or pe > header.len - image_headers_len or
        !std.mem.eql(u8, header[pe..][0..4], "PE\x00\x00")) return false;
    const file_header = header[pe + 4 ..][0..20];
    switch (std.mem.readInt(u16, file_header[0..2], .little)) {
        windows_ext.IMAGE_FILE_MACHINE_I386, windows_ext.IMAGE_FILE_MACHINE_AMD64, windows_ext.IMAGE_FILE_MACHINE_ARM64 => {},
        else => return false,
    }
    const characteristics = std.mem.readInt(u16, file_header[18..20], .little);
    if (characteristics & image_file_executable_image == 0 or characteristics & image_file_dll != 0) return false;
    const magic = std.mem.readInt(u16, header[pe + 24 ..][0..2], .little);
    if (magic != 0x10b and magic != 0x20b) return false;
    const subsystem = std.mem.readInt(u16, header[pe + 24 + 0x44 ..][0..2], .little);
    return subsystem == image_subsystem_windows_gui or subsystem == image_subsystem_windows_cui;
}

/// The bytes from `PE\0\0` to the end of the optional header's Subsystem.
const image_headers_len = 4 + 20 + 0x46;
const image_file_executable_image: u16 = 0x0002;
const image_file_dll: u16 = 0x2000;
const image_subsystem_windows_gui: u16 = 2;
const image_subsystem_windows_cui: u16 = 3;

/// The machine of a header `isProgramImage` accepted.
fn imageMachine(header: []const u8) u16 {
    const pe = std.mem.readInt(u32, header[0x3c..0x40], .little);
    return std.mem.readInt(u16, header[pe + 4 ..][0..2], .little);
}

/// This PC's machine, from `IsWow64Process2`, else the one noctty was built
/// for, as `gl_startup.nativeMachineOrBuild` falls back.
fn nativeMachine() u16 {
    const arch = windows_ext.detectProcessArchitecture() orelse return windows_ext.build_machine;
    if (arch.native_machine == windows_ext.IMAGE_FILE_MACHINE_UNKNOWN) return windows_ext.build_machine;
    return arch.native_machine;
}

/// Whether a PC whose machine is `native` runs a program built for `image`.
/// `attributes` is what Windows 11 says of `image`
/// (`windows_ext.machineTypeAttributes`): it decides when there. Without
/// it the PC is taken to be Windows 10, whose x64 runs x64 and x86 programs
/// and whose ARM64 runs ARM64 and x86 ones (x64 emulation is Windows 11's).
fn machineRuns(native: u16, image: u16, attributes: ?u32) bool {
    if (attributes) |known| return known & windows_ext.MACHINE_ATTRIBUTES_UserEnabled != 0;
    const x86 = windows_ext.IMAGE_FILE_MACHINE_I386;
    const x64 = windows_ext.IMAGE_FILE_MACHINE_AMD64;
    const arm64 = windows_ext.IMAGE_FILE_MACHINE_ARM64;
    return switch (native) {
        x64 => image == x64 or image == x86,
        arm64 => image == arm64 or image == x86,
        x86 => image == x86,
        else => image == native,
    };
}

test "editor command: a program runs where Windows says it does, else on its own machine and as x86" {
    const x86 = windows_ext.IMAGE_FILE_MACHINE_I386;
    const x64 = windows_ext.IMAGE_FILE_MACHINE_AMD64;
    const arm64 = windows_ext.IMAGE_FILE_MACHINE_ARM64;
    // What this x64 Windows 11 PC reports: x86 0x5, x64 0x3, ARM64 0x0.
    const user = windows_ext.MACHINE_ATTRIBUTES_UserEnabled;
    const kernel = windows_ext.MACHINE_ATTRIBUTES_KernelEnabled;
    const wow64 = windows_ext.MACHINE_ATTRIBUTES_Wow64Container;
    var failed = false;
    for ([_]struct { u16, u16, ?u32, bool }{
        // Windows 10 on ARM: no attributes, and no x64 emulation.
        .{ arm64, arm64, null, true },      .{ arm64, x86, null, true },            .{ arm64, x64, null, false },
        // Windows 11 on ARM: x64 runs when Windows says so.
        .{ arm64, x64, user, true },        .{ arm64, arm64, user | kernel, true },
        // x64 Windows 11, then Windows 10.
        .{ x64, x86, user | wow64, true },
        .{ x64, x64, user | kernel, true }, .{ x64, arm64, 0, false },              .{ x64, x64, null, true },
        .{ x64, x86, null, true },          .{ x64, arm64, null, false },           .{ x86, x86, null, true },
        .{ x86, x64, null, false },         .{ x86, arm64, null, false },
        // Attributes without UserEnabled refuse, whatever the table says.
                  .{ arm64, x64, kernel, false },
        .{ x64, x86, wow64, false },        .{ x64, x64, 0, false },
    }) |case| {
        std.testing.expectEqual(case[3], machineRuns(case[0], case[1], case[2])) catch {
            std.debug.print("native 0x{x:0>4} image 0x{x:0>4} attributes {any}\n", .{ case[0], case[1], case[2] });
            failed = true;
        };
    }
    if (failed) return error.TestUnexpectedResult;
}

/// The link opener's `isSafeLinkText` set: no control, bidi or invisible
/// character, and valid UTF-8; a tab only with `allow.tab`.
fn isPlainText(text: []const u8, allow: struct { tab: bool = false }) bool {
    const view = std.unicode.Utf8View.init(text) catch return false;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| switch (cp) {
        '\t' => if (!allow.tab) return false,
        0x00...0x08, 0x0A...0x1F, 0x7F...0x9F, 0x061C, 0x200B...0x200F, 0x202A...0x202E, 0x2066...0x2069, 0x2028...0x2029, 0x2060, 0xFEFF => return false,
        else => {},
    };
    return true;
}

const Placeholder = enum { path, line, col };

/// The placeholders in one argument, in order. A `{` that does not open a
/// `{name}` of ASCII letters is text; a `{name}` that is no placeholder is
/// an error.
const Placeholders = struct {
    text: []const u8,
    index: usize = 0,

    fn next(self: *Placeholders) Error!?struct { kind: Placeholder, start: usize, end: usize } {
        while (std.mem.indexOfScalarPos(u8, self.text, self.index, '{')) |open| {
            var end = open + 1;
            while (end < self.text.len and std.ascii.isAlphabetic(self.text[end])) end += 1;
            self.index = open + 1;
            if (end == open + 1 or end == self.text.len or self.text[end] != '}') continue;
            self.index = end + 1;
            const kind = std.meta.stringToEnum(Placeholder, self.text[open + 1 .. end]) orelse return error.EditorPlaceholders;
            return .{ .kind = kind, .start = open, .end = end + 1 };
        }
        return null;
    }
};

/// For tests: a stand-in editor `name` in `dir`, a copy of the system
/// folder's `where.exe`, so it passes `checkProgram` on any PC. No test may
/// start it (EDITOR-LAUNCH-16BIT). Its full path, owned by `alloc`.
pub fn testProgram(alloc: Allocator, dir: std.Io.Dir, name: []const u8) ![:0]u8 {
    const system = try std.unicode.wtf16LeToWtf8Alloc(alloc, std.os.windows.getSystemDirectoryWtf16Le());
    defer alloc.free(system);
    const source = try std.fs.path.join(alloc, &.{ system, "where.exe" });
    defer alloc.free(source);
    try std.Io.Dir.cwd().copyFile(source, dir, name, std.testing.io, .{});
    return dir.realPathFileAlloc(std.testing.io, name, alloc);
}

/// For tests: a DOS header whose `e_lfanew` is 0x40, then `PE\0\0`, a file
/// header with `machine` and `characteristics`, and an optional header with
/// `magic` up to its Subsystem, the Windows GUI one.
fn testImage(machine: u16, characteristics: u16, magic: u16) [0x40 + image_headers_len]u8 {
    var image: [0x40 + image_headers_len]u8 = @splat(0);
    image[0..2].* = "MZ".*;
    std.mem.writeInt(u32, image[0x3c..0x40], 0x40, .little);
    image[0x40..0x44].* = "PE\x00\x00".*;
    std.mem.writeInt(u16, image[0x44..0x46], machine, .little);
    std.mem.writeInt(u16, image[0x56..0x58], characteristics, .little);
    std.mem.writeInt(u16, image[0x58..0x5a], magic, .little);
    std.mem.writeInt(u16, image[0x9c..0x9e], image_subsystem_windows_gui, .little);
    return image;
}

test "editor command: only a PE program for i386, AMD64 or ARM64 counts as a Windows program" {
    const exe = image_file_executable_image;
    const amd64 = windows_ext.IMAGE_FILE_MACHINE_AMD64;
    const valid = testImage(amd64, exe, 0x20b);
    var past_end = valid;
    std.mem.writeInt(u32, past_end[0x3c..0x40], valid.len - 25, .little);
    var huge = valid;
    std.mem.writeInt(u32, huge[0x3c..0x40], std.math.maxInt(u32), .little);
    var dos_stub = valid;
    dos_stub[0x40..0x44].* = "Th\x00\x00".*;
    var stub_at_zero = valid;
    std.mem.writeInt(u32, stub_at_zero[0x3c..0x40], 0, .little);
    var padded: [0x400]u8 = @splat(0);
    @memcpy(padded[0..0x40], valid[0..0x40]);
    std.mem.writeInt(u32, padded[0x3c..0x40], 0x200, .little);
    @memcpy(padded[0x200..][0..image_headers_len], valid[0x40..]);
    var console = valid;
    std.mem.writeInt(u16, console[0x9c..0x9e], image_subsystem_windows_cui, .little);
    var native_subsystem = valid;
    std.mem.writeInt(u16, native_subsystem[0x9c..0x9e], 1, .little);
    const x86 = testImage(windows_ext.IMAGE_FILE_MACHINE_I386, exe, 0x10b);
    const arm64 = testImage(windows_ext.IMAGE_FILE_MACHINE_ARM64, exe | 0x0020, 0x20b);
    const dll = testImage(amd64, exe | image_file_dll, 0x20b);
    const not_executable = testImage(amd64, 0, 0x20b);
    const arm32 = testImage(windows_ext.IMAGE_FILE_MACHINE_ARMNT, exe, 0x10b);
    const unknown = testImage(0x1234, exe, 0x20b);
    const rom = testImage(amd64, exe, 0x107);
    var failed = false;
    for ([_]struct { []const u8, bool }{
        .{ &x86, true },
        .{ &valid, true },
        .{ &arm64, true },
        .{ &padded, true },
        .{ &console, true },
        .{ "MZ", false },
        .{ "MZ stand-in editor", false },
        .{ "@echo off\r\n", false },
        .{ "", false },
        .{ &dos_stub, false },
        .{ &stub_at_zero, false },
        .{ &past_end, false },
        .{ &huge, false },
        // Too short to hold the Subsystem.
        .{ valid[0 .. valid.len - 1], false },
        .{ valid[0..0x44], false },
        .{ &dll, false },
        .{ &not_executable, false },
        .{ &arm32, false },
        .{ &unknown, false },
        .{ &rom, false },
        .{ &native_subsystem, false },
    }, 0..) |case, i| {
        std.testing.expectEqual(case[1], isProgramImage(case[0])) catch {
            std.debug.print("case {d}\n", .{i});
            failed = true;
        };
    }
    if (failed) return error.TestUnexpectedResult;
}

test "editor command: a quoted program path and arguments are read as Windows reads them" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "Microsoft VS Code");
    const code = try testProgram(alloc, tmp.dir, "Microsoft VS Code/Code.exe");
    const zed = try testProgram(alloc, tmp.dir, "zed.exe");
    const npp = try testProgram(alloc, tmp.dir, "notepad++.exe");

    for ([_]struct { []const u8, []const []const u8 }{
        // The three documented forms.
        .{ try std.fmt.allocPrint(alloc, "\"{s}\" -g {{path}}:{{line}}:{{col}}", .{code}), &.{ code, "-g", "{path}:{line}:{col}" } },
        // (Unquoted only where the test folder's path has no space.)
        .{
            if (std.mem.indexOfScalar(u8, zed, ' ') == null)
                try std.fmt.allocPrint(alloc, "{s} {{path}}:{{line}}:{{col}}", .{zed})
            else
                try std.fmt.allocPrint(alloc, "\"{s}\" {{path}}:{{line}}:{{col}}", .{zed}),
            &.{ zed, "{path}:{line}:{col}" },
        },
        .{ try std.fmt.allocPrint(alloc, "\"{s}\" -n{{line}} {{path}}", .{npp}), &.{ npp, "-n{line}", "{path}" } },
        // Quotes group and come off, `\"` is a quote, and other braces, `%`
        // and cmd's metacharacters are text.
        .{
            try std.fmt.allocPrint(alloc, "  \"{s}\"  --goto \"{{path}}\" \"a b\" a\\\"b %X% & {{x {{}} {{ }}  ", .{zed}),
            &.{ zed, "--goto", "{path}", "a b", "a\"b", "%X%", "&", "{x", "{}", "{", "}" },
        },
        // A tab separates arguments as a space does.
        .{ try std.fmt.allocPrint(alloc, "\"{s}\"\t-n{{line}}\t {{path}}", .{npp}), &.{ npp, "-n{line}", "{path}" } },
    }) |case| {
        var editor: EditorCommand = undefined;
        try editor.parseCLI(alloc, case[0]);
        try std.testing.expectEqual(case[1].len, editor.argv.len);
        for (case[1], editor.argv) |want, got| try std.testing.expectEqualStrings(want, got);
        try std.testing.expectEqualStrings(std.mem.trim(u8, case[0], " "), editor.text);
    }
}

test "editor command: a shell, a script, a shim or a program not on disk is refused" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const editor_exe = try testProgram(alloc, tmp.dir, "editor.exe");
    const dir = std.fs.path.dirname(editor_exe).?;
    // Not a Windows program, whatever its name says.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "script.exe", .data = "@echo off\r\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "dos.exe", .data = "MZ stand-in editor" });
    // Headers `isProgramImage` takes, with no image behind them.
    const headers_only = testImage(windows_ext.IMAGE_FILE_MACHINE_AMD64, image_file_executable_image, 0x20b);
    try std.testing.expect(isProgramImage(&headers_only));
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "headers.exe", .data = &headers_only });
    try tmp.dir.createDirPath(std.testing.io, "folder.exe");
    _ = try testProgram(alloc, tmp.dir, "run.cmd");
    _ = try testProgram(alloc, tmp.dir, "shimmed.exe");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "shimmed.shim", .data = "path = C:\\x\\x.cmd\r\n" });
    _ = try testProgram(alloc, tmp.dir, "PwSh.EXE");
    var failed = false;

    for ([_]struct { []const u8, anyerror }{
        // PATH is never searched; `code` on PATH is a `.cmd` script.
        .{ "code -g {path}:{line}", error.EditorProgramNotAbsolute },
        .{ "Code.exe -g {path}:{line}", error.EditorProgramNotAbsolute },
        .{ ".\\{dir}\\editor.exe {path}", error.EditorProgramNotAbsolute },
        .{ "C:editor.exe {path}", error.EditorProgramNotAbsolute },
        .{ "\\\\server\\share\\editor.exe {path}", error.EditorProgramNotAbsolute },
        .{ "\\\\?\\C:\\editor.exe {path}", error.EditorProgramNotAbsolute },
        .{ "C:\\x\\editor.exe:stream {path}", error.EditorProgramNotAbsolute },
        .{ "\"\" {path}", error.EditorProgramNotAbsolute },
        // Programs that run what they are given, by any path or case, and a
        // shim.
        .{ "C:\\Windows\\System32\\cmd.exe /c {path}", error.EditorProgramRefused },
        .{ "\"C:\\Program Files\\PowerShell\\7\\pwsh.exe\" {path}", error.EditorProgramRefused },
        .{ "C:\\Windows\\System32\\wsl.exe vim {path}", error.EditorProgramRefused },
        .{ "\"C:\\Program Files\\Git\\bin\\BASH.EXE\" -c {path}", error.EditorProgramRefused },
        .{ "C:\\Windows\\System32\\rundll32.exe {path}", error.EditorProgramRefused },
        .{ "C:\\Users\\me\\scoop\\apps\\nu\\current\\nu.exe {path}", error.EditorProgramRefused },
        .{ "\"C:\\Program Files\\fish\\bin\\FISH.exe\" {path}", error.EditorProgramRefused },
        .{ "\"C:\\Program Files\\Git\\usr\\bin\\perl.exe\" {path}", error.EditorProgramRefused },
        .{ "C:\\Ruby33-x64\\bin\\ruby.exe {path}", error.EditorProgramRefused },
        .{ "\"C:\\Program Files\\Java\\jdk-21\\bin\\javaw.exe\" {path}", error.EditorProgramRefused },
        .{ "C:\\tools\\bun.exe {path}", error.EditorProgramRefused },
        .{ "C:\\Users\\me\\.deno\\bin\\deno.exe run {path}", error.EditorProgramRefused },
        .{ "\"{dir}\\PwSh.EXE\" {path}", error.EditorProgramRefused },
        .{ "\"{dir}\\shimmed.exe\" {path}", error.EditorProgramRefused },
        // Scripts, and files that are no Windows program.
        .{ "\"{dir}\\run.cmd\" {path}", error.EditorProgramNotExe },
        .{ "C:\\x\\run.ps1 {path}", error.EditorProgramNotExe },
        .{ "C:\\x\\.exe {path}", error.EditorProgramNotExe },
        .{ "\"{dir}\\script.exe\" {path}", error.EditorProgramNotExe },
        .{ "\"{dir}\\dos.exe\" {path}", error.EditorProgramNotExe },
        .{ "\"{dir}\\headers.exe\" {path}", error.EditorProgramNotExe },
        // Nothing there, a folder, a name Windows would read as another.
        .{ "\"{dir}\\missing.exe\" {path}", error.EditorProgramMissing },
        .{ "\"{dir}\\folder.exe\" {path}", error.EditorProgramMissing },
        .{ "\"{dir}\\editor.exe.\" {path}", error.EditorProgramMissing },
        .{ "\"{dir}\\editor.exe \" {path}", error.EditorProgramMissing },
        // Placeholders go in the arguments, and `{path}` must be one.
        .{ "C:\\{path}\\editor.exe {path}", error.EditorPlaceholders },
        .{ "\"{dir}\\editor.exe\" -n{line}", error.EditorPlaceholders },
        .{ "\"{dir}\\editor.exe\" {path}:{row}", error.EditorPlaceholders },
        .{ "\"{dir}\\editor.exe\" {Path}", error.EditorPlaceholders },
        // Control, bidi and invisible characters, and text that is not UTF-8.
        .{ "\"{dir}\\editor.exe\" {path}\x1b[2J", error.EditorCommandText },
        .{ "\"{dir}\\editor.exe\" {path}\u{202E}", error.EditorCommandText },
        .{ "\"{dir}\\editor.exe\" {path} \xff", error.EditorCommandText },
        // A tab separates arguments, and is refused inside one.
        .{ "\"{dir}\\editor.exe\" \"{path}\tx\"", error.EditorCommandText },
        .{ "\"{dir}\\editor.exe\t\" {path}", error.EditorCommandText },
        .{ " \t ", error.ValueRequired },
    }) |case| {
        const text = try std.mem.replaceOwned(u8, alloc, case[0], "{dir}", dir);
        var editor: EditorCommand = .{ .text = "kept", .argv = &.{} };
        // Every case runs, so a failure names each line it concerns.
        std.testing.expectError(case[1], editor.parseCLI(alloc, text)) catch {
            std.debug.print("editor-command = {s}\n", .{text});
            failed = true;
            continue;
        };
        try std.testing.expectEqualStrings("kept", editor.text);
    }

    // A program for a machine this PC does not run: the stand-in with its
    // machine set to ARM64, on a PC that is not ARM64. Windows maps it all
    // the same.
    if (nativeMachine() != windows_ext.IMAGE_FILE_MACHINE_ARM64) {
        const foreign = try testProgram(alloc, tmp.dir, "foreign.exe");
        const image = try tmp.dir.readFileAlloc(std.testing.io, "foreign.exe", alloc, .limited(1 << 20));
        const pe = std.mem.readInt(u32, image[0x3c..0x40], .little);
        std.mem.writeInt(u16, image[pe + 4 ..][0..2], windows_ext.IMAGE_FILE_MACHINE_ARM64, .little);
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "foreign.exe", .data = image });
        var editor: EditorCommand = .{ .text = "kept", .argv = &.{} };
        std.testing.expectError(error.EditorProgramNotExe, editor.parseCLI(alloc, try std.fmt.allocPrint(alloc, "\"{s}\" {{path}}", .{foreign}))) catch {
            std.debug.print("editor-command = (a program for ARM64 on this PC)\n", .{});
            failed = true;
        };
    }

    // A Scoop program whose `.shim` is a cloud placeholder: the open will not
    // take the `.shim`, and the program beside it would still read it.
    {
        _ = try testProgram(alloc, tmp.dir, "cloudshim.exe");
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "cloudshim.shim", .data = "path = C:\\x\\x.cmd\r\n" });
        local_path.test_cloud.name = "cloudshim.shim";
        defer local_path.test_cloud.reset();
        var editor: EditorCommand = .{ .text = "kept", .argv = &.{} };
        const text = try std.fmt.allocPrint(alloc, "\"{s}\\cloudshim.exe\" {{path}}", .{dir});
        std.testing.expectError(error.EditorProgramRefused, editor.parseCLI(alloc, text)) catch {
            std.debug.print("editor-command = (a Scoop program whose .shim is a cloud placeholder)\n", .{});
            failed = true;
        };
    }
    if (failed) return error.TestUnexpectedResult;

    // The control: the same folder's stand-in editor is taken.
    var editor: EditorCommand = undefined;
    try editor.parseCLI(alloc, try std.fmt.allocPrint(alloc, "\"{s}\" {{path}}", .{editor_exe}));
    try std.testing.expectEqualStrings(editor_exe, editor.argv[0]);
}

test "editor command: a Scoop shim reached by its 8.3 alias is refused by its long name's .shim" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // In the temp folder: the checkout's drive may make no 8.3 names (a
    // ReFS Dev Drive, a CI work drive).
    var tmp = try @import("../os/TempDir.zig").init();
    defer tmp.deinit();
    const long = try testProgram(alloc, tmp.dir, "scoopeditor.exe");
    const short = short: {
        const GetShortPathNameW = struct {
            extern "kernel32" fn GetShortPathNameW(long: [*:0]const u16, short: [*]u16, len: u32) callconv(.winapi) u32;
        }.GetShortPathNameW;
        const long_w = try std.unicode.utf8ToUtf16LeAllocZ(alloc, long);
        var short_w: [std.os.windows.PATH_MAX_WIDE]u16 = undefined;
        const len = GetShortPathNameW(long_w.ptr, &short_w, short_w.len);
        if (len == 0 or len >= short_w.len) return error.Unexpected;
        break :short try std.unicode.utf16LeToUtf8Alloc(alloc, short_w[0..len]);
    };
    if (std.mem.eql(u8, std.fs.path.basename(short), "scoopeditor.exe")) {
        std.log.warn("no 8.3 alias for scoopeditor.exe; 8.3 names are off on this volume", .{});
        return error.SkipZigTest;
    }
    const text = try std.fmt.allocPrint(alloc, "\"{s}\" {{path}}", .{short});

    // The control: by its alias, without a `.shim`, the stand-in is taken.
    var editor: EditorCommand = undefined;
    try editor.parseCLI(alloc, text);
    // With an inert `.shim` beside its long name, it is not.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "scoopeditor.shim", .data = "path = C:\\x\\x.cmd\r\n" });
    var refused: EditorCommand = .{ .text = "kept", .argv = &.{} };
    try std.testing.expectError(error.EditorProgramRefused, refused.parseCLI(alloc, text));
    try std.testing.expectEqualStrings("kept", refused.text);
}

test "editor command: placeholders are filled inside their argument, and the value formats back" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const exe = try testProgram(arena.allocator(), tmp.dir, "editor.exe");

    var editor: EditorCommand = undefined;
    const text = try std.fmt.allocPrint(arena.allocator(), "\"{s}\" -g {{path}}:{{line}}:{{col}} -n{{line}} {{path}} {{x %path%", .{exe});
    try editor.parseCLI(arena.allocator(), text);
    const max = local_path.Location.max;
    for ([_]struct { Fill, []const []const u8 }{
        .{ .{ .path = "C:\\src\\main.zig", .line = 142, .col = 9 }, &.{ exe, "-g", "C:\\src\\main.zig:142:9", "-n142", "C:\\src\\main.zig", "{x", "%path%" } },
        // Spaces, `%`, cmd's metacharacters and a placeholder's spelling in
        // the path stay as written, in one argument; no column is 1.
        .{
            .{ .path = "C:\\a b\\100%x%&^!{line}.zig", .line = 1 },
            &.{ exe, "-g", "C:\\a b\\100%x%&^!{line}.zig:1:1", "-n1", "C:\\a b\\100%x%&^!{line}.zig", "{x", "%path%" },
        },
        .{ .{ .path = "C:\\x.zig", .line = max, .col = max }, &.{ exe, "-g", "C:\\x.zig:2147483647:2147483647", "-n2147483647", "C:\\x.zig", "{x", "%path%" } },
    }) |case| {
        const argv = try editor.expand(alloc, case[0]);
        defer {
            for (argv) |arg| alloc.free(arg);
            alloc.free(argv);
        }
        try std.testing.expectEqual(case[1].len, argv.len);
        for (case[1], argv) |want, got| try std.testing.expectEqualStrings(want, got);
    }

    // A value that starts and ends with a quote gets one more pair, which
    // the config reader takes off again. The longest values the reader takes
    // (written `key=value`, the quoted one in its extra pair) come back
    // without the optional spaces, which would make the line too long.
    const a = arena.allocator();
    const line_max = LineIterator.max_line_len;
    const plain = try std.fmt.allocPrint(a, "\"{s}\" {{path}} ", .{exe});
    const quoted = try std.fmt.allocPrint(a, "\"{s}\" \"{{path}}", .{exe});
    const plain_pad = try a.alloc(u8, line_max - "editor-command=".len - plain.len);
    @memset(plain_pad, 'x');
    const quoted_pad = try a.alloc(u8, line_max - "editor-command=\"\"".len - quoted.len - 1);
    @memset(quoted_pad, 'x');
    for ([_]struct { []const u8, []const u8 }{
        .{ text, "editor-command = " },
        .{ try std.fmt.allocPrint(a, "\"{s}\" \"{{path}}\"", .{exe}), "editor-command = \"" },
        .{ try std.mem.concat(a, u8, &.{ plain, plain_pad }), "editor-command=" },
        .{ try std.mem.concat(a, u8, &.{ quoted, quoted_pad, "\"" }), "editor-command=\"" },
    }) |case| {
        const value = case[0];
        var parsed: EditorCommand = undefined;
        try parsed.parseCLI(a, value);
        var buf: std.Io.Writer.Allocating = .init(alloc);
        defer buf.deinit();
        try parsed.formatEntry(formatterpkg.entryFormatter("editor-command", &buf.writer));
        try std.testing.expect(std.mem.startsWith(u8, buf.written(), case[1]));
        // Read back as the loader reads it.
        var reader: std.Io.Reader = .fixed(buf.written());
        var lines: LineIterator = .{ .r = &reader };
        const arg = lines.next() orelse return error.TestUnexpectedResult;
        try std.testing.expect(arg.ptr != LineIterator.skipped_line.ptr);
        try std.testing.expect(std.mem.startsWith(u8, arg, "--editor-command="));
        var reread: EditorCommand = undefined;
        try reread.parseCLI(a, arg["--editor-command=".len..]);
        try std.testing.expectEqualStrings(value, reread.text);
        try std.testing.expect((try parsed.clone(a)).equal(parsed));
    }
}
