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
const global = @import("../global.zig");
const local_path = @import("../os/local_path.zig");
const os_path = @import("../os/path.zig");
const shell_integration = @import("../termio/shell_integration.zig");

/// Why a value was refused. `src/cli/args.zig` turns each into a message
/// that quotes nothing of the value.
pub const Error = error{
    /// A control or invisible character, or text that is not UTF-8.
    EditorCommandText,
    /// The program is not a full path on a local drive: PATH is never searched.
    EditorProgramNotAbsolute,
    /// The program, or the name its folder stores, is no `.exe`, or the
    /// file is no Windows program.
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
        if (!isPlainText(input)) return error.EditorCommandText;

        const wide = try std.unicode.utf8ToUtf16LeAlloc(alloc, input);
        var iter = try std.process.Args.Iterator.Windows.init(alloc, wide);
        defer iter.deinit();
        var argv: std.ArrayList([:0]const u8) = .empty;
        while (iter.next()) |arg| try argv.append(alloc, try alloc.dupeSentinel(u8, arg, 0));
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
    pub fn formatEntry(self: EditorCommand, formatter: formatterpkg.EntryFormatter) !void {
        if (self.text.len >= 2 and self.text[0] == '"' and self.text[self.text.len - 1] == '"') {
            return formatter.writer.print("{s} = \"{s}\"\n", .{ formatter.name, self.text });
        }
        try formatter.formatEntry([]const u8, self.text);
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
/// file. The refusals of scripts and shims (`checkProgram`) cover the rest
/// of the shells and launchers on `PATH`.
const runs_its_argument = [_][]const u8{
    "wsl",      "sh",      "conhost",  "wt",   "wscript", "cscript", "mshta",  "rundll32",
    "regsvr32", "msiexec", "explorer", "sudo", "runas",   "noctty",  "python", "pythonw",
    "py",       "pyw",     "node",
};

fn isExeName(name: []const u8) bool {
    return name.len > ".exe".len and std.ascii.endsWithIgnoreCase(name, ".exe");
}

fn runsItsArgument(exe_name: []const u8) bool {
    const stem = exe_name[0 .. exe_name.len - ".exe".len];
    if (shell_integration.shellNamed(stem) != null) return true;
    for (runs_its_argument) |name| if (std.ascii.eqlIgnoreCase(stem, name)) return true;
    return false;
}

/// Checks `path` as an editor noctty may start: a full path on a local
/// drive to an existing Windows program that is no shell, no
/// `runs_its_argument` program and no Scoop shim. The file is opened
/// through `local_path.open`, which contacts no share and refuses a link
/// that leaves the local drives. The config load checks it, and the App
/// again before each start.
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
    // A script renamed `.exe` lacks the DOS header CreateProcessW wants.
    var magic: [2]u8 = undefined;
    const count = found.file.readPositionalAll(global.io(), &magic, 0) catch return error.EditorProgramMissing;
    if (count != 2 or !std.mem.eql(u8, &magic, "MZ")) return error.EditorProgramNotExe;
    // A Scoop shim reads `<name>.shim` beside it and starts what it names,
    // a `.cmd` or `.ps1` among them.
    const shim = try std.fmt.allocPrint(alloc, "{s}.shim", .{found.path[0 .. found.path.len - ".exe".len]});
    defer alloc.free(shim);
    const opened = try local_path.open(alloc, shim, .{ .cloud = .refuse });
    if (opened == .found) {
        opened.found.deinit(alloc);
        return error.EditorProgramRefused;
    }
}

/// The link opener's `isSafeLinkText` set: no control, bidi or invisible
/// character, and valid UTF-8.
fn isPlainText(text: []const u8) bool {
    const view = std.unicode.Utf8View.init(text) catch return false;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| switch (cp) {
        0x00...0x1F, 0x7F...0x9F, 0x061C, 0x200B...0x200F, 0x202A...0x202E, 0x2066...0x2069, 0x2028...0x2029, 0x2060, 0xFEFF => return false,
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

/// For tests: a stand-in editor `name` in `dir`, a file that starts as a
/// Windows program does. Its full path, owned by `alloc`.
pub fn testProgram(alloc: Allocator, dir: std.Io.Dir, name: []const u8) ![:0]u8 {
    try dir.writeFile(std.testing.io, .{ .sub_path = name, .data = "MZ stand-in editor" });
    return dir.realPathFileAlloc(std.testing.io, name, alloc);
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
        .{ try std.fmt.allocPrint(alloc, "{s} {{path}}:{{line}}:{{col}}", .{zed}), &.{ zed, "{path}:{line}:{col}" } },
        .{ try std.fmt.allocPrint(alloc, "\"{s}\" -n{{line}} {{path}}", .{npp}), &.{ npp, "-n{line}", "{path}" } },
        // Quotes group and come off, `\"` is a quote, and other braces, `%`
        // and cmd's metacharacters are text.
        .{
            try std.fmt.allocPrint(alloc, "  \"{s}\"  --goto \"{{path}}\" \"a b\" a\\\"b %X% & {{x {{}} {{ }}  ", .{zed}),
            &.{ zed, "--goto", "{path}", "a b", "a\"b", "%X%", "&", "{x", "{}", "{", "}" },
        },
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
    try tmp.dir.createDirPath(std.testing.io, "folder.exe");
    _ = try testProgram(alloc, tmp.dir, "run.cmd");
    _ = try testProgram(alloc, tmp.dir, "shimmed.exe");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "shimmed.shim", .data = "path = C:\\x\\x.cmd\r\n" });
    _ = try testProgram(alloc, tmp.dir, "PwSh.EXE");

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
        .{ "\"{dir}\\PwSh.EXE\" {path}", error.EditorProgramRefused },
        .{ "\"{dir}\\shimmed.exe\" {path}", error.EditorProgramRefused },
        // Scripts, and files that are no Windows program.
        .{ "\"{dir}\\run.cmd\" {path}", error.EditorProgramNotExe },
        .{ "C:\\x\\run.ps1 {path}", error.EditorProgramNotExe },
        .{ "C:\\x\\.exe {path}", error.EditorProgramNotExe },
        .{ "\"{dir}\\script.exe\" {path}", error.EditorProgramNotExe },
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
        .{ " \t ", error.ValueRequired },
    }) |case| {
        const text = try std.mem.replaceOwned(u8, alloc, case[0], "{dir}", dir);
        var editor: EditorCommand = .{ .text = "kept", .argv = &.{} };
        std.testing.expectError(case[1], editor.parseCLI(alloc, text)) catch |err| {
            std.debug.print("editor-command = {s}\n", .{text});
            return err;
        };
        try std.testing.expectEqualStrings("kept", editor.text);
    }

    // The control: the same folder's stand-in editor is taken.
    var editor: EditorCommand = undefined;
    try editor.parseCLI(alloc, try std.fmt.allocPrint(alloc, "\"{s}\" {{path}}", .{editor_exe}));
    try std.testing.expectEqualStrings(editor_exe, editor.argv[0]);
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
    // the config reader takes off again.
    for ([_][]const u8{ text, try std.fmt.allocPrint(arena.allocator(), "\"{s}\" \"{{path}}\"", .{exe}) }) |value| {
        var parsed: EditorCommand = undefined;
        try parsed.parseCLI(arena.allocator(), value);
        var buf: std.Io.Writer.Allocating = .init(alloc);
        defer buf.deinit();
        try parsed.formatEntry(formatterpkg.entryFormatter("editor-command", &buf.writer));
        var written = std.mem.trimEnd(u8, buf.written()["editor-command = ".len..], "\n");
        if (written[0] == '"' and written[written.len - 1] == '"') written = written[1 .. written.len - 1];
        try std.testing.expectEqualStrings(value, written);
        try std.testing.expect((try parsed.clone(arena.allocator())).equal(parsed));
    }
}
