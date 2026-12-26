const std = @import("std");
const prefixed_path = @import("../apprt/win32_prefixed_path.zig");
const win32_sys = @import("../apprt/win32/sys.zig");
const win32_types = @import("../apprt/win32_types.zig");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const internal_os = @import("../os/main.zig");
const global = @import("../global.zig");
const win32 = @import("../os/windows.zig");
const windows_ext = @import("../os/windows_ext.zig");
const thread_role = @import("../sync/thread_role.zig");
const Command = @import("command.zig").Command;
const windows_shell_types = @import("windows_shell_types.zig");
const windows_ssh_hosts = @import("windows_ssh_hosts.zig");
pub const visual_studio = @import("windows_visual_studio.zig");
const log = std.log.scoped(.windows_shell);
const windows = std.os.windows;

const wsl_probe_timeout_ms: windows.DWORD = 1500;
const wsl_list_timeout_ms: windows.DWORD = 1500;
var wsl_probe_mutex: std.Io.Mutex = .init;
/// Whether WSL has answered a probe in this process.
var wsl_responsive = false;
var ssh_missing_mutex: std.Io.Mutex = .init;
var ssh_missing_logged = false;
const wsl_shell_integration_next_step =
    "Enable shell integration inside the selected WSL shell startup.";

pub const ProfileKind = windows_shell_types.ProfileKind;
pub const Utf8Console = windows_shell_types.Utf8Console;
pub const VisualStudioProfiles = visual_studio.Mode;

/// ANSI/OEM code pages where forcing 65001 would mojibake legacy programs.
/// 932 Shift-JIS, 936 GBK, 949 Unified Hangul Code, 950 Big5, 1361 Johab.
const legacy_cjk_code_pages = [_]u32{ 932, 936, 949, 950, 1361 };

pub fn shouldApplyUtf8Console(
    mode: Utf8Console,
    ansi_code_page: u32,
    oem_code_page: u32,
) bool {
    return switch (mode) {
        .never => false,
        .always => true,
        .auto => !isLegacyCjkCodePage(ansi_code_page) and
            !isLegacyCjkCodePage(oem_code_page),
    };
}

pub fn shouldApplyUtf8ConsoleForCurrentSystem(mode: Utf8Console) bool {
    if (comptime builtin.os.tag != .windows) return false;
    return shouldApplyUtf8Console(mode, windows_ext.GetACP(), windows_ext.GetOEMCP());
}

fn isLegacyCjkCodePage(code_page: u32) bool {
    for (legacy_cjk_code_pages) |legacy| {
        if (code_page == legacy) return true;
    }
    return false;
}

pub const ShellIntegrationSupport = enum {
    automatic,
    shell_managed,
    manual,
    unavailable,
};

pub const ShellIntegrationDiagnostic = struct {
    support: ShellIntegrationSupport,
    summary: []const u8,
    next_step: ?[]const u8 = null,
};

pub const Profile = struct {
    kind: ProfileKind,
    key: []const u8,
    label: []const u8,
    palette_title: ?[]const u8 = null,
    command: Command,
    /// Where a launch from the picker or the palette starts. Null is home,
    /// as for every detected profile. Set only for `.user` profiles.
    working_directory: ?WorkingDirectory = null,
    /// The command line `command` was split from and the profile's own
    /// environment entries. Set only for `.user` profiles.
    user: ?UserLaunch = null,
    /// Named by `profile-hidden`: left out of the picker, the palette, the
    /// jump list and the quick slots, but still found by key (restore,
    /// `default-profile`, `new_window_elevated:<key>`, a split's profile).
    /// `arrangeProfiles` puts hidden profiles after every shown one.
    hidden: bool = false,
    /// The first Visual Studio shell of its kind as discovery listed them
    /// (newest instance first): what `vs:newest:cmd` or `vs:newest:pwsh`
    /// names, wherever `profile-order` later moves it (`NewestVisualStudio`).
    newest_visual_studio: bool = false,
    /// Hidden by discovery itself, whatever `profile-hidden` says of it: an
    /// instance older than the newest under `visual-studio-profiles =
    /// newest`. Not the same as not being `newest_visual_studio`, which is
    /// per shell: an older instance can hold the newest prompt when the
    /// newer one has no `VsDevCmd.bat`. Settings cannot show such a profile.
    hidden_by_discovery: bool = false,

    /// Deep copy into `alloc`.
    pub fn clone(self: Profile, alloc: Allocator) Allocator.Error!Profile {
        const key = try alloc.dupe(u8, self.key);
        errdefer alloc.free(key);
        const label = try alloc.dupe(u8, self.label);
        errdefer alloc.free(label);
        const palette_title = if (self.palette_title) |value| try alloc.dupe(u8, value) else null;
        errdefer if (palette_title) |value| alloc.free(value);
        var command = try self.command.clone(alloc);
        errdefer command.deinit(alloc);
        const working_directory: ?WorkingDirectory = if (self.working_directory) |dir| switch (dir) {
            .path => |path| .{ .path = try alloc.dupeSentinel(u8, path, 0) },
            .home, .inherit => dir,
        } else null;
        errdefer if (working_directory) |dir| switch (dir) {
            .path => |path| alloc.free(path),
            .home, .inherit => {},
        };
        return .{
            .kind = self.kind,
            .key = key,
            .label = label,
            .palette_title = palette_title,
            .command = command,
            .working_directory = working_directory,
            .user = if (self.user) |user| try user.clone(alloc) else null,
            .hidden = self.hidden,
            .newest_visual_studio = self.newest_visual_studio,
            .hidden_by_discovery = self.hidden_by_discovery,
        };
    }

    pub fn deinit(self: *Profile, alloc: Allocator) void {
        alloc.free(self.key);
        alloc.free(self.label);
        if (self.palette_title) |value| alloc.free(value);
        self.command.deinit(alloc);
        if (self.working_directory) |dir| switch (dir) {
            .path => |path| alloc.free(path),
            .home, .inherit => {},
        };
        if (self.user) |*user| user.deinit(alloc);
    }
};

/// Whether two profile keys, as noctty stores them (a pane's launch key, a
/// quick slot's), name one profile: an `ssh:` key exactly, its prefix
/// included (OpenSSH aliases are case-sensitive), any other key in any
/// case. A reference a user writes (`default-profile`, `profile-order`) is
/// read by `resolveProfileReference` and `referenceProfileIndex` instead,
/// which also take the `ssh:` prefix in any case.
pub fn storedProfileKeyEquals(a: []const u8, b: []const u8) bool {
    if (std.ascii.startsWithIgnoreCase(a, "ssh:") or std.ascii.startsWithIgnoreCase(b, "ssh:")) {
        return std.mem.eql(u8, a, b);
    }
    return std.ascii.eqlIgnoreCase(a, b);
}

/// Whether `key` is `profile`'s key, by `storedProfileKeyEquals`; an SSH
/// profile's key only exactly.
pub fn profileKeyEquals(profile: Profile, key: []const u8) bool {
    if (profile.kind == .ssh) return std.mem.eql(u8, profile.key, key);
    return storedProfileKeyEquals(profile.key, key);
}

/// The alias an SSH profile connects to (its key after `ssh:`), or null for
/// another kind of profile or an empty alias.
pub fn sshProfileAlias(profile: *const Profile) ?[]const u8 {
    if (profile.kind != .ssh or !std.mem.startsWith(u8, profile.key, "ssh:")) return null;
    const alias = profile.key["ssh:".len..];
    return if (alias.len > 0) alias else null;
}

/// One environment variable a user profile sets (`profile-env`), its value
/// with `%NAME%` already expanded.
pub const EnvEntry = struct {
    key: [:0]const u8,
    value: [:0]const u8,
};

/// `profile-working-directory`, resolved: `inherit` keeps the ordinary
/// new-tab rules, a path is used as given.
pub const WorkingDirectory = union(enum) {
    home,
    inherit,
    path: [:0]const u8,
};

/// What a user profile adds to a launch besides its argv. A surface keeps a
/// copy, so the tabs and splits that inherit its launch get the same.
pub const UserLaunch = struct {
    /// The expanded command line. Exec passes it to CreateProcess unchanged
    /// when the argv it is about to run is exactly this line's split
    /// (`verbatimCommandLine`).
    command_line: [:0]const u8,
    env: []const EnvEntry = &.{},

    pub fn clone(self: UserLaunch, alloc: Allocator) Allocator.Error!UserLaunch {
        const line = try alloc.dupeSentinel(u8, self.command_line, 0);
        errdefer alloc.free(line);
        const env = try alloc.alloc(EnvEntry, self.env.len);
        var copied: usize = 0;
        errdefer {
            for (env[0..copied]) |entry| {
                alloc.free(entry.key);
                alloc.free(entry.value);
            }
            alloc.free(env);
        }
        for (self.env, env) |src, *dst| {
            const key = try alloc.dupeSentinel(u8, src.key, 0);
            errdefer alloc.free(key);
            dst.* = .{ .key = key, .value = try alloc.dupeSentinel(u8, src.value, 0) };
            copied += 1;
        }
        return .{ .command_line = line, .env = env };
    }

    pub fn deinit(self: *UserLaunch, alloc: Allocator) void {
        alloc.free(self.command_line);
        for (self.env) |entry| {
            alloc.free(entry.key);
            alloc.free(entry.value);
        }
        alloc.free(self.env);
        self.* = undefined;
    }
};

/// Put `entries` over `env` (an `env` map), each replacing a variable of the
/// same name in any case, as Windows compares names: a profile `PATH`
/// replaces a global `Path`. An empty value only removes, as `env = KEY=`
/// does. `alloc` is the arena `env` lives in.
pub fn layerEnv(alloc: Allocator, env: anytype, entries: []const EnvEntry) Allocator.Error!void {
    for (entries) |entry| {
        var index: usize = 0;
        while (index < env.map.count()) {
            if (std.ascii.eqlIgnoreCase(env.map.keys()[index], entry.key)) {
                env.map.orderedRemoveAt(index);
            } else index += 1;
        }
        if (entry.value.len == 0) continue;
        try env.map.put(alloc, try alloc.dupeSentinel(u8, entry.key, 0), try alloc.dupeSentinel(u8, entry.value, 0));
    }
}

/// The user profiles a config defines, as written (nothing expanded or
/// split yet), copied out of the config so a discovery on another thread
/// owns what it reads. The loader has already refused every line it
/// reports, so each definition has a valid id and a command; removed
/// profiles (`profile-command = <id>:`) are left out with their fields.
pub const UserProfiles = struct {
    arena: std.heap.ArenaAllocator,
    definitions: []const Definition = &.{},
    /// `profile-order` and `profile-hidden`: references (a user profile id,
    /// `user:<id>`, a detected key or a `NOCTTY_WIN32_PROFILE_ORDER` alias)
    /// that `arrangeProfiles` applies to the whole list.
    order: []const []const u8 = &.{},
    hidden: []const []const u8 = &.{},
    /// `visual-studio-profiles`.
    visual_studio: VisualStudioProfiles = .newest,

    pub const Definition = struct {
        id: []const u8,
        name: ?[]const u8 = null,
        command: []const u8,
        working_directory: ?[]const u8 = null,
        env: []const EnvEntry = &.{},
        /// The config's `env` entries, in order: `%NAME%` reads them before
        /// noctty's own environment (`expandProfileText`), so a value sees
        /// the environment the shell would get without this profile.
        global_env: []const EnvEntry = &.{},
    };

    pub fn init(gpa: Allocator, config: anytype) Allocator.Error!UserProfiles {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const alloc = arena.allocator();
        const global_env = try copyEnvEntries(alloc, config.env);
        const commands = config.@"profile-command".entries.items;
        var definitions: std.ArrayList(Definition) = try .initCapacity(alloc, commands.len);
        for (commands) |entry| {
            if (entry.removed) continue;
            definitions.appendAssumeCapacity(.{
                .id = try alloc.dupe(u8, entry.id),
                .name = if (config.@"profile-name".get(entry.id)) |name| try alloc.dupe(u8, name) else null,
                .command = try alloc.dupe(u8, entry.value),
                .working_directory = if (config.@"profile-working-directory".get(entry.id)) |dir|
                    try alloc.dupe(u8, dir)
                else
                    null,
                .env = if (config.@"profile-env".get(entry.id)) |map| try copyEnvEntries(alloc, map) else &.{},
                .global_env = global_env,
            });
        }
        // Allocate everything before `arena` is copied into the result: a
        // node the copy creates after that is known only to this local and
        // would never be freed.
        const order = try copyStrings(alloc, config.@"profile-order".list.items);
        const hidden = try copyStrings(alloc, config.@"profile-hidden".list.items);
        return .{
            .arena = arena,
            .definitions = definitions.items,
            .order = order,
            .hidden = hidden,
            .visual_studio = config.@"visual-studio-profiles",
        };
    }

    /// The entries of an `env`-style map, in order.
    fn copyEnvEntries(alloc: Allocator, map: anytype) Allocator.Error![]const EnvEntry {
        const out = try alloc.alloc(EnvEntry, map.count());
        var it = map.iterator();
        var i: usize = 0;
        while (it.next()) |kv| : (i += 1) {
            out[i] = .{
                .key = try alloc.dupeSentinel(u8, kv.key_ptr.*, 0),
                .value = try alloc.dupeSentinel(u8, kv.value_ptr.*, 0),
            };
        }
        return out;
    }

    fn copyStrings(alloc: Allocator, values: []const [:0]const u8) Allocator.Error![]const []const u8 {
        const out = try alloc.alloc([]const u8, values.len);
        for (values, out) |value, *dst| dst.* = try alloc.dupe(u8, value);
        return out;
    }

    pub fn deinit(self: *UserProfiles) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

/// One variable of the live environment, as 0.15's `getEnvVarOwned` read it
/// on Windows: that entry alone, as WTF-8. `Environ.getAlloc` copies the whole
/// block into a map for each lookup, which an arena (profile discovery's)
/// keeps until it is freed.
fn envVarOwned(alloc: Allocator, name: []const u8) error{ OutOfMemory, EnvironmentVariableMissing, InvalidWtf8 }![]u8 {
    if (comptime builtin.os.tag != .windows) return global.environ().getAlloc(alloc, name);
    const name_w = try std.unicode.wtf8ToWtf16LeAllocZ(alloc, name);
    defer alloc.free(name_w);
    const value = global.environ().getWindows(name_w) orelse return error.EnvironmentVariableMissing;
    return std.unicode.wtf16LeToWtf8Alloc(alloc, value);
}

/// noctty's own environment, read by name for `%NAME%` in a user profile
/// (`expandProfileText`). The seam `appendUserProfiles` takes; tests pass a
/// table of their own.
pub const ProcessEnvironment = struct {
    /// The value of `name` (compared without case, as Windows does), or null
    /// when it is not set.
    pub fn get(_: ProcessEnvironment, alloc: Allocator, name: []const u8) Allocator.Error!?[]u8 {
        return envVarOwned(alloc, name) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.EnvironmentVariableMissing, error.InvalidWtf8 => null,
        };
    }
};

/// `%NAME%` in `text` replaced by the value the shell would get without the
/// profile: the last `global_env` entry of that name (compared without case;
/// its value as written, since `env` values are not expanded), else
/// `process`'s, else nothing, in which case the text stays as written. One
/// pass, as `ExpandEnvironmentStringsW` scans (the test "user profile
/// expansion matches ExpandEnvironmentStringsW" holds it to that): text from a
/// `%` to the next `%` is a name, and an unset name stays as written, its
/// closing `%` free to open the next name. An empty name (`%%`) is never set.
pub fn expandProfileText(
    alloc: Allocator,
    text: []const u8,
    global_env: []const EnvEntry,
    process: anytype,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < text.len) {
        const start = std.mem.indexOfScalarPos(u8, text, i, '%') orelse {
            try out.appendSlice(alloc, text[i..]);
            break;
        };
        try out.appendSlice(alloc, text[i..start]);
        const end = std.mem.indexOfScalarPos(u8, text, start + 1, '%') orelse {
            try out.appendSlice(alloc, text[start..]);
            break;
        };
        const name = text[start + 1 .. end];
        if (try profileVariable(alloc, name, global_env, process)) |value| {
            defer alloc.free(value);
            try out.appendSlice(alloc, value);
            i = end + 1;
        } else {
            // The closing `%` of a name that is not set may open the next
            // one: `%UNSET%PATH%` keeps `%UNSET` and expands `%PATH%`.
            try out.appendSlice(alloc, text[start..end]);
            i = end;
        }
    }
    return try out.toOwnedSlice(alloc);
}

fn profileVariable(alloc: Allocator, name: []const u8, global_env: []const EnvEntry, process: anytype) !?[]u8 {
    if (name.len == 0) return null;
    var index = global_env.len;
    while (index > 0) {
        index -= 1;
        const entry = global_env[index];
        if (std.ascii.eqlIgnoreCase(entry.key, name)) return try alloc.dupe(u8, entry.value);
    }
    return try process.get(alloc, name);
}

/// `ExpandEnvironmentStringsW` on noctty's own environment, which
/// `expandProfileText` must match when no `env` entry is involved.
fn expandEnvironmentStrings(alloc: Allocator, text: []const u8) ![]u8 {
    const source = try std.unicode.wtf8ToWtf16LeAllocZ(alloc, text);
    defer alloc.free(source);
    var capacity: usize = source.len + 1;
    while (true) {
        const buffer = try alloc.alloc(u16, capacity);
        defer alloc.free(buffer);
        const needed = ExpandEnvironment.ExpandEnvironmentStringsW(
            source.ptr,
            buffer.ptr,
            std.math.cast(windows.DWORD, capacity) orelse return error.NameTooLong,
        );
        if (needed == 0) return error.InvalidArgument;
        if (needed <= capacity) {
            // `needed` counts the terminator.
            return try std.unicode.wtf16LeToWtf8Alloc(alloc, buffer[0 .. needed - 1]);
        }
        capacity = needed;
    }
}

const ExpandEnvironment = struct {
    extern "kernel32" fn ExpandEnvironmentStringsW(
        lpSrc: [*:0]const u16,
        lpDst: ?[*]u16,
        nSize: windows.DWORD,
    ) callconv(.winapi) windows.DWORD;
};
/// Split a Windows command line into argv with the rules CreateProcess's
/// callee (the MSVC runtime, `CommandLineToArgvW`) applies, so the argv
/// noctty inspects is the argv the program will see.
pub fn splitWindowsCommandLine(alloc: Allocator, line: []const u8) ![][:0]const u8 {
    const wide = try std.unicode.wtf8ToWtf16LeAllocZ(alloc, line);
    defer alloc.free(wide);
    var it = try std.process.Args.Iterator.Windows.init(alloc, wide);
    defer it.deinit();
    var argv: std.ArrayList([:0]const u8) = .empty;
    errdefer {
        for (argv.items) |arg| alloc.free(arg);
        argv.deinit(alloc);
    }
    while (it.next()) |arg| {
        const copy = try alloc.dupeSentinel(u8, arg, 0);
        argv.append(alloc, copy) catch |err| {
            alloc.free(copy);
            return err;
        };
    }
    return try argv.toOwnedSlice(alloc);
}

/// The command line a launch hands CreateProcess unchanged: `line` when the
/// argv about to run is exactly its split, or when it is that argv's
/// `cmdKeepOpenLine`; else null and the argv is quoted as usual. Shell
/// integration, the WSL directory rewrite, the cmd UTF-8 preamble and
/// `initial-command` all change the argv, so a line that no longer describes
/// it is never used.
pub fn verbatimCommandLine(
    alloc: Allocator,
    line: ?[]const u8,
    argv: []const [:0]const u8,
    windows_cmd_shell: bool,
) Allocator.Error!?[]const u8 {
    const value = line orelse return null;
    if (windows_cmd_shell) return null;
    if (try splitsTo(alloc, value, argv)) return value;
    const own = (try cmdKeepOpenLine(alloc, argv)) orelse return null;
    defer alloc.free(own);
    return if (std.mem.eql(u8, own, value)) value else null;
}

fn splitsTo(alloc: Allocator, line: []const u8, argv: []const [:0]const u8) Allocator.Error!bool {
    const split = splitWindowsCommandLine(alloc, line) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    defer {
        for (split) |arg| alloc.free(arg);
        alloc.free(split);
    }
    if (split.len != argv.len) return false;
    for (split, argv) |a, b| {
        if (!std.mem.eql(u8, a, b)) return false;
    }
    return true;
}

/// cmd's own line for `<cmd> /k <program> <arguments>`: the text after `/k`
/// in one more pair of quotes, `<cmd> /k ""<program>" <arguments>"`. cmd
/// takes the first and the last quote off that text and runs the rest, so
/// the program path stays quoted whatever it holds. Measured with cmd.exe:
/// quoted as usual, or as `/k "<program>" ...` (Windows Terminal's line), a
/// path with `&` or `^`, or one with no space and `(`, `;`, `,` or `=`, runs
/// something else or nothing; this form ran every one. A defined `%NAME%` in
/// the path is still expanded. Null unless argv has that shape: a program
/// with no `"`, and arguments with nothing cmd reads specially.
pub fn cmdKeepOpenLine(alloc: Allocator, argv: []const []const u8) Allocator.Error!?[:0]u8 {
    if (argv.len < 3 or !std.ascii.eqlIgnoreCase(argv[1], "/k")) return null;
    for (argv[0..3]) |arg| {
        if (arg.len == 0 or std.mem.indexOfScalar(u8, arg, '"') != null) return null;
    }
    for (argv[3..]) |arg| {
        if (arg.len == 0 or std.mem.indexOfAny(u8, arg, " \t\r\n\"&|<>^%()") != null) return null;
    }
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const writer = &out.writer;
    const quote = if (std.mem.indexOfAny(u8, argv[0], " \t") != null) "\"" else "";
    writer.print("{s}{s}{s} {s} \"\"{s}\"", .{ quote, argv[0], quote, argv[1], argv[2] }) catch return error.OutOfMemory;
    for (argv[3..]) |arg| writer.print(" {s}", .{arg}) catch return error.OutOfMemory;
    writer.writeByte('"') catch return error.OutOfMemory;
    return try out.toOwnedSliceSentinel(0);
}

/// Add the user profiles after the detected local shells (and before the SSH
/// hosts, which the callers append next), in definition order. Takes
/// ownership of `shell_profiles`, also on error. A definition whose line does
/// not split into a program is skipped with a warning that names its id.
/// With no definitions this returns `shell_profiles` itself.
pub fn appendUserProfiles(
    alloc: Allocator,
    shell_profiles: []Profile,
    definitions: []const UserProfiles.Definition,
    expander: anytype,
) ![]Profile {
    if (definitions.len == 0) return shell_profiles;
    var profiles: std.ArrayList(Profile) = .empty;
    profiles.ensureTotalCapacity(alloc, shell_profiles.len + definitions.len) catch |err| {
        deinitProfiles(alloc, shell_profiles);
        return err;
    };
    profiles.appendSliceAssumeCapacity(shell_profiles);
    alloc.free(shell_profiles);
    errdefer deinitProfileList(alloc, &profiles);

    for (definitions) |definition| {
        const profile = userProfile(alloc, definition, expander) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                log.warn("user profile skipped id={s} err={}", .{ definition.id, err });
                continue;
            },
        };
        profiles.appendAssumeCapacity(profile);
    }
    return try profiles.toOwnedSlice(alloc);
}

fn userProfile(alloc: Allocator, definition: UserProfiles.Definition, expander: anytype) !Profile {
    const expanded = try expandProfileText(alloc, definition.command, definition.global_env, expander);
    defer alloc.free(expanded);
    const line = std.mem.trim(u8, expanded, &std.ascii.whitespace);
    const argv = try splitWindowsCommandLine(alloc, line);
    var command: Command = .{ .direct = argv };
    errdefer command.deinit(alloc);
    if (argv.len == 0 or argv[0].len == 0) return error.NoProgram;

    const key = try std.ascii.allocLowerString(alloc, definition.id);
    defer alloc.free(key);
    const owned_key = try std.fmt.allocPrint(alloc, "user:{s}", .{key});
    errdefer alloc.free(owned_key);
    const label = try alloc.dupe(u8, definition.name orelse definition.id);
    errdefer alloc.free(label);
    const working_directory = if (definition.working_directory) |raw|
        try userWorkingDirectory(alloc, raw, definition.global_env, expander)
    else
        null;
    errdefer if (working_directory) |dir| switch (dir) {
        .path => |path| alloc.free(path),
        .home, .inherit => {},
    };

    const env = try alloc.alloc(EnvEntry, definition.env.len);
    var filled: usize = 0;
    errdefer {
        for (env[0..filled]) |entry| {
            alloc.free(entry.key);
            alloc.free(entry.value);
        }
        alloc.free(env);
    }
    for (definition.env, env) |src, *dst| {
        const value = try expandProfileText(alloc, src.value, definition.global_env, expander);
        defer alloc.free(value);
        const owned_value = try alloc.dupeSentinel(u8, value, 0);
        errdefer alloc.free(owned_value);
        dst.* = .{ .key = try alloc.dupeSentinel(u8, src.key, 0), .value = owned_value };
        filled += 1;
    }

    return .{
        .kind = .user,
        .key = owned_key,
        .label = label,
        .command = command,
        .working_directory = working_directory,
        .user = .{ .command_line = try alloc.dupeSentinel(u8, line, 0), .env = env },
    };
}

/// `profile-working-directory` with the grammar of `working-directory`:
/// `home`, `inherit`, or a path, optionally quoted, after `%NAME%` expansion;
/// a leading `~/` or `~\` is the home directory.
fn userWorkingDirectory(
    alloc: Allocator,
    raw: []const u8,
    global_env: []const EnvEntry,
    expander: anytype,
) !WorkingDirectory {
    const expanded = try expandProfileText(alloc, raw, global_env, expander);
    defer alloc.free(expanded);
    var value = std.mem.trim(u8, expanded, &std.ascii.whitespace);
    if (value.len >= 2 and value[0] == '"' and value[value.len - 1] == '"') value = value[1 .. value.len - 1];
    if (std.mem.eql(u8, value, "home")) return .home;
    if (std.mem.eql(u8, value, "inherit")) return .inherit;
    if (value.len >= 2 and value[0] == '~' and (value[1] == '/' or value[1] == '\\')) {
        var environ_map = try global.environ().createMap(alloc);
        defer environ_map.deinit();
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        if (internal_os.home(global.io(), &environ_map, &buf) catch null) |home| {
            return .{ .path = try std.fmt.allocPrintSentinel(alloc, "{s}\\{s}", .{
                std.mem.trimEnd(u8, home, "\\/"),
                value[2..],
            }, 0) };
        }
    }
    return .{ .path = try alloc.dupeSentinel(u8, value, 0) };
}

/// noctty's environment for tests, a fixed table: the seam
/// `appendUserProfiles` takes. Names compare without case, as Windows
/// compares them.
const TestEnvironment = struct {
    vars: []const [2][]const u8 = &.{},

    pub fn get(self: TestEnvironment, alloc: Allocator, name: []const u8) Allocator.Error!?[]u8 {
        for (self.vars) |pair| {
            if (std.ascii.eqlIgnoreCase(pair[0], name)) return try alloc.dupe(u8, pair[1]);
        }
        return null;
    }
};

const test_vs18_cmd_line =
    \\cmd.exe /k "C:\Program Files\Microsoft Visual Studio\18\Community\Common7\Tools\VsDevCmd.bat" -startdir=none -arch=x64 -host_arch=x64
;
/// Windows Terminal's Developer PowerShell line (`VsDevShellGenerator`),
/// with its `"""` quoting; the split below is the one measured for the
/// design in `_scratch-profiles-judge/rt-judge.log`.
const test_vs18_wt_devshell_line =
    \\pwsh.exe -NoExit -Command "&{Import-Module """C:\Program Files\Microsoft Visual Studio\18\Community\Common7\Tools\Microsoft.VisualStudio.DevShell.dll"""; Enter-VsDevShell 6bb7cfd9 -SkipAutomaticLocation -DevCmdArguments """-arch=x64 -host_arch=x64"""}"
;

fn testFreeArgv(alloc: Allocator, argv: []const [:0]const u8) void {
    for (argv) |arg| alloc.free(arg);
    alloc.free(argv);
}

test "user profile command lines split with the Windows rules, unlike direct:" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const devcmd = try splitWindowsCommandLine(alloc, test_vs18_cmd_line);
    defer testFreeArgv(alloc, devcmd);
    const want_devcmd = [_][]const u8{
        "cmd.exe",
        "/k",
        "C:\\Program Files\\Microsoft Visual Studio\\18\\Community\\Common7\\Tools\\VsDevCmd.bat",
        "-startdir=none",
        "-arch=x64",
        "-host_arch=x64",
    };
    try testing.expectEqual(want_devcmd.len, devcmd.len);
    for (want_devcmd, devcmd) |want, got| try testing.expectEqualStrings(want, got);

    const devshell = try splitWindowsCommandLine(alloc, test_vs18_wt_devshell_line);
    defer testFreeArgv(alloc, devshell);
    const want_devshell = [_][]const u8{
        "pwsh.exe",
        "-NoExit",
        "-Command",
        "&{Import-Module \"C:\\Program",
        "Files\\Microsoft",
        "Visual",
        "Studio\\18\\Community\\Common7\\Tools\\Microsoft.VisualStudio.DevShell.dll\"; Enter-VsDevShell 6bb7cfd9 -SkipAutomaticLocation -DevCmdArguments \"-arch=x64",
        "-host_arch=x64\"}",
    };
    try testing.expectEqual(want_devshell.len, devshell.len);
    for (want_devshell, devshell) |want, got| try testing.expectEqualStrings(want, got);

    // `command = direct:` splits with the general rules, which drop the inner
    // quotes PowerShell needs to see the module path as one string.
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    var direct: Command = undefined;
    try direct.parseCLI(arena.allocator(), "direct:" ++ test_vs18_wt_devshell_line);
    try testing.expectEqual(@as(usize, 8), direct.direct.len);
    try testing.expectEqualStrings("&{Import-Module C:\\Program", direct.direct[3]);
    try testing.expect(!std.mem.eql(u8, direct.direct[3], devshell[3]));
}

test "verbatimCommandLine keeps a line only while it still describes the argv" {
    const testing = std.testing;
    const alloc = testing.allocator;

    // cmd.exe reads its raw command line, so these must reach it as written:
    // quoted again from argv, the first loses cmd's outer-quote idiom and the
    // second unquotes the `&` (measured for the design).
    for ([_][]const u8{
        "cmd.exe /k \"\"C:\\Tools Dir\\init.cmd\" \"some arg\"\"",
        "cmd.exe /k echo \"a&b\"",
        test_vs18_cmd_line,
    }) |line| {
        const argv = try splitWindowsCommandLine(alloc, line);
        defer testFreeArgv(alloc, argv);
        const chosen = (try verbatimCommandLine(alloc, line, argv, false)).?;
        try testing.expectEqualStrings(line, chosen);
        // The cmd /C trampoline writes its own tail; a line never replaces it.
        try testing.expect((try verbatimCommandLine(alloc, line, argv, true)) == null);
    }
    try testing.expect((try verbatimCommandLine(alloc, null, &.{"cmd.exe"}, false)) == null);

    // The WSL `--cd` rewrite changes the argv, so the line no longer applies
    // and the launch quotes the rewritten argv.
    const wsl_line = "wsl.exe -d Ubuntu";
    const wsl_argv = try splitWindowsCommandLine(alloc, wsl_line);
    defer testFreeArgv(alloc, wsl_argv);
    const wsl = try prepareCommandWithLookup(alloc, .{ .direct = wsl_argv }, "D:\\work", false, false, struct {
        fn lookup(a: Allocator, exe: []const u8) !?[]u8 {
            if (std.mem.eql(u8, exe, "wsl.exe")) return try a.dupe(u8, "C:\\Windows\\System32\\wsl.exe");
            return null;
        }
    }.lookup);
    defer wsl.deinit(alloc);
    try testing.expect(wsl.direct.len != wsl_argv.len);
    try testing.expect((try verbatimCommandLine(alloc, wsl_line, wsl.direct, false)) == null);

    // `initial-command` (or anything else) running another argv.
    try testing.expect((try verbatimCommandLine(alloc, wsl_line, &.{ "wsl.exe", "-d", "Debian" }, false)) == null);
}

test "user profiles expand %NAME% in the command, the directory and env values" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const env = TestEnvironment{ .vars = &.{
        .{ "TOOLS", "C:\\T dir" },
        .{ "work", "D:\\w" },
        .{ "PATH", "C:\\Windows" },
    } };
    const definitions = [_]UserProfiles.Definition{.{
        .id = "Tool",
        .command = "  \"%TOOLS%\\x.exe\" --flag %NOCTTY_UNDEFINED% 100%  ",
        .working_directory = "\"%WORK%\\src\"",
        .env = &.{
            .{ .key = "PATH", .value = "%TOOLS%;%PATH%" },
            .{ .key = "LITERAL", .value = "%nope%" },
        },
    }};
    const profiles = try appendUserProfiles(alloc, try alloc.alloc(Profile, 0), &definitions, env);
    defer deinitProfiles(alloc, profiles);
    try testing.expectEqual(@as(usize, 1), profiles.len);
    const profile = profiles[0];
    try testing.expectEqual(ProfileKind.user, profile.kind);
    try testing.expectEqualStrings("\"C:\\T dir\\x.exe\" --flag %NOCTTY_UNDEFINED% 100%", profile.user.?.command_line);
    try testing.expectEqualStrings("C:\\T dir\\x.exe", profile.command.direct[0]);
    try testing.expectEqualStrings("%NOCTTY_UNDEFINED%", profile.command.direct[2]);
    try testing.expectEqualStrings("D:\\w\\src", profile.working_directory.?.path);
    try testing.expectEqualStrings("PATH", profile.user.?.env[0].key);
    try testing.expectEqualStrings("C:\\T dir;C:\\Windows", profile.user.?.env[0].value);
    try testing.expectEqualStrings("%nope%", profile.user.?.env[1].value);
}

test "user profile %NAME% reads env lines before noctty's environment" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const process = TestEnvironment{ .vars = &.{
        .{ "PATH", "C:\\Windows" },
        .{ "USERPROFILE", "C:\\Users\\me" },
        .{ "MODE", "process" },
    } };
    // `env = Path=C:\team` and `env = PATH=C:\later` (Windows sees the
    // later one), plus a variable only noctty's environment has.
    const global_env = [_]EnvEntry{
        .{ .key = "Path", .value = "C:\\team" },
        .{ .key = "OTHER", .value = "%USERPROFILE%" },
        .{ .key = "PATH", .value = "C:\\later" },
    };
    const definitions = [_]UserProfiles.Definition{.{
        .id = "py",
        .command = "%USERPROFILE%\\py.exe %OTHER% %UNSET% %MODE%",
        .working_directory = "%path%\\src",
        .env = &.{
            .{ .key = "PATH", .value = "C:\\py;%PATH%" },
            .{ .key = "MODE", .value = "profile" },
            // The profile's own variable is not visible to its values.
            .{ .key = "SEEN", .value = "%MODE%" },
        },
        .global_env = &global_env,
    }};
    const profiles = try appendUserProfiles(alloc, try alloc.alloc(Profile, 0), &definitions, process);
    defer deinitProfiles(alloc, profiles);
    const user = profiles[0].user.?;
    // `env` values are literal: `%USERPROFILE%` in one stays as written.
    try testing.expectEqualStrings("C:\\Users\\me\\py.exe %USERPROFILE% %UNSET% process", user.command_line);
    try testing.expectEqualStrings("C:\\later\\src", profiles[0].working_directory.?.path);
    try testing.expectEqualStrings("C:\\py;C:\\later", user.env[0].value);
    try testing.expectEqualStrings("process", user.env[2].value);

    // From a config: the global `env` lines reach every definition.
    const Config = @import("Config.zig");
    var cfg = try Config.default(alloc);
    defer cfg.deinit();
    const arena = cfg._arena.?.allocator();
    try cfg.env.parseCLI(arena, "Path=C:\\team");
    try cfg.@"profile-command".parseCLI(arena, "a: a.exe %PATH%");
    try cfg.@"profile-command".parseCLI(arena, "b: b.exe");
    try cfg.@"profile-env".parseCLI(arena, "b: PATH=C:\\py;%PATH%");
    try cfg.finalize();
    var from_config = try UserProfiles.init(alloc, &cfg);
    defer from_config.deinit();
    const listed = try appendUserProfiles(alloc, try alloc.alloc(Profile, 0), from_config.definitions, process);
    defer deinitProfiles(alloc, listed);
    try testing.expectEqualStrings("a.exe C:\\team", listed[0].user.?.command_line);
    try testing.expectEqualStrings("C:\\py;C:\\team", listed[1].user.?.env[0].value);
}

test "user profile expansion matches ExpandEnvironmentStringsW" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    const alloc = testing.allocator;
    // Names this process has (`SystemRoot`, `windir`) and does not have, in
    // every arrangement of `%` the scanner has to agree on.
    const unset = "NOCTTY_TEST_SURELY_UNDEFINED_8C1F";
    const cases = [_][]const u8{
        "",
        "plain",
        "%SystemRoot%\\x",
        "%systemroot%",
        "%SYSTEMROOT%%windir%",
        "%%",
        "%%%",
        "100%",
        "%",
        "a%b",
        "%" ++ unset ++ "%",
        "%" ++ unset ++ "%SystemRoot%",
        "%" ++ unset ++ "%SystemRoot%x%",
        "%A%SystemRoot%",
        "x%" ++ unset ++ "%%windir%%",
        "%SystemRoot",
        "%SystemRoot%%",
        "%%SystemRoot%%",
        "% SystemRoot%",
        "\"%SystemRoot%\\a b\\\" %%x",
    };
    for (cases) |text| {
        const want = try expandEnvironmentStrings(alloc, text);
        defer alloc.free(want);
        const got = try expandProfileText(alloc, text, &.{}, ProcessEnvironment{});
        defer alloc.free(got);
        testing.expectEqualStrings(want, got) catch |err| {
            std.debug.print("text: {s}\n", .{text});
            return err;
        };
    }
}

test "user profile working directories take the working-directory values" {
    const testing = std.testing;
    const alloc = testing.allocator;
    for ([_]struct { raw: []const u8, want: std.meta.Tag(WorkingDirectory) }{
        .{ .raw = "home", .want = .home },
        .{ .raw = " inherit ", .want = .inherit },
        .{ .raw = "\"home\"", .want = .home },
        .{ .raw = "C:\\src", .want = .path },
    }) |case| {
        const dir = try userWorkingDirectory(alloc, case.raw, &.{}, TestEnvironment{});
        defer if (dir == .path) alloc.free(dir.path);
        try testing.expectEqual(case.want, std.meta.activeTag(dir));
    }
    if (builtin.os.tag == .windows) {
        var environ_map = try testing.environ.createMap(alloc);
        defer environ_map.deinit();
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        if (try internal_os.home(testing.io, &environ_map, &buf)) |home| {
            const dir = try userWorkingDirectory(alloc, "~/src", &.{}, TestEnvironment{});
            defer alloc.free(dir.path);
            try testing.expect(std.mem.startsWith(u8, dir.path, std.mem.trimEnd(u8, home, "\\/")));
            try testing.expect(std.mem.endsWith(u8, dir.path, "\\src"));
        }
    }
}

test "user profiles list after the local shells and before SSH, keyed by lowercased id" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const Config = @import("Config.zig");

    var cfg = try Config.default(alloc);
    defer cfg.deinit();
    const arena = cfg._arena.?.allocator();
    try cfg.@"profile-name".parseCLI(arena, "vs18-cmd: Developer Command Prompt for VS 18");
    try cfg.@"profile-command".parseCLI(arena, "vs18-cmd: " ++ test_vs18_cmd_line);
    try cfg.@"profile-name".parseCLI(arena, "vs18-ps: Developer PowerShell for VS 18");
    try cfg.@"profile-command".parseCLI(arena, "vs18-ps: " ++ test_vs18_wt_devshell_line);
    try cfg.@"profile-command".parseCLI(arena, "Py312: cmd.exe");
    try cfg.@"profile-env".parseCLI(arena, "py312: A=1");
    try cfg.finalize();
    try testing.expect(cfg._diagnostics.empty());

    var user = try UserProfiles.init(alloc, &cfg);
    defer user.deinit();
    try testing.expectEqual(@as(usize, 3), user.definitions.len);

    const lookup = struct {
        fn lookup(a: Allocator, exe: []const u8) !?[]u8 {
            if (std.mem.eql(u8, exe, "pwsh.exe")) return try a.dupe(u8, "C:\\Program Files\\PowerShell\\7\\pwsh.exe");
            if (std.mem.eql(u8, exe, "cmd.exe")) return try a.dupe(u8, "C:\\Windows\\System32\\cmd.exe");
            return null;
        }
    }.lookup;
    const probe = struct {
        fn probe(_: Allocator, _: []const u8) !bool {
            return true;
        }
    }.probe;
    const list = struct {
        fn list(a: Allocator, _: []const u8) ![][]u8 {
            return try a.alloc([]u8, 0);
        }
    }.list;
    const hosts = [_]windows_ssh_hosts.Host{.{ .alias = "prod" }};

    // The same stages, in the same order, as `listProfiles`.
    const shell = try listProfilesWithLookupAndProbeAndWslListAndOrder(alloc, lookup, probe, list, null, null);
    const local = try appendUserProfiles(alloc, shell, user.definitions, TestEnvironment{});
    const profiles = try appendSshProfiles(alloc, local, &hosts, "C:\\Windows\\System32\\OpenSSH\\ssh.exe");
    defer deinitProfiles(alloc, profiles);

    const want = [_]struct { key: []const u8, label: []const u8, kind: ProfileKind }{
        .{ .key = "pwsh.exe", .label = "PowerShell", .kind = .pwsh },
        .{ .key = "cmd.exe", .label = "Command Prompt", .kind = .cmd },
        .{ .key = "user:vs18-cmd", .label = "Developer Command Prompt for VS 18", .kind = .user },
        .{ .key = "user:vs18-ps", .label = "Developer PowerShell for VS 18", .kind = .user },
        .{ .key = "user:py312", .label = "Py312", .kind = .user },
        .{ .key = "ssh:prod", .label = "SSH: prod", .kind = .ssh },
    };
    try testing.expectEqual(want.len, profiles.len);
    for (want, profiles) |w, p| {
        try testing.expectEqualStrings(w.key, p.key);
        try testing.expectEqualStrings(w.label, p.label);
        try testing.expectEqual(w.kind, p.kind);
    }
    try testing.expectEqualStrings(test_vs18_cmd_line, profiles[2].user.?.command_line);
    try testing.expectEqual(@as(usize, 6), profiles[2].command.direct.len);
    try testing.expectEqual(@as(usize, 8), profiles[3].command.direct.len);
    try testing.expectEqualStrings("A", profiles[4].user.?.env[0].key);
    // The detected ones carry nothing new.
    try testing.expect(profiles[0].user == null and profiles[0].working_directory == null);

    // Copies keep the new fields (a worker's list is cloned onto each host).
    const copy = try cloneProfiles(alloc, profiles);
    defer deinitProfiles(alloc, copy);
    try testing.expectEqualStrings(test_vs18_cmd_line, copy[2].user.?.command_line);
    try testing.expect(copy[2].user.?.command_line.ptr != profiles[2].user.?.command_line.ptr);
    try testing.expectEqualStrings("1", copy[4].user.?.env[0].value);
}

test "no profile keys leave the detected list exactly as it was" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const Config = @import("Config.zig");
    var cfg = try Config.default(alloc);
    defer cfg.deinit();
    try cfg.finalize();
    var user = try UserProfiles.init(alloc, &cfg);
    defer user.deinit();
    try testing.expectEqual(@as(usize, 0), user.definitions.len);

    const shell = try listProfilesWithLookupAndProbeAndWslListAndOrder(alloc, struct {
        fn lookup(a: Allocator, exe: []const u8) !?[]u8 {
            if (std.mem.eql(u8, exe, "cmd.exe")) return try a.dupe(u8, "C:\\Windows\\System32\\cmd.exe");
            return null;
        }
    }.lookup, struct {
        fn probe(_: Allocator, _: []const u8) !bool {
            return true;
        }
    }.probe, struct {
        fn list(a: Allocator, _: []const u8) ![][]u8 {
            return try a.alloc([]u8, 0);
        }
    }.list, null, null);
    const merged = try appendUserProfiles(alloc, shell, user.definitions, TestEnvironment{});
    defer deinitProfiles(alloc, merged);
    // The very same slice: nothing copied, nothing reordered.
    try testing.expectEqual(shell.ptr, merged.ptr);
    try testing.expectEqual(@as(usize, 1), merged.len);
    try testing.expectEqualStrings("cmd.exe", merged[0].key);
}

test "pin: the whole detected list with no profile keys, through symbols main has" {
    // Written against main's own entry points, so this exact text passes on
    // main and on this branch: the detected shells and the SSH hosts, every
    // kind, key, label, palette title and argv, in order.
    const testing = std.testing;
    const alloc = testing.allocator;
    const shell = try listProfilesWithLookupAndProbeAndWslList(alloc, struct {
        fn lookup(a: Allocator, exe: []const u8) !?[]u8 {
            const found = [_][2][]const u8{
                .{ "wsl.exe", "C:\\W\\wsl.exe" },
                .{ "pwsh.exe", "C:\\P\\pwsh.exe" },
                .{ "powershell.exe", "C:\\W\\powershell.exe" },
                .{ "bash.exe", "C:\\G\\bin\\bash.exe" },
                .{ "cmd.exe", "C:\\W\\cmd.exe" },
            };
            for (found) |pair| if (std.mem.eql(u8, exe, pair[0])) return try a.dupe(u8, pair[1]);
            return null;
        }
    }.lookup, struct {
        fn probe(_: Allocator, _: []const u8) !bool {
            return true;
        }
    }.probe, struct {
        fn list(a: Allocator, _: []const u8) ![][]u8 {
            const distros = try a.alloc([]u8, 2);
            distros[0] = try a.dupe(u8, "Ubuntu");
            distros[1] = try a.dupe(u8, "Debian");
            return distros;
        }
    }.list);
    const hosts = [_]windows_ssh_hosts.Host{.{ .alias = "prod" }};
    const profiles = try appendSshProfiles(alloc, shell, &hosts, "C:\\S\\ssh.exe");
    defer deinitProfiles(alloc, profiles);

    const Want = struct { kind: ProfileKind, key: []const u8, label: []const u8, palette: ?[]const u8 = null, argv: []const []const u8 };
    const want = [_]Want{
        .{ .kind = .wsl_default, .key = "wsl-default", .label = "WSL (Default)", .argv = &.{"C:\\W\\wsl.exe"} },
        .{ .kind = .wsl_distro, .key = "wsl:Ubuntu", .label = "WSL: Ubuntu", .argv = &.{ "C:\\W\\wsl.exe", "-d", "Ubuntu" } },
        .{ .kind = .wsl_distro, .key = "wsl:Debian", .label = "WSL: Debian", .argv = &.{ "C:\\W\\wsl.exe", "-d", "Debian" } },
        .{ .kind = .pwsh, .key = "pwsh.exe", .label = "PowerShell", .argv = &.{"C:\\P\\pwsh.exe"} },
        .{ .kind = .powershell, .key = "powershell.exe", .label = "Windows PowerShell", .argv = &.{"C:\\W\\powershell.exe"} },
        .{ .kind = .git_bash, .key = "git-bash", .label = "Git Bash", .argv = &.{ "C:\\G\\bin\\bash.exe", "--login", "-i" } },
        .{ .kind = .cmd, .key = "cmd.exe", .label = "Command Prompt", .argv = &.{"C:\\W\\cmd.exe"} },
        .{ .kind = .ssh, .key = "ssh:prod", .label = "SSH: prod", .palette = "Connect to prod", .argv = &.{ "C:\\S\\ssh.exe", "prod" } },
    };
    try testing.expectEqual(want.len, profiles.len);
    for (want, profiles) |w, p| {
        try testing.expectEqual(w.kind, p.kind);
        try testing.expectEqualStrings(w.key, p.key);
        try testing.expectEqualStrings(w.label, p.label);
        if (w.palette) |title| try testing.expectEqualStrings(title, p.palette_title.?) else try testing.expect(p.palette_title == null);
        try testing.expectEqual(w.argv.len, p.command.direct.len);
        for (w.argv, p.command.direct) |a, b| try testing.expectEqualStrings(a, b);
    }
}

test "a user profile whose line names no program is skipped" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const definitions = [_]UserProfiles.Definition{
        .{ .id = "empty", .command = "\"\" arg" },
        .{ .id = "ok", .command = "ok.exe" },
    };
    const profiles = try appendUserProfiles(alloc, try alloc.alloc(Profile, 0), &definitions, TestEnvironment{});
    defer deinitProfiles(alloc, profiles);
    try testing.expectEqual(@as(usize, 1), profiles.len);
    try testing.expectEqualStrings("user:ok", profiles[0].key);
}

test "user profile listing frees what it built when an allocation fails" {
    const definitions = [_]UserProfiles.Definition{.{
        .id = "a",
        .name = "A",
        .command = "a.exe \"b c\"",
        .working_directory = "C:\\a",
        .env = &.{ .{ .key = "K", .value = "V" }, .{ .key = "L", .value = "W" } },
    }};
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        const alloc = failing.allocator();
        const start = alloc.alloc(Profile, 0) catch continue;
        const profiles = appendUserProfiles(alloc, start, &definitions, TestEnvironment{}) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        deinitProfiles(alloc, profiles);
        break;
    }
}

test "profileShellIntegrationDiagnostic reads a user profile's program" {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const Case = struct { argv: []const [:0]const u8, support: ShellIntegrationSupport };
    for ([_]Case{
        .{ .argv = &.{ "cmd.exe", "/k", "x.bat" }, .support = .automatic },
        .{ .argv = &.{ "C:\\PowerShell\\pwsh.exe", "-NoLogo" }, .support = .automatic },
        .{ .argv = &.{"python.exe"}, .support = .manual },
    }) |case| {
        const profile: Profile = .{ .kind = .user, .key = "user:x", .label = "x", .command = .{ .direct = case.argv } };
        try testing.expectEqual(case.support, (try profileShellIntegrationDiagnostic(alloc, &profile)).support);
    }
    const cmd: Profile = .{ .kind = .cmd, .key = "cmd.exe", .label = "Command Prompt", .command = .{ .direct = &.{"cmd.exe"} } };
    try testing.expectEqualStrings(
        shellIntegrationDiagnostic(.cmd).summary,
        (try profileShellIntegrationDiagnostic(alloc, &cmd)).summary,
    );

    // A Developer PowerShell, generated or written in its exact form, is
    // integrated; a variant of the line is a user's `-Command` script.
    try testing.expectEqual(ShellIntegrationSupport.automatic, shellIntegrationDiagnostic(.vs_dev_shell).support);
    const script = "&{Import-Module 'C:\\VS\\Common7\\Tools\\Microsoft.VisualStudio.DevShell.dll'; Enter-VsDevShell '1234abcd' -SkipAutomaticLocation -DevCmdArguments '-arch=x64 -host_arch=x64'}";
    const own: Profile = .{ .kind = .user, .key = "user:vs", .label = "vs", .command = .{ .direct = &.{ "powershell.exe", "-NoExit", "-Command", script } } };
    try testing.expectEqualStrings(
        shellIntegrationDiagnostic(.vs_dev_shell).summary,
        (try profileShellIntegrationDiagnostic(alloc, &own)).summary,
    );
    const variant: Profile = .{ .kind = .user, .key = "user:vs", .label = "vs", .command = .{ .direct = &.{ "powershell.exe", "-NoLogo", "-NoExit", "-Command", script } } };
    try testing.expect(std.mem.indexOf(u8, (try profileShellIntegrationDiagnostic(alloc, &variant)).summary, "unless the line passes -Command") != null);
}

pub const ProfileDiscovery = struct {
    profiles: []Profile,
    complete: bool,
    /// A later Visual Studio or SSH failure cannot make a missing WSL
    /// distribution eligible for a direct launch.
    wsl_complete: bool = false,
    /// Session discovery omits SSH, so only Visual Studio can make the
    /// stages after WSL incomplete there.
    later_complete: bool = false,

    pub fn completeForKey(complete: bool, wsl_complete: bool, key: []const u8) bool {
        return complete or (wsl_complete and isWslKey(key));
    }

    pub fn isWslKey(key: []const u8) bool {
        const ref = std.mem.trim(u8, key, &std.ascii.whitespace);
        return std.ascii.eqlIgnoreCase(ref, "wsl-default") or std.ascii.startsWithIgnoreCase(ref, "wsl:");
    }
};

/// The command a terminal runs when `command` is unset: PowerShell 7+
/// (`pwsh.exe`), else Windows PowerShell, else Command Prompt. WSL is never
/// chosen here, because `wsl.exe --status` can report a healthy installation
/// when launching a session would still fail; a distribution is picked from
/// the profile picker or by `command = wsl.exe`.
///
/// Nothing is launched, and `PATH` entries that are network or device paths,
/// or folder links to one, are never searched, so this is safe on the UI thread
/// while the configuration loads. A direct command skips the `cmd.exe /C`
/// trampoline.
pub fn defaultCommand(alloc: Allocator) !Command {
    return try defaultCommandWithHost(alloc, DefaultShellHost);
}

/// The command safe mode runs: always Command Prompt, as `cmd.exe /D`. Recovery
/// has to work when the user's own startup files are what broke. PowerShell
/// loads `$PROFILE` even under the shell integration's `-NoExit -Command`;
/// `cmd.exe` reads no profile, and `/D` also skips the `AutoRun` command that
/// a registry value or Clink can hang there.
pub fn recoveryCommand(alloc: Allocator) !Command {
    return try commandPromptWithHost(alloc, DefaultShellHost, &.{"/D"});
}

/// Every profile the picker lists: the detected local shells, then the user's
/// own (`user`, a snapshot of the `profile-*` keys), then Visual Studio's
/// developer shells, then the SSH hosts.
pub fn listProfiles(
    alloc: Allocator,
    include_ssh_hosts: bool,
    user: *const UserProfiles,
) ![]Profile {
    // `profile-order` replaces the environment's order hint.
    const order_hint: ?[]u8 = if (user.order.len > 0) null else detectProfileOrderHint(alloc);
    defer if (order_hint) |value| alloc.free(value);

    const shell_profiles = try listProfilesWithLookupAndProbeAndWslListAndOrder(
        alloc,
        lookupExecutable,
        probeWslExecutableCached,
        listWslDistros,
        order_hint,
        null,
    );
    return try appendLaterProfiles(alloc, shell_profiles, user, SystemStages{ .include_ssh_hosts = include_ssh_hosts }, null);
}

/// `listProfiles` that also says whether the list is complete (a WSL probe
/// timed out, the SSH config was busy).
pub fn discoverProfiles(
    alloc: Allocator,
    include_ssh_hosts: bool,
    user: *const UserProfiles,
) !ProfileDiscovery {
    const order_hint: ?[]u8 = if (user.order.len > 0) null else detectProfileOrderHint(alloc);
    defer if (order_hint) |value| alloc.free(value);

    var complete = true;
    const shell_profiles = try listProfilesWithLookupAndProbeAndWslListAndOrder(
        alloc,
        lookupExecutable,
        probeWslExecutableCached,
        listWslDistros,
        order_hint,
        &complete,
    );
    var later_complete = true;
    const profiles = try appendLaterProfiles(alloc, shell_profiles, user, SystemStages{ .include_ssh_hosts = include_ssh_hosts }, &later_complete);
    return .{ .profiles = profiles, .complete = complete and later_complete, .wsl_complete = complete, .later_complete = later_complete };
}

/// The stages after the detected local shells, in the picker's order: the
/// user's profiles, Visual Studio's developer shells, then the SSH hosts,
/// arranged by `profile-order` and `profile-hidden`. `stages` says how each
/// one asks the system (`SystemStages`, or a test's). Takes ownership of
/// `shell_profiles`, also on error.
fn appendLaterProfiles(
    alloc: Allocator,
    shell_profiles: []Profile,
    user: *const UserProfiles,
    stages: anytype,
    complete: ?*bool,
) ![]Profile {
    const user_profiles = try appendUserProfiles(alloc, shell_profiles, user.definitions, stages.environment);
    const local_profiles = try appendVisualStudioProfiles(
        alloc,
        user_profiles,
        user.visual_studio,
        stages.arch,
        stages.visual_studio,
        stages.visual_studio_host,
        complete,
    );
    const profiles = try stages.ssh(alloc, local_profiles, complete);
    arrangeProfiles(profiles, user.order, user.hidden);
    return profiles;
}

/// The real system, for `appendLaterProfiles`.
const SystemStages = struct {
    include_ssh_hosts: bool,
    environment: ProcessEnvironment = .{},
    arch: visual_studio.Arch = visual_studio.build_arch,
    visual_studio: visual_studio.ComSource = .{},
    visual_studio_host: VisualStudioHost = .{},

    pub fn ssh(self: SystemStages, alloc: Allocator, profiles: []Profile, complete: ?*bool) ![]Profile {
        return try appendConfiguredSshProfiles(alloc, profiles, self.include_ssh_hosts, complete);
    }
};

fn appendConfiguredSshProfiles(
    alloc: Allocator,
    shell_profiles: []Profile,
    include_ssh_hosts: bool,
    complete: ?*bool,
) ![]Profile {
    if (!include_ssh_hosts) return shell_profiles;

    // SSH discovery is additive. Any failure below degrades to the detected
    // shells rather than propagating, because the caller treats an error as
    // "no profiles at all" and would leave the user with no picker.
    const hosts = windows_ssh_hosts.load(alloc) catch |err| {
        // Busy: another discovery was reading the config at the same
        // moment. Not worth a warning; the incomplete list is retried.
        if (err != error.SshConfigReadBusy) warnSshDiscoveryOnce(err);
        if (complete) |value| value.* = false;
        return shell_profiles;
    };
    defer windows_ssh_hosts.deinitHosts(alloc, hosts);
    if (hosts.len == 0) return shell_profiles;

    const ssh_path = resolveSshExecutable(alloc, lookupExecutable, accessAbsolute) catch |err| {
        warnSshDiscoveryOnce(err);
        if (complete) |value| value.* = false;
        return shell_profiles;
    };
    if (ssh_path == null) {
        warnMissingSshOnce();
        return shell_profiles;
    }
    defer alloc.free(ssh_path.?);
    return try appendSshProfiles(alloc, shell_profiles, hosts, ssh_path.?);
}

/// What `appendVisualStudioProfiles` asks of the system: whether an install
/// folder and a file exist, with the guards discovery uses everywhere (a
/// fixed local drive, no link followed at any component, no cloud
/// placeholder), and the shell lookups the other profiles use.
const VisualStudioHost = struct {
    pub fn installDirectory(_: VisualStudioHost, path: []const u8) bool {
        return isLocalSearchDirectory(path);
    }

    pub fn file(_: VisualStudioHost, path: []const u8) bool {
        return isLocalExecutableInfo(pathInfo(path) orelse return false);
    }

    pub fn lookup(_: VisualStudioHost, alloc: Allocator, exe: []const u8) !?[]u8 {
        return try lookupExecutable(alloc, exe);
    }
};

/// Add Visual Studio's developer shells after `shell_profiles`, newest
/// instance first: its Developer Command Prompt, then its Developer
/// PowerShell, then the next instance's. `source` lists the instances
/// (`visual_studio.ComSource`, or a test's), `host` checks their files.
/// Under `.newest` every instance after the first that makes a profile is
/// hidden, as in Windows Terminal: still found by key. Under `.none`
/// `source` is not asked. Takes ownership of `shell_profiles`, also on
/// error; a failed query leaves `complete` false.
pub fn appendVisualStudioProfiles(
    alloc: Allocator,
    shell_profiles: []Profile,
    mode: VisualStudioProfiles,
    arch: visual_studio.Arch,
    source: anytype,
    host: anytype,
    complete: ?*bool,
) ![]Profile {
    if (mode == .none) return shell_profiles;
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const found = source.query(arena.allocator()) catch |err| {
        deinitProfiles(alloc, shell_profiles);
        return err;
    };
    if (!found.complete) {
        if (complete) |value| value.* = false;
    }
    if (found.instances.len == 0) return shell_profiles;
    visual_studio.sortNewestFirst(found.instances);

    var profiles: std.ArrayList(Profile) = .empty;
    profiles.ensureTotalCapacity(alloc, shell_profiles.len + 2 * found.instances.len) catch |err| {
        deinitProfiles(alloc, shell_profiles);
        return err;
    };
    profiles.appendSliceAssumeCapacity(shell_profiles);
    alloc.free(shell_profiles);
    errdefer deinitProfileList(alloc, &profiles);

    var shown = false;
    var newest_cmd = false;
    var newest_pwsh = false;
    for (found.instances) |instance| {
        const first = profiles.items.len;
        try appendVisualStudioInstance(alloc, &profiles, instance, arch, host);
        if (profiles.items.len == first) continue;
        for (profiles.items[first..]) |*profile| {
            profile.hidden = mode == .newest and shown;
            profile.hidden_by_discovery = profile.hidden;
            const newest = switch (profile.kind) {
                .vs_dev_cmd => &newest_cmd,
                .vs_dev_shell => &newest_pwsh,
                else => continue,
            };
            profile.newest_visual_studio = !newest.*;
            newest.* = true;
        }
        shown = true;
    }
    return try profiles.toOwnedSlice(alloc);
}

/// The two profiles of one instance, each only when its script is there.
/// The key carries the instance id (`vs:<id>:cmd`, `vs:<id>:pwsh`), which
/// survives updates and moves. Both start in home: `-startdir=none` and
/// `-SkipAutomaticLocation` keep the scripts from changing directory. The
/// PowerShell argv survives the usual quoting as is (its script holds no
/// `"`), so only the Command Prompt carries a line of its own.
fn appendVisualStudioInstance(
    alloc: Allocator,
    profiles: *std.ArrayList(Profile),
    instance: visual_studio.Instance,
    arch: visual_studio.Arch,
    host: anytype,
) !void {
    // The id goes into a key and a PowerShell script; a network install
    // would put a share's timeouts on discovery.
    if (!visual_studio.isPlainInstanceId(instance.id)) return;
    if (!isOnLocalDrive(instance.path)) return;
    if (!host.installDirectory(instance.path)) return;
    const root = std.mem.trimEnd(u8, instance.path, "\\/");
    const dev_args = visual_studio.devCmdArguments(arch, instance.version);

    const bat = try std.fmt.allocPrint(alloc, "{s}\\{s}", .{ root, visual_studio.dev_cmd_relative });
    defer alloc.free(bat);
    if (host.file(bat)) {
        if (try host.lookup(alloc, "cmd.exe")) |cmd| {
            defer alloc.free(cmd);
            const key = try std.fmt.allocPrint(alloc, "vs:{s}:cmd", .{instance.id});
            defer alloc.free(key);
            const label = try visual_studio.commandPromptLabel(alloc, instance);
            defer alloc.free(label);
            const argv = [_][]const u8{ cmd, "/k", bat, "-startdir=none", dev_args[0], dev_args[1] };
            // cmd reads the raw text after `/k`: in cmd's own form an
            // install path with `&`, `^` or `(` stays one path, where the
            // usual quoting (and Windows Terminal's line) splits it. Exec
            // launches this line while the argv is still this one.
            const line = try cmdKeepOpenLine(alloc, &argv);
            errdefer if (line) |value| alloc.free(value);
            try appendProfile(alloc, profiles, .vs_dev_cmd, key, label, &argv);
            if (line) |value| profiles.items[profiles.items.len - 1].user = .{ .command_line = value };
        }
    }

    if (!visual_studio.hasDevShell(instance.version)) return;
    const module = try std.fmt.allocPrint(alloc, "{s}\\{s}", .{ root, visual_studio.devShellModuleRelative(instance.version) });
    defer alloc.free(module);
    if (!host.file(module)) return;
    // PowerShell 7 when it is installed, as Windows Terminal picks.
    const shell = (try host.lookup(alloc, "pwsh.exe")) orelse
        (try host.lookup(alloc, "powershell.exe")) orelse return;
    defer alloc.free(shell);
    const script = try visual_studio.devShellScript(alloc, module, instance, arch);
    defer alloc.free(script);
    const key = try std.fmt.allocPrint(alloc, "vs:{s}:pwsh", .{instance.id});
    defer alloc.free(key);
    const label = try visual_studio.powerShellLabel(alloc, instance);
    defer alloc.free(label);
    // The argv `visual_studio.devShellPrelude` recognises, so the shell
    // integration loads after the script.
    try appendProfile(alloc, profiles, .vs_dev_shell, key, label, &.{ shell, "-NoExit", "-Command", script });
}

/// A Visual Studio instance list for tests, counting the queries.
const TestVsSource = struct {
    instances: []const visual_studio.Instance = &.{},
    complete: bool = true,
    queries: *usize,

    pub fn query(self: TestVsSource, alloc: Allocator) !visual_studio.Discovery {
        self.queries.* += 1;
        return .{ .instances = try alloc.dupe(visual_studio.Instance, self.instances), .complete = self.complete };
    }
};

/// The files and folders a test's Visual Studio installs have, and the
/// shells on the machine; counts every question.
const TestVsHost = struct {
    paths: []const []const u8,
    pwsh: bool = true,
    queries: *usize,

    pub fn installDirectory(self: TestVsHost, path: []const u8) bool {
        return self.has(path);
    }

    pub fn file(self: TestVsHost, path: []const u8) bool {
        return self.has(path);
    }

    fn has(self: TestVsHost, path: []const u8) bool {
        self.queries.* += 1;
        for (self.paths) |known| if (std.mem.eql(u8, known, path)) return true;
        return false;
    }

    pub fn lookup(self: TestVsHost, alloc: Allocator, exe: []const u8) !?[]u8 {
        self.queries.* += 1;
        if (std.mem.eql(u8, exe, "pwsh.exe")) return if (self.pwsh) try alloc.dupe(u8, test_pwsh) else null;
        if (std.mem.eql(u8, exe, "powershell.exe")) return try alloc.dupe(u8, test_windows_powershell);
        if (std.mem.eql(u8, exe, "cmd.exe")) return try alloc.dupe(u8, test_cmd);
        return null;
    }
};

const test_vs18_root = "C:\\Program Files\\Microsoft Visual Studio\\18\\Community";
const test_vs2022_root = "C:\\Program Files\\Microsoft Visual Studio\\2022\\Community";
const test_vs18: visual_studio.Instance = .{
    .id = "6bb7cfd9",
    .path = test_vs18_root,
    .version_text = "18.10.12201.205",
    .version = visual_studio.version(18, 10) | 0x2fa9_00cd,
    .install_date = 134145712400000000,
    .suffix = "18",
};
const test_vs2022: visual_studio.Instance = .{
    .id = "486bb794",
    .path = test_vs2022_root,
    .version_text = "17.14.37628.2",
    .version = visual_studio.version(17, 14) | 0x92fc_0002,
    .install_date = 134145709760000000,
    .suffix = "2022",
};
/// What both installs have on disk.
const test_vs_paths = [_][]const u8{
    test_vs18_root,
    test_vs18_root ++ "\\Common7\\Tools\\VsDevCmd.bat",
    test_vs18_root ++ "\\Common7\\Tools\\Microsoft.VisualStudio.DevShell.dll",
    test_vs2022_root,
    test_vs2022_root ++ "\\Common7\\Tools\\VsDevCmd.bat",
    test_vs2022_root ++ "\\Common7\\Tools\\Microsoft.VisualStudio.DevShell.dll",
};

fn testVsProfiles(
    alloc: Allocator,
    mode: VisualStudioProfiles,
    arch: visual_studio.Arch,
    source: TestVsSource,
    host: TestVsHost,
    complete: ?*bool,
) ![]Profile {
    return try appendVisualStudioProfiles(alloc, try alloc.alloc(Profile, 0), mode, arch, source, host, complete);
}

fn expectArgv(profile: Profile, argv: []const []const u8) !void {
    try std.testing.expectEqual(argv.len, profile.command.direct.len);
    for (argv, profile.command.direct) |want, got| try std.testing.expectEqualStrings(want, got);
}

test "two Visual Studio installs give their developer shells, newest first, the older hidden" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var source_queries: usize = 0;
    var host_queries: usize = 0;
    // Setup Configuration's order is not the list's: the newest comes first.
    const source: TestVsSource = .{ .instances = &.{ test_vs2022, test_vs18 }, .queries = &source_queries };
    const host: TestVsHost = .{ .paths = &test_vs_paths, .queries = &host_queries };

    const vs18_script = "&{Import-Module '" ++ test_vs18_root ++ "\\Common7\\Tools\\Microsoft.VisualStudio.DevShell.dll'; Enter-VsDevShell '6bb7cfd9' -SkipAutomaticLocation -DevCmdArguments '-arch=x64 -host_arch=x64'}";
    const vs2022_script = "&{Import-Module '" ++ test_vs2022_root ++ "\\Common7\\Tools\\Microsoft.VisualStudio.DevShell.dll'; Enter-VsDevShell '486bb794' -SkipAutomaticLocation -DevCmdArguments '-arch=x64 -host_arch=x64'}";
    for ([_]VisualStudioProfiles{ .newest, .all }) |mode| {
        var complete = true;
        const profiles = try testVsProfiles(alloc, mode, .x64, source, host, &complete);
        defer deinitProfiles(alloc, profiles);
        try testing.expect(complete);
        try expectProfileKeys(profiles, &.{ "vs:6bb7cfd9:cmd", "vs:6bb7cfd9:pwsh", "vs:486bb794:cmd", "vs:486bb794:pwsh" });
        const labels = [_][]const u8{
            "Developer Command Prompt for VS 18",
            "Developer PowerShell for VS 18",
            "Developer Command Prompt for VS 2022",
            "Developer PowerShell for VS 2022",
        };
        const kinds = [_]ProfileKind{ .vs_dev_cmd, .vs_dev_shell, .vs_dev_cmd, .vs_dev_shell };
        for (profiles, labels, kinds, 0..) |profile, label, kind, index| {
            try testing.expectEqualStrings(label, profile.label);
            try testing.expectEqual(kind, profile.kind);
            try testing.expectEqual(mode == .newest and index >= 2, profile.hidden);
            // Home, as every detected profile, and no environment of its own.
            try testing.expect(profile.working_directory == null);
            try testing.expectEqual(kind == .vs_dev_cmd, profile.user != null);
            if (profile.user) |launch| try testing.expectEqual(@as(usize, 0), launch.env.len);
        }
        // cmd's own form of the argv, which Exec launches as written.
        try testing.expectEqualStrings(
            test_cmd ++ " /k \"\"" ++ test_vs18_root ++ "\\Common7\\Tools\\VsDevCmd.bat\" -startdir=none -arch=x64 -host_arch=x64\"",
            profiles[0].user.?.command_line,
        );
        try expectArgv(profiles[0], &.{ test_cmd, "/k", test_vs18_root ++ "\\Common7\\Tools\\VsDevCmd.bat", "-startdir=none", "-arch=x64", "-host_arch=x64" });
        try expectArgv(profiles[1], &.{ test_pwsh, "-NoExit", "-Command", vs18_script });
        try expectArgv(profiles[2], &.{ test_cmd, "/k", test_vs2022_root ++ "\\Common7\\Tools\\VsDevCmd.bat", "-startdir=none", "-arch=x64", "-host_arch=x64" });
        try expectArgv(profiles[3], &.{ test_pwsh, "-NoExit", "-Command", vs2022_script });
        // Shell integration recognises these argv, and only the PowerShell
        // ones, as a Developer PowerShell it may run ahead of itself.
        for (profiles) |profile| {
            try testing.expectEqual(profile.kind == .vs_dev_shell, visual_studio.devShellPrelude(profile.command.direct) != null);
        }
    }

    // On ARM64 the tools run natively from 17.4, under x64 before.
    {
        var vs17_3 = test_vs2022;
        vs17_3.version = visual_studio.version(17, 3);
        const profiles = try testVsProfiles(alloc, .all, .arm64, .{ .instances = &.{ test_vs18, vs17_3 }, .queries = &source_queries }, host, null);
        defer deinitProfiles(alloc, profiles);
        try expectArgv(profiles[0], &.{ test_cmd, "/k", test_vs18_root ++ "\\Common7\\Tools\\VsDevCmd.bat", "-startdir=none", "-arch=arm64", "-host_arch=arm64" });
        try testing.expect(std.mem.endsWith(u8, profiles[1].command.direct[3], "-DevCmdArguments '-arch=arm64 -host_arch=arm64'}"));
        try expectArgv(profiles[2], &.{ test_cmd, "/k", test_vs2022_root ++ "\\Common7\\Tools\\VsDevCmd.bat", "-startdir=none", "-arch=arm64", "-host_arch=x64" });
        try testing.expect(std.mem.endsWith(u8, profiles[3].command.direct[3], "-DevCmdArguments '-arch=arm64 -host_arch=x64'}"));
        for ([_]usize{ 1, 3 }) |index| {
            try testing.expect(visual_studio.devShellPrelude(profiles[index].command.direct) != null);
        }
    }

    // `none` asks nothing at all.
    source_queries = 0;
    host_queries = 0;
    const none = try testVsProfiles(alloc, .none, .x64, source, host, null);
    defer deinitProfiles(alloc, none);
    try testing.expectEqual(@as(usize, 0), none.len);
    try testing.expectEqual(@as(usize, 0), source_queries);
    try testing.expectEqual(@as(usize, 0), host_queries);
}

test "a Visual Studio install gets each developer shell only when its script is there" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var queries: usize = 0;

    // No VsDevCmd.bat: no Command Prompt, and the PowerShell is still there.
    {
        const paths = [_][]const u8{ test_vs18_root, test_vs18_root ++ "\\Common7\\Tools\\Microsoft.VisualStudio.DevShell.dll" };
        const profiles = try testVsProfiles(alloc, .all, .x64, .{ .instances = &.{test_vs18}, .queries = &queries }, .{ .paths = &paths, .queries = &queries }, null);
        defer deinitProfiles(alloc, profiles);
        try expectProfileKeys(profiles, &.{"vs:6bb7cfd9:pwsh"});
    }
    // Before 16.2 there is no Developer PowerShell, even with a module.
    {
        var vs16_1 = test_vs18;
        vs16_1.version = visual_studio.version(16, 1);
        const paths = [_][]const u8{
            test_vs18_root,
            test_vs18_root ++ "\\Common7\\Tools\\VsDevCmd.bat",
            test_vs18_root ++ "\\Common7\\Tools\\Microsoft.VisualStudio.DevShell.dll",
            test_vs18_root ++ "\\Common7\\Tools\\vsdevshell\\Microsoft.VisualStudio.DevShell.dll",
        };
        const profiles = try testVsProfiles(alloc, .all, .x64, .{ .instances = &.{vs16_1}, .queries = &queries }, .{ .paths = &paths, .queries = &queries }, null);
        defer deinitProfiles(alloc, profiles);
        try expectProfileKeys(profiles, &.{"vs:6bb7cfd9:cmd"});
    }
    // 16.2 kept the module in `vsdevshell\`; 16.3 moved it.
    {
        var vs16_2 = test_vs18;
        vs16_2.version = visual_studio.version(16, 2);
        const old_module = test_vs18_root ++ "\\Common7\\Tools\\vsdevshell\\Microsoft.VisualStudio.DevShell.dll";
        const paths = [_][]const u8{ test_vs18_root, old_module };
        const profiles = try testVsProfiles(alloc, .all, .x64, .{ .instances = &.{vs16_2}, .queries = &queries }, .{ .paths = &paths, .queries = &queries }, null);
        defer deinitProfiles(alloc, profiles);
        try expectProfileKeys(profiles, &.{"vs:6bb7cfd9:pwsh"});
        try testing.expect(std.mem.startsWith(u8, profiles[0].command.direct[3], "&{Import-Module '" ++ old_module ++ "';"));
    }
    // No install folder: nothing, though its files answer.
    {
        const paths = test_vs_paths[1..3];
        const profiles = try testVsProfiles(alloc, .all, .x64, .{ .instances = &.{test_vs18}, .queries = &queries }, .{ .paths = paths, .queries = &queries }, null);
        defer deinitProfiles(alloc, profiles);
        try testing.expectEqual(@as(usize, 0), profiles.len);
    }
    // An id that could not go in a key or a script: nothing.
    {
        var odd = test_vs18;
        odd.id = "6bb7cfd9'; calc";
        const profiles = try testVsProfiles(alloc, .all, .x64, .{ .instances = &.{odd}, .queries = &queries }, .{ .paths = &test_vs_paths, .queries = &queries }, null);
        defer deinitProfiles(alloc, profiles);
        try testing.expectEqual(@as(usize, 0), profiles.len);
    }
}

test "under newest the first install that makes a profile stays shown" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var queries: usize = 0;
    // The newest lacks both scripts (a broken install): the next is shown.
    const paths = [_][]const u8{ test_vs18_root, test_vs2022_root, test_vs2022_root ++ "\\Common7\\Tools\\VsDevCmd.bat" };
    const profiles = try testVsProfiles(alloc, .newest, .x64, .{ .instances = &.{ test_vs18, test_vs2022 }, .queries = &queries }, .{ .paths = &paths, .queries = &queries }, null);
    defer deinitProfiles(alloc, profiles);
    try expectProfileKeys(profiles, &.{"vs:486bb794:cmd"});
    try testing.expect(!profiles[0].hidden);
}

test "the Developer Command Prompt carries cmd's own line, which Exec keeps only for its argv" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var queries: usize = 0;
    // `Command.zig` runs this line through cmd ("a Developer Command Prompt
    // line runs its batch file through cmd whatever the install path holds").
    const root = "C:\\VS&calc";
    var odd = test_vs18;
    odd.path = root;
    const paths = [_][]const u8{ root, root ++ "\\Common7\\Tools\\VsDevCmd.bat" };
    const profiles = try testVsProfiles(alloc, .all, .x64, .{ .instances = &.{odd}, .queries = &queries }, .{ .paths = &paths, .queries = &queries }, null);
    defer deinitProfiles(alloc, profiles);
    const line = profiles[0].user.?.command_line;
    try testing.expectEqualStrings(test_cmd ++ " /k \"\"C:\\VS&calc\\Common7\\Tools\\VsDevCmd.bat\" -startdir=none -arch=x64 -host_arch=x64\"", line);
    // Not the argv's split, but its cmd form, so the launch uses it.
    try testing.expectEqualStrings(line, (try verbatimCommandLine(alloc, line, profiles[0].command.direct, false)).?);
    // Any other argv (integration, `initial-command`) drops it.
    const other = [_][:0]const u8{ test_cmd, "/k", "C:\\VS&calc\\Common7\\Tools\\VsDevCmd.bat", "-startdir=none" };
    try testing.expect((try verbatimCommandLine(alloc, line, &other, false)) == null);
    try testing.expect((try verbatimCommandLine(alloc, line, profiles[0].command.direct, true)) == null);

    // A program path with a space is quoted; anything but `/k` and plain
    // arguments has no such form.
    const spaced = (try cmdKeepOpenLine(alloc, &.{ "C:\\W s\\cmd.exe", "/K", "C:\\a b\\x.bat" })).?;
    defer alloc.free(spaced);
    try testing.expectEqualStrings("\"C:\\W s\\cmd.exe\" /K \"\"C:\\a b\\x.bat\"\"", spaced);
    for ([_][]const []const u8{
        &.{ "cmd.exe", "/c", "x.bat" },
        &.{ "cmd.exe", "/k" },
        &.{ "cmd.exe", "/k", "x\".bat" },
        &.{ "cmd.exe", "/k", "x.bat", "a b" },
        &.{ "cmd.exe", "/k", "x.bat", "a&b" },
        &.{ "cmd.exe", "/k", "x.bat", "%PATH%" },
        &.{ "cmd.exe", "/k", "x.bat", "" },
    }) |argv| try testing.expect((try cmdKeepOpenLine(alloc, argv)) == null);
}

test "Developer PowerShell runs pwsh when it is installed, else Windows PowerShell" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var queries: usize = 0;
    for ([_]bool{ true, false }) |pwsh| {
        const profiles = try testVsProfiles(alloc, .all, .x64, .{ .instances = &.{test_vs18}, .queries = &queries }, .{ .paths = &test_vs_paths, .pwsh = pwsh, .queries = &queries }, null);
        defer deinitProfiles(alloc, profiles);
        try testing.expectEqualStrings(if (pwsh) test_pwsh else test_windows_powershell, profiles[1].command.direct[0]);
    }
}

test "a Visual Studio path with quotes and dollar signs reaches PowerShell as written" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var queries: usize = 0;
    const root = "D:\\VS 'Pro' $env:TEMP `n";
    var odd = test_vs18;
    odd.path = root;
    const paths = [_][]const u8{ root, root ++ "\\Common7\\Tools\\VsDevCmd.bat", root ++ "\\Common7\\Tools\\Microsoft.VisualStudio.DevShell.dll" };
    const profiles = try testVsProfiles(alloc, .all, .x64, .{ .instances = &.{odd}, .queries = &queries }, .{ .paths = &paths, .queries = &queries }, null);
    defer deinitProfiles(alloc, profiles);
    // The batch file is one argument, and quoted in the line cmd reads.
    try testing.expectEqualStrings(root ++ "\\Common7\\Tools\\VsDevCmd.bat", profiles[0].command.direct[2]);
    try testing.expect(std.mem.indexOf(u8, profiles[0].user.?.command_line, " /k \"\"" ++ root ++ "\\Common7") != null);
    try testing.expectEqualStrings(
        "&{Import-Module 'D:\\VS ''Pro'' $env:TEMP `n\\Common7\\Tools\\Microsoft.VisualStudio.DevShell.dll'; Enter-VsDevShell '6bb7cfd9' -SkipAutomaticLocation -DevCmdArguments '-arch=x64 -host_arch=x64'}",
        profiles[1].command.direct[3],
    );
}

test "Visual Studio names carry the nickname or a channel that is not Release" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var queries: usize = 0;
    var nicknamed = test_vs18;
    nicknamed.suffix = "18 (Work)";
    var preview = test_vs2022;
    preview.suffix = "2022 [Preview]";
    const profiles = try testVsProfiles(alloc, .all, .x64, .{ .instances = &.{ nicknamed, preview }, .queries = &queries }, .{ .paths = &test_vs_paths, .queries = &queries }, null);
    defer deinitProfiles(alloc, profiles);
    try testing.expectEqualStrings("Developer Command Prompt for VS 18 (Work)", profiles[0].label);
    try testing.expectEqualStrings("Developer PowerShell for VS 18 (Work)", profiles[1].label);
    try testing.expectEqualStrings("Developer Command Prompt for VS 2022 [Preview]", profiles[2].label);
    try testing.expectEqualStrings("Developer PowerShell for VS 2022 [Preview]", profiles[3].label);
}

test "Visual Studio installs on a share or behind a link are skipped" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    const alloc = testing.allocator;
    var queries: usize = 0;

    // A share is refused before anything is asked of it.
    for ([_][]const u8{ "\\\\server\\share\\VS\\18", "//server/share/VS", "\\\\?\\UNC\\server\\share\\VS", "Program Files\\VS" }) |root| {
        var remote = test_vs18;
        remote.path = root;
        var host_queries: usize = 0;
        const all_paths = [_][]const u8{root};
        const profiles = try testVsProfiles(alloc, .all, .x64, .{ .instances = &.{remote}, .queries = &queries }, .{ .paths = &all_paths, .queries = &host_queries }, null);
        defer deinitProfiles(alloc, profiles);
        try testing.expectEqual(@as(usize, 0), profiles.len);
        try testing.expectEqual(@as(usize, 0), host_queries);
    }

    // Through the real file checks: an install reached by a junction is
    // refused, the same install by its own path is listed.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "real/Common7/Tools");
    try tmp.dir.createDirPath(std.testing.io, "link");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "real/Common7/Tools/VsDevCmd.bat", .data = "@echo off" });
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(root);
    const real = try std.fmt.allocPrint(alloc, "{s}\\real", .{root});
    defer alloc.free(real);
    const link = try std.fmt.allocPrint(alloc, "{s}\\link", .{root});
    defer alloc.free(link);
    try testMakeJunction(alloc, link, real);
    const lookup_host: TestVsHost = .{ .paths = &.{}, .queries = &queries };
    const Real = struct {
        lookups: TestVsHost,
        pub fn installDirectory(_: @This(), path: []const u8) bool {
            return (VisualStudioHost{}).installDirectory(path);
        }
        pub fn file(_: @This(), path: []const u8) bool {
            return (VisualStudioHost{}).file(path);
        }
        pub fn lookup(self: @This(), a: Allocator, exe: []const u8) !?[]u8 {
            return try self.lookups.lookup(a, exe);
        }
    };
    for ([_]struct { path: []const u8, listed: bool }{ .{ .path = real, .listed = true }, .{ .path = link, .listed = false } }) |case| {
        var local = test_vs18;
        local.path = case.path;
        const profiles = try appendVisualStudioProfiles(alloc, try alloc.alloc(Profile, 0), .all, .x64, TestVsSource{ .instances = &.{local}, .queries = &queries }, Real{ .lookups = lookup_host }, null);
        defer deinitProfiles(alloc, profiles);
        try testing.expectEqual(@as(usize, if (case.listed) 1 else 0), profiles.len);
    }
}

test "a failed Visual Studio query leaves the list incomplete, and asking again is the retry" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var queries: usize = 0;
    var complete = true;
    const profiles = try testVsProfiles(alloc, .newest, .x64, .{ .complete = false, .queries = &queries }, .{ .paths = &.{}, .queries = &queries }, &complete);
    defer deinitProfiles(alloc, profiles);
    try testing.expect(!complete);
    // No Visual Studio at all is a complete answer.
    complete = true;
    const none = try testVsProfiles(alloc, .newest, .x64, .{ .queries = &queries }, .{ .paths = &.{}, .queries = &queries }, &complete);
    defer deinitProfiles(alloc, none);
    try testing.expect(complete);
}

test "Visual Studio profile listing frees what it built when an allocation fails" {
    var queries: usize = 0;
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        const alloc = failing.allocator();
        const start = alloc.alloc(Profile, 0) catch continue;
        const profiles = appendVisualStudioProfiles(alloc, start, .newest, .x64, TestVsSource{ .instances = &.{ test_vs18, test_vs2022 }, .queries = &queries }, TestVsHost{ .paths = &test_vs_paths, .queries = &queries }, null) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        deinitProfiles(alloc, profiles);
        break;
    }
}

/// `appendLaterProfiles`'s stages with a fake Visual Studio (`Source`,
/// `Host`) or the real one, and one SSH host, `prod`.
fn TestStages(comptime Source: type, comptime Host: type) type {
    return struct {
        environment: TestEnvironment = .{},
        arch: visual_studio.Arch = .x64,
        visual_studio: Source,
        visual_studio_host: Host,

        pub fn ssh(_: @This(), alloc: Allocator, profiles: []Profile, _: ?*bool) ![]Profile {
            const hosts = [_]windows_ssh_hosts.Host{.{ .alias = "prod" }};
            return try appendSshProfiles(alloc, profiles, &hosts, "C:\\Windows\\System32\\OpenSSH\\ssh.exe");
        }
    };
}

/// One detected shell, Command Prompt, for `appendLaterProfiles`.
fn testShellProfiles(alloc: Allocator) ![]Profile {
    const shell = try alloc.alloc(Profile, 1);
    errdefer alloc.free(shell);
    shell[0] = try makeProfile(alloc, .cmd, "cmd.exe", "Command Prompt", &.{test_cmd});
    return shell;
}

test "Visual Studio profiles list after the user's and before SSH, the hidden ones last" {
    // The stages `listProfiles` and `discoverProfiles` run after the local
    // shells, with a fake Visual Studio.
    const testing = std.testing;
    const alloc = testing.allocator;
    var queries: usize = 0;
    const definitions = [_]UserProfiles.Definition{.{ .id = "py", .command = "cmd.exe /k py" }};
    var user: UserProfiles = .{ .arena = .init(alloc), .definitions = &definitions };
    defer user.deinit();
    const stages: TestStages(TestVsSource, TestVsHost) = .{
        .visual_studio = .{ .instances = &.{ test_vs2022, test_vs18 }, .queries = &queries },
        .visual_studio_host = .{ .paths = &test_vs_paths, .queries = &queries },
    };

    // `all` shows both installs' pairs, newest first.
    user.visual_studio = .all;
    {
        const profiles = try appendLaterProfiles(alloc, try testShellProfiles(alloc), &user, stages, null);
        defer deinitProfiles(alloc, profiles);
        try expectProfileKeys(profiles, &.{ "cmd.exe", "user:py", "vs:6bb7cfd9:cmd", "vs:6bb7cfd9:pwsh", "vs:486bb794:cmd", "vs:486bb794:pwsh", "ssh:prod" });
        try testing.expectEqual(@as(usize, 7), visibleProfileCount(profiles));
    }
    // `none` asks nothing.
    user.visual_studio = .none;
    queries = 0;
    {
        const profiles = try appendLaterProfiles(alloc, try testShellProfiles(alloc), &user, stages, null);
        defer deinitProfiles(alloc, profiles);
        try expectProfileKeys(profiles, &.{ "cmd.exe", "user:py", "ssh:prod" });
        try testing.expectEqual(@as(usize, 0), queries);
    }

    // `newest`, nothing else set: the older install's pair goes after SSH,
    // hidden.
    user.visual_studio = .newest;
    var complete = true;
    const profiles = try appendLaterProfiles(alloc, try testShellProfiles(alloc), &user, stages, &complete);
    defer deinitProfiles(alloc, profiles);
    try testing.expect(complete);
    try expectProfileKeys(profiles, &.{ "cmd.exe", "user:py", "vs:6bb7cfd9:cmd", "vs:6bb7cfd9:pwsh", "ssh:prod", "vs:486bb794:cmd", "vs:486bb794:pwsh" });
    try testing.expectEqual(@as(usize, 5), visibleProfileCount(profiles));
    // A key names a Visual Studio profile, in any case, to order or hide it.
    arrangeProfiles(profiles, &.{"VS:6BB7CFD9:PWSH"}, &.{"vs:6bb7cfd9:cmd"});
    try expectProfileKeys(profiles, &.{ "vs:6bb7cfd9:pwsh", "cmd.exe", "user:py", "ssh:prod", "vs:6bb7cfd9:cmd", "vs:486bb794:cmd", "vs:486bb794:pwsh" });
    // `vs:newest:*` names the newest instance's shells, resolved before the
    // sort moves anything, whichever order the lines come in.
    for (profiles) |*profile| profile.hidden = std.mem.startsWith(u8, profile.key, "vs:486bb794");
    arrangeProfiles(profiles, &.{ "ssh:prod", "vs:newest:pwsh", "vs:newest:cmd" }, &.{"VS:NEWEST:CMD"});
    try expectProfileKeys(profiles, &.{ "ssh:prod", "vs:6bb7cfd9:pwsh", "cmd.exe", "user:py", "vs:6bb7cfd9:cmd", "vs:486bb794:cmd", "vs:486bb794:pwsh" });
    // Discovery marked the newest instance's shells, so a list that puts the
    // older instance first (`profile-order`, the Settings rows), arranged
    // again or copied, still resolves to the newest.
    try testing.expectEqual(@as(usize, 4), visibleProfileCount(profiles));
    for (profiles) |*profile| profile.hidden = false;
    arrangeProfiles(profiles, &.{ "vs:486bb794:cmd", "vs:486bb794:pwsh" }, &.{});
    try testing.expectEqualStrings("vs:486bb794:cmd", profiles[0].key);
    const copied = try cloneProfiles(alloc, profiles);
    defer deinitProfiles(alloc, copied);
    for ([_][]const Profile{ profiles, copied }) |list| {
        const newest: NewestVisualStudio = .of(list);
        try testing.expectEqualStrings("vs:6bb7cfd9:cmd", newest.resolve("vs:newest:cmd").?);
        try testing.expectEqualStrings("vs:6bb7cfd9:pwsh", newest.resolve("vs:newest:pwsh").?);
    }
}

test "the machine's Visual Studio shells, through the stages a listing runs" {
    // Real Setup Configuration and file checks, between a fake shell and a
    // fake SSH host (no WSL probe, no SSH config). Only enumerates and looks
    // at files. A machine without Visual Studio skips.
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    const alloc = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    // Skip where Setup Configuration is absent, lists nothing, or does not
    // answer in full (a stale registration, an unreadable instance).
    const found = try visual_studio.ComSource.query(.{}, arena.allocator());
    if (!found.complete or found.instances.len == 0) return error.SkipZigTest;
    var user: UserProfiles = .{ .arena = .init(alloc) };
    defer user.deinit();
    const stages: TestStages(visual_studio.ComSource, VisualStudioHost) = .{
        .arch = visual_studio.build_arch,
        .visual_studio = .{},
        .visual_studio_host = .{},
    };
    for ([_]VisualStudioProfiles{ .newest, .all, .none }) |mode| {
        user.visual_studio = mode;
        var complete = true;
        const profiles = try appendLaterProfiles(alloc, try testShellProfiles(alloc), &user, stages, &complete);
        defer deinitProfiles(alloc, profiles);
        if (!complete) return error.SkipZigTest;
        const shown = visibleProfiles(profiles);
        try testing.expectEqualStrings("cmd.exe", shown[0].key);
        try testing.expectEqualStrings("ssh:prod", shown[shown.len - 1].key);
        var vs_count: usize = 0;
        for (profiles) |profile| {
            if (!std.mem.startsWith(u8, profile.key, "vs:")) continue;
            vs_count += 1;
            try testing.expect(profile.kind == .vs_dev_cmd or profile.kind == .vs_dev_shell);
            try testing.expect(std.mem.startsWith(u8, profile.label, "Developer "));
        }
        if (mode == .none) {
            try testing.expectEqual(@as(usize, 2), profiles.len);
            continue;
        }
        // Every shown one is between the shell and SSH; under `newest` they
        // are one instance's, and every other instance's are hidden, last.
        var shown_vs: usize = 0;
        var first_id: ?[]const u8 = null;
        for (shown[1 .. shown.len - 1]) |profile| {
            try testing.expect(std.mem.startsWith(u8, profile.key, "vs:"));
            shown_vs += 1;
            const id = profile.key[3..std.mem.lastIndexOfScalar(u8, profile.key, ':').?];
            if (first_id) |want| {
                if (mode == .newest) try testing.expectEqualStrings(want, id);
            } else first_id = id;
        }
        if (mode == .all) try testing.expectEqual(vs_count, shown_vs);
        if (mode == .newest and vs_count > 0) {
            try testing.expect(shown_vs > 0);
            for (profiles[shown.len..]) |profile| {
                try testing.expect(profile.hidden);
                try testing.expect(!std.mem.containsAtLeast(u8, profile.key, 1, first_id.?));
            }
        }
        if (std.testing.environ.containsConstant("NOCTTY_PRINT_VISUAL_STUDIO_PROFILES")) {
            std.debug.print("visual-studio-profiles = {s}: {d} shown, {d} hidden\n", .{ @tagName(mode), shown_vs, vs_count - shown_vs });
            for (profiles) |profile| {
                if (std.mem.startsWith(u8, profile.key, "vs:")) std.debug.print("  {s} {s}{s}\n", .{ profile.key, profile.label, if (profile.hidden) " (hidden)" else "" });
            }
        }
    }
}

test "a Visual Studio key resolves through the host's instances, hidden ones too" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var lookups: usize = 0;
    var wsl_probes: usize = 0;
    var wsl_lists: usize = 0;
    const Host = struct {
        base: TestReferenceHost,
        mode: VisualStudioProfiles,
        queries: *usize,
        answers: bool = true,
        /// What a partial answer (`answers` false) still lists.
        partial: []const visual_studio.Instance = &.{test_vs18},
        pub fn lookup(self: @This(), a: Allocator, exe: []const u8) !?[]u8 {
            return try self.base.lookup(a, exe);
        }
        pub fn gitBash(self: @This(), a: Allocator) !?[]u8 {
            return try self.base.gitBash(a);
        }
        pub fn sshExecutable(self: @This(), a: Allocator) !?[]u8 {
            return try self.base.sshExecutable(a);
        }
        pub fn get(self: @This(), a: Allocator, name: []const u8) Allocator.Error!?[]u8 {
            return try self.base.get(a, name);
        }
        pub fn visualStudio(self: @This(), a: Allocator, complete: *bool) ![]Profile {
            const instances: []const visual_studio.Instance = if (self.answers) &.{ test_vs18, test_vs2022 } else self.partial;
            return try testVsProfiles(a, self.mode, .x64, .{ .instances = instances, .complete = self.answers, .queries = self.queries }, .{ .paths = &test_vs_paths, .queries = self.queries }, complete);
        }
    };
    var queries: usize = 0;
    const base: TestReferenceHost = .{ .lookups = &lookups, .wsl_probes = &wsl_probes, .wsl_lists = &wsl_lists };
    const host: Host = .{ .base = base, .mode = .newest, .queries = &queries };
    for ([_][3][]const u8{
        .{ "vs:6bb7cfd9:cmd", "vs:6bb7cfd9:cmd", test_cmd },
        .{ "VS:6BB7CFD9:PWSH", "vs:6bb7cfd9:pwsh", test_pwsh },
        // Hidden under `newest`, and still a default profile.
        .{ "vs:486bb794:cmd", "vs:486bb794:cmd", test_cmd },
    }) |case| {
        var profile = (try resolveProfileReference(alloc, case[0], &.{}, host)).?;
        defer profile.deinit(alloc);
        try testing.expectEqualStrings(case[1], profile.key);
        try testing.expectEqualStrings(case[2], profile.command.direct[0]);
    }
    for ([_][]const u8{ "vs:", "vs:6bb7cfd9", "vs:6bb7cfd9:bash", "vs:00000000:cmd" }) |ref| {
        try testing.expect((try resolveProfileReference(alloc, ref, &.{}, host)) == null);
    }
    // `none`, and a host that cannot ask Visual Studio, name nothing.
    try testing.expect((try resolveProfileReference(alloc, "vs:6bb7cfd9:cmd", &.{}, Host{ .base = base, .mode = .none, .queries = &queries })) == null);
    try testing.expect((try resolveProfileReference(alloc, "vs:6bb7cfd9:cmd", &.{}, base)) == null);
    // A query that failed part way still resolves what it found, and does
    // not say the rest is absent.
    const partial: Host = .{ .base = base, .mode = .newest, .queries = &queries, .answers = false };
    var found = (try resolveProfileReference(alloc, "vs:6bb7cfd9:cmd", &.{}, partial)).?;
    found.deinit(alloc);
    try testing.expectError(error.VisualStudioUnavailable, resolveProfileReference(alloc, "vs:486bb794:cmd", &.{}, partial));
    try testing.expectEqual(@as(usize, 0), wsl_probes + wsl_lists);

    // `vs:newest:<shell>`: the newest instance (18.10 before 17.14) under
    // `newest` and `all`, as its concrete key; nothing under `none`.
    for ([_]VisualStudioProfiles{ .newest, .all }) |mode| {
        for ([_][2][]const u8{
            .{ "vs:newest:cmd", "vs:6bb7cfd9:cmd" },
            .{ "VS:Newest:PWSH", "vs:6bb7cfd9:pwsh" },
        }) |case| {
            var profile = (try resolveProfileReference(alloc, case[0], &.{}, Host{ .base = base, .mode = mode, .queries = &queries })).?;
            defer profile.deinit(alloc);
            try testing.expectEqualStrings(case[1], profile.key);
        }
    }
    for ([_][]const u8{ "vs:newest:cmd", "vs:newest:pwsh" }) |ref| {
        try testing.expect((try resolveProfileReference(alloc, ref, &.{}, Host{ .base = base, .mode = .none, .queries = &queries })) == null);
    }
    try testing.expect((try resolveProfileReference(alloc, "vs:newest:bash", &.{}, host)) == null);
    // A partial answer may lack the newest instance: `vs:newest` names
    // none, rather than an older instance that panes would then remember,
    // whether the newest came back (18) or not (2022 alone).
    for ([_][]const visual_studio.Instance{ &.{test_vs2022}, &.{test_vs18} }) |instances| {
        const lacking: Host = .{ .base = base, .mode = .newest, .queries = &queries, .answers = false, .partial = instances };
        for ([_][]const u8{ "vs:newest:cmd", "VS:NEWEST:PWSH" }) |ref| {
            try testing.expectError(error.VisualStudioUnavailable, resolveProfileReference(alloc, ref, &.{}, lacking));
        }
    }
    var older = (try resolveProfileReference(alloc, "vs:486bb794:cmd", &.{}, Host{ .base = base, .mode = .newest, .queries = &queries, .answers = false, .partial = &.{test_vs2022} })).?;
    older.deinit(alloc);
}

test "vs:newest skips an instance without that shell's script" {
    const testing = std.testing;
    const alloc = testing.allocator;
    // The newest instance (18) has no VsDevCmd.bat, only the DevShell module:
    // `vs:newest:cmd` is 2022's prompt, `vs:newest:pwsh` 18's PowerShell.
    var queries: usize = 0;
    const paths = [_][]const u8{
        test_vs18_root,
        test_vs18_root ++ "\\Common7\\Tools\\Microsoft.VisualStudio.DevShell.dll",
        test_vs2022_root,
        test_vs2022_root ++ "\\Common7\\Tools\\VsDevCmd.bat",
        test_vs2022_root ++ "\\Common7\\Tools\\Microsoft.VisualStudio.DevShell.dll",
    };
    for ([_]VisualStudioProfiles{ .newest, .all }) |mode| {
        const profiles = try testVsProfiles(alloc, mode, .x64, .{ .instances = &.{ test_vs18, test_vs2022 }, .queries = &queries }, .{ .paths = &paths, .queries = &queries }, null);
        defer deinitProfiles(alloc, profiles);
        const newest: NewestVisualStudio = .of(profiles);
        try testing.expectEqualStrings("vs:486bb794:cmd", newest.resolve("vs:newest:cmd").?);
        try testing.expectEqualStrings("vs:6bb7cfd9:pwsh", newest.resolve("vs:newest:pwsh").?);
        try testing.expect(newest.resolve("vs:6bb7cfd9:cmd") == null);
    }
    // No Visual Studio shell at all: they name nothing.
    try testing.expectEqualStrings("", (NewestVisualStudio{}).resolve("vs:newest:cmd").?);
    // Under `newest`, 2022 is the older instance: discovery hides both its
    // shells, its prompt too, though that is the newest prompt there is. A
    // `profile-hidden` that names it keeps it hidden by discovery as well.
    const profiles = try testVsProfiles(alloc, .newest, .x64, .{ .instances = &.{ test_vs18, test_vs2022 }, .queries = &queries }, .{ .paths = &paths, .queries = &queries }, null);
    defer deinitProfiles(alloc, profiles);
    arrangeProfiles(profiles, &.{}, &.{"vs:486bb794:cmd"});
    for (profiles) |profile| {
        if (!std.mem.eql(u8, profile.key, "vs:486bb794:cmd")) continue;
        try testing.expect(profile.newest_visual_studio);
        try testing.expect(profile.hidden and profile.hidden_by_discovery);
        // A copy keeps it.
        var copy = try profile.clone(alloc);
        defer copy.deinit(alloc);
        try testing.expect(copy.hidden_by_discovery);
        break;
    } else return error.TestExpectedProfile;
    for (profiles) |profile| {
        if (std.mem.eql(u8, profile.key, "vs:6bb7cfd9:pwsh")) try testing.expect(!profile.hidden and !profile.hidden_by_discovery);
    }
    // Under `all`, discovery hides none: one `profile-hidden` names is
    // hidden by that alone, which the Profiles page can show again.
    const every = try testVsProfiles(alloc, .all, .x64, .{ .instances = &.{ test_vs18, test_vs2022 }, .queries = &queries }, .{ .paths = &paths, .queries = &queries }, null);
    defer deinitProfiles(alloc, every);
    arrangeProfiles(every, &.{}, &.{"vs:486bb794:cmd"});
    var named = false;
    for (every) |profile| {
        try testing.expect(!profile.hidden_by_discovery);
        const hidden = std.mem.eql(u8, profile.key, "vs:486bb794:cmd");
        named = named or hidden;
        try testing.expectEqual(hidden, profile.hidden);
    }
    try testing.expect(named);
}

/// The profile that is the shell `defaultCommand` chose, so the picker's
/// starting selection names what a new tab really runs instead of the first
/// entry in the list (WSL, when it is installed). Null when the command is
/// none of the three shells it chooses between, or the list has no such profile.
pub fn profileIndexForDefaultCommand(profiles: []const Profile, command: Command) ?usize {
    if (command != .direct or command.direct.len == 0) return null;
    const base = std.fs.path.basename(command.direct[0]);
    const kind: ProfileKind = if (std.ascii.eqlIgnoreCase(base, "pwsh.exe"))
        .pwsh
    else if (std.ascii.eqlIgnoreCase(base, "powershell.exe"))
        .powershell
    else if (std.ascii.eqlIgnoreCase(base, "cmd.exe"))
        .cmd
    else
        return null;
    for (profiles, 0..) |profile, index| {
        if (profile.kind == kind) return index;
    }
    return null;
}

pub fn deinitProfiles(alloc: Allocator, profiles: []Profile) void {
    for (profiles) |*profile| profile.deinit(alloc);
    alloc.free(profiles);
}

/// Deep-copy `profiles` into `alloc` (a discovery that ran on another
/// thread allocates from its own allocator).
pub fn cloneProfiles(alloc: Allocator, profiles: []const Profile) ![]Profile {
    const out = try alloc.alloc(Profile, profiles.len);
    var copied: usize = 0;
    errdefer {
        for (out[0..copied]) |*profile| profile.deinit(alloc);
        alloc.free(out);
    }
    for (profiles, out) |src, *dst| {
        dst.* = try src.clone(alloc);
        copied += 1;
    }
    return out;
}

test "cloneProfiles copies every field into the target allocator" {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const src_alloc = arena.allocator();
    const argv = try src_alloc.alloc([:0]const u8, 2);
    argv[0] = try src_alloc.dupeSentinel(u8, "wsl.exe", 0);
    argv[1] = try src_alloc.dupeSentinel(u8, "-d", 0);
    const source = [_]Profile{
        .{ .kind = .pwsh, .key = "pwsh", .label = "PowerShell", .command = .{ .shell = try src_alloc.dupeSentinel(u8, "pwsh.exe", 0) } },
        .{ .kind = .wsl_distro, .key = "wsl:Ubuntu", .label = "Ubuntu", .palette_title = "WSL: Ubuntu", .command = .{ .direct = argv } },
    };
    const copy = try cloneProfiles(testing.allocator, &source);
    // Freeing the copy with the testing allocator proves nothing still
    // points into the arena.
    defer deinitProfiles(testing.allocator, copy);
    try testing.expectEqual(source.len, copy.len);
    for (source, copy) |a, b| {
        try testing.expectEqual(a.kind, b.kind);
        try testing.expectEqualStrings(a.key, b.key);
        try testing.expectEqualStrings(a.label, b.label);
        try testing.expect(a.key.ptr != b.key.ptr);
    }
    try testing.expectEqualStrings("WSL: Ubuntu", copy[1].palette_title.?);
    try testing.expectEqualStrings("-d", copy[1].command.direct[1]);
    try testing.expectEqualStrings("pwsh.exe", copy[0].command.shell);
}

test "cloneProfiles frees what it copied when an allocation fails" {
    const source = [_]Profile{
        .{ .kind = .pwsh, .key = "pwsh", .label = "PowerShell", .palette_title = "PS", .command = .{ .shell = "pwsh.exe" } },
        .{ .kind = .powershell, .key = "powershell", .label = "Windows PowerShell", .command = .{ .shell = "powershell.exe" } },
        .{ .kind = .wsl_distro, .key = "wsl:Ubuntu", .label = "Ubuntu", .command = .{ .direct = &.{ "wsl.exe", "-d", "Ubuntu" } } },
    };
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        const copy = cloneProfiles(failing.allocator(), &source) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        deinitProfiles(failing.allocator(), copy);
        break;
    }
}

pub fn shellIntegrationDiagnostic(kind: ProfileKind) ShellIntegrationDiagnostic {
    return switch (kind) {
        .wsl_default, .wsl_distro => .{
            .support = .shell_managed,
            .summary = switch (kind) {
                .wsl_default => "WSL default profile; shell integration depends on the Linux shell",
                .wsl_distro => "WSL distro profile; shell integration depends on the Linux shell",
                else => unreachable,
            },
            .next_step = wsl_shell_integration_next_step,
        },
        .pwsh => .{
            .support = .automatic,
            .summary = "PowerShell profile with automatic shell integration",
        },
        .powershell => .{
            .support = .automatic,
            .summary = "Windows PowerShell profile with automatic shell integration",
        },
        .git_bash => .{
            .support = .automatic,
            .summary = "Git Bash profile with automatic shell integration",
        },
        .cmd => .{
            .support = .automatic,
            .summary = "Command Prompt profile with PROMPT-based shell integration; Clink adds command-start/finish and exit-code marks",
        },
        .ssh => .{
            .support = .unavailable,
            .summary = "SSH profile; shell integration is disabled for remote sessions",
            .next_step = "Enable shell integration inside the remote shell's own startup files.",
        },
        .vs_dev_cmd => .{
            .support = .automatic,
            .summary = "Visual Studio Developer Command Prompt with PROMPT-based shell integration; Clink adds command-start/finish and exit-code marks",
        },
        .vs_dev_shell => .{
            .support = .automatic,
            .summary = "Visual Studio Developer PowerShell with automatic shell integration, loaded after Enter-VsDevShell",
        },
        .user => .{
            .support = .manual,
            .summary = "User profile; shell integration follows the program it runs",
            .next_step = "Start a shell noctty integrates (PowerShell, cmd, Git Bash) or enable integration in the program's own startup.",
        },
    };
}

/// `shellIntegrationDiagnostic` for one profile. A user profile can run
/// anything, so its diagnostic is the one of the shell its argv[0] names, as
/// the launch's own shell detection (`detectShell`) sees it.
pub fn profileShellIntegrationDiagnostic(alloc: Allocator, profile: *const Profile) Allocator.Error!ShellIntegrationDiagnostic {
    if (profile.kind != .user) return shellIntegrationDiagnostic(profile.kind);
    const shell = (try @import("../termio/shell_integration.zig").detectShell(alloc, profile.command)) orelse
        return shellIntegrationDiagnostic(.user);
    return switch (shell) {
        // A line in exactly the form of noctty's own Developer PowerShell
        // is integrated as that profile is.
        .powershell => if (profile.command == .direct and
            visual_studio.devShellPrelude(profile.command.direct) != null)
            shellIntegrationDiagnostic(.vs_dev_shell)
        else
            .{
                .support = .automatic,
                .summary = "User profile running PowerShell; automatic shell integration applies unless the line passes -Command or -File",
                .next_step = "A -Command or -File line runs without OSC 133 and OSC 7 marks, as in Windows Terminal.",
            },
        .cmd => shellIntegrationDiagnostic(.cmd),
        else => .{
            .support = .automatic,
            .summary = "User profile running a shell with automatic shell integration",
        },
    };
}

/// Config string quoting is removed before Command parsing. Recover a whole
/// executable path before splitting it, while preserving actual cmd strings.
/// The result may borrow command; new argv storage belongs to the arena.
pub fn executableCommand(alloc: Allocator, command: Command) !Command {
    if (builtin.os.tag != .windows or command == .direct) return command;
    const path = stripOuterQuotes(std.mem.trim(u8, command.shell, " \t"));
    if (!isWholeExecutablePath(path)) return command;
    const argv = try alloc.alloc([:0]const u8, 1);
    errdefer alloc.free(argv);
    argv[0] = try alloc.dupeSentinel(u8, path, 0);
    return .{ .direct = argv };
}

fn isWholeExecutablePath(path: []const u8) bool {
    // A relative executable is resolved against the pane's cwd by cmd, not
    // the app's cwd used by this probe and lpApplicationName. Keep that
    // existing contract, including drive-relative and root-relative values.
    if (!isDriveAbsolutePath(path)) return false;
    if (!isExeOrCom(std.fs.path.extension(path))) return false;
    // Screen these before querying attributes. A command value must not
    // introduce a network timeout on the terminal's startup path.
    if (!isOnLocalDrive(path)) return false;
    return windowsNonDirectoryPathExists(path);
}

/// Resolve a bare integration executable using the child's search environment.
/// Never consult the app's PATH or cwd, and never probe a network PATH entry.
/// A batch/script match keeps the caller on its original shell launch path.
pub fn lookupChildExecutable(alloc: Allocator, exe: []const u8, env: *const std.process.Environ.Map) !?[:0]const u8 {
    if (builtin.os.tag != .windows or exe.len == 0 or
        std.mem.indexOfAny(u8, exe, "\\/:") != null) return null;
    const path = env.get("PATH") orelse return null;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const found = searchPath(&buf, exe, path, env.get("PATHEXT"), false, acceptAnyPath) orelse return null;
    return try alloc.dupeSentinel(u8, found, 0);
}

fn acceptAnyPath(_: []const u8) bool {
    return true;
}

/// The first file `exe` names in the `path` list (`PATH` syntax), as a slice of
/// `buf`. Only absolute local-drive entries are searched: a relative entry
/// would mean the current directory, and a network or device entry could stall
/// the caller. `pathext` is `PATHEXT` and only matters when `exe` has no
/// extension. `accept` can refuse a file that exists, and then the search goes
/// on in the next directory.
fn searchPath(
    buf: *[std.fs.max_path_bytes]u8,
    exe: []const u8,
    path: []const u8,
    pathext: ?[]const u8,
    comptime discovery: bool,
    accept: anytype,
) ?[]const u8 {
    const error_mode = struct {
        extern "kernel32" fn SetThreadErrorMode(mode: u32, previous: ?*u32) callconv(.winapi) win32_types.BOOL;
    };
    var previous_mode: u32 = 0;
    const suppressed = error_mode.SetThreadErrorMode(0x0001 | 0x8000, &previous_mode) != 0;
    defer if (suppressed) {
        _ = error_mode.SetThreadErrorMode(previous_mode, null);
    };
    const extension = std.fs.path.extension(exe);
    var dirs = std.mem.splitScalar(u8, path, ';');
    dirs: while (dirs.next()) |raw_dir| {
        const dir = stripOuterQuotes(std.mem.trim(u8, raw_dir, " \t"));
        if (internal_os.path.isNetworkOrDevicePath(dir) or !isDriveAbsolutePath(dir)) continue;
        const drive_type = internal_os.windows_ext.driveTypeForLetter(dir[0]);
        if (drive_type == internal_os.windows_ext.DRIVE_REMOTE) continue;
        // Discovery never spins up removable/optical media on the UI thread.
        if (discovery and drive_type != internal_os.windows_ext.DRIVE_FIXED and
            drive_type != internal_os.windows_ext.DRIVE_RAMDISK) continue;
        if (discovery and !isLocalSearchDirectory(dir)) continue;
        var extensions = std.mem.splitScalar(u8, if (extension.len > 0) "" else pathext orelse ".COM;.EXE;.BAT;.CMD", ';');
        exts: while (extensions.next()) |raw_ext| {
            const ext = std.mem.trim(u8, raw_ext, " \t");
            if (extension.len == 0) {
                if (ext.len < 2 or ext[0] != '.') continue;
                // PATHEXT supplies suffixes, not paths or cmd syntax.
                for (ext[1..]) |c| if (!std.ascii.isAlphanumeric(c)) continue :exts;
            }
            const candidate = std.fmt.bufPrint(buf, "{s}\\{s}{s}", .{ dir, exe, ext }) catch continue;
            if (discovery) {
                const attributes = pathAttributes(candidate) orelse continue;
                if (attributes & win32_types.FILE_ATTRIBUTE_DIRECTORY != 0) continue;
            } else if (!windowsNonDirectoryPathExists(candidate)) continue;
            if (!isExeOrCom(if (extension.len > 0) extension else ext)) return null;
            if (!accept(candidate)) continue :dirs;
            return candidate;
        }
    }
    return null;
}

/// Disable cmd's implicit cwd executable search for the final shell wrapper.
/// Keep this in its environment: clearing it before the target immediately
/// restores cwd lookup. Explicit paths and PATH entries retain cmd semantics.
pub fn configureShellSearch(env: *std.process.Environ.Map, windows_cmd_shell: bool) !void {
    if (builtin.os.tag == .windows and windows_cmd_shell and
        env.get("NoDefaultCurrentDirectoryInExePath") == null)
        try env.put("NoDefaultCurrentDirectoryInExePath", "1");
}

test "PKG48 only shell wrappers receive the inherited cwd search guard" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("PATH", "relative;C:\\Tools!;%literal%");
    try configureShellSearch(&env, false);
    try std.testing.expect(env.get("NoDefaultCurrentDirectoryInExePath") == null);
    try configureShellSearch(&env, true);
    try std.testing.expectEqualStrings("1", env.get("NoDefaultCurrentDirectoryInExePath").?);
    inline for (.{ "user-value", "" }) |value| {
        try env.put("NoDefaultCurrentDirectoryInExePath", value);
        try configureShellSearch(&env, true);
        try std.testing.expectEqualStrings(value, env.get("NoDefaultCurrentDirectoryInExePath").?);
    }
    try std.testing.expectEqualStrings("relative;C:\\Tools!;%literal%", env.get("PATH").?);
}

/// App Execution Aliases are reparse points whose target cannot be opened
/// or stat'ed as an ordinary file. Query the path itself, accepting aliases.
/// Callers must screen network/device paths and remote drives first.
fn windowsNonDirectoryPathExists(path: []const u8) bool {
    // Explicit commands retain Windows link semantics, including Scoop's
    // current junction and paths with spaces. Only discovery refuses redirects.
    const path_w = prefixed_path.sliceToPrefixedFileW(path) catch return false;
    const attributes = win32_sys.GetFileAttributesW(path_w.span().ptr);
    if (attributes == windows.INVALID_FILE_ATTRIBUTES) return false;
    return attributes & win32_types.FILE_ATTRIBUTE_DIRECTORY == 0;
}

/// Open only the final object, refusing every reparse ancestor in the kernel.
/// FILE_OPEN_REPARSE_POINT lets us inspect a final Store alias without following
/// it. OBJ_DONT_REPARSE prevents even a metadata query from traversing an
/// ancestor link into a share or an unchecked redirect chain.
fn openPathNoRedirect(path: []const u8) ?windows.HANDLE {
    if (!isDriveAbsolutePath(path) or internal_os.path.isNetworkOrDevicePath(path)) return null;
    const drive_type = internal_os.windows_ext.driveTypeForLetter(path[0]);
    if (drive_type != internal_os.windows_ext.DRIVE_FIXED and drive_type != internal_os.windows_ext.DRIVE_RAMDISK) return null;
    var handle: windows.HANDLE = undefined;
    const status = ntOpenDontReparse(
        path,
        win32_types.FILE_READ_ATTRIBUTES | win32_types.SYNCHRONIZE,
        win32_types.FILE_OPEN_REPARSE_POINT | win32_types.FILE_SYNCHRONOUS_IO_NONALERT,
        &handle,
    ) orelse return null;
    return if (status == .SUCCESS) handle else null;
}

/// `NtCreateFile` opening the existing object at `path` with `access` and
/// `options`, under `OBJ_DONT_REPARSE`, so the kernel refuses to traverse a
/// link at any component. The caller screens `path` first. Null when `path`
/// cannot be named that way; otherwise the status, and on success `handle`
/// is open for the caller to close.
pub fn ntOpenDontReparse(
    path: []const u8,
    access: u32,
    options: windows.ULONG,
    handle: *windows.HANDLE,
) ?windows.NTSTATUS {
    return internal_os.local_path.ntCreateDontReparse(path, access, .OPEN, options, handle);
}

/// Attributes of the final object, with no ancestor or final link followed.
fn pathInfo(path: []const u8) ?win32_types.FILE_ATTRIBUTE_TAG_INFO {
    const handle = openPathNoRedirect(path) orelse return null;
    defer windows.CloseHandle(handle);
    var info: win32_types.FILE_ATTRIBUTE_TAG_INFO = undefined;
    var io: windows.IO_STATUS_BLOCK = undefined;
    if (windows.ntdll.NtQueryInformationFile(handle, &io, &info, @sizeOf(@TypeOf(info)), .AttributeTag) != .SUCCESS) return null;
    return info;
}

fn pathAttributes(path: []const u8) ?windows.DWORD {
    return (pathInfo(path) orelse return null).FileAttributes;
}

/// A file `CreateProcess` can start. Besides local data reparse tags, accept an App
/// Execution Alias whose package is installed: the Store's PowerShell and the
/// Python launcher put one on `PATH`, and an alias can stay behind after its
/// package is gone. Following a symlink or junction would open its target,
/// which can be on a network share, so those are not accepted.
/// The caller screens network and device paths first.
fn isLaunchableFile(path: []const u8) bool {
    const info = pathInfo(path) orelse return false;
    if (isLocalExecutableInfo(info)) return true;
    if (info.FileAttributes & win32_types.FILE_ATTRIBUTE_DIRECTORY != 0) return false;
    return appExecLinkTargetExists(path);
}

/// WOF compression and deduplication keep file data on the local volume.
/// Neither is a name redirect or a cloud placeholder that can fetch data.
fn isLocalExecutableInfo(info: win32_types.FILE_ATTRIBUTE_TAG_INFO) bool {
    if (info.FileAttributes & win32_types.FILE_ATTRIBUTE_DIRECTORY != 0) return false;
    return info.FileAttributes & win32_types.FILE_ATTRIBUTE_REPARSE_POINT == 0 or
        info.ReparseTag == 0x80000017 or info.ReparseTag == 0x80000013;
}

/// The reparse data of the open reparse point `handle`, as the slice of `buf`
/// the call filled, or null.
fn readReparseData(handle: windows.HANDLE, buf: []align(4) u8) ?[]const u8 {
    var returned: windows.DWORD = 0;
    if (internal_os.windows_ext.DeviceIoControl(
        handle,
        win32_types.FSCTL_GET_REPARSE_POINT,
        null,
        0,
        buf.ptr,
        @intCast(buf.len),
        &returned,
        null,
    ) == 0) return null;
    return buf[0..@min(returned, buf.len)];
}

/// Only ordinary local folders are searched. Reparse ancestors are rejected
/// by openPathNoRedirect; final folder links and cloud placeholders are skipped.
fn isLocalSearchDirectory(dir: []const u8) bool {
    const attributes = pathAttributes(dir) orelse return false;
    return attributes & win32_types.FILE_ATTRIBUTE_DIRECTORY != 0 and
        attributes & win32_types.FILE_ATTRIBUTE_REPARSE_POINT == 0;
}

const IO_REPARSE_TAG_APPEXECLINK: u32 = 0x8000001b;

/// Whether the alias at `path` points at a file that exists. Reads the alias's
/// reparse data and never launches it (an alias to a missing package can open
/// the Store).
fn appExecLinkTargetExists(path: []const u8) bool {
    const handle = openPathNoRedirect(path) orelse return false;
    defer windows.CloseHandle(handle);
    var target_buf: AppExecLinkTargetBuf = undefined;
    const target = (readAppExecLinkTarget(handle, &target_buf) catch return false) orelse return false;
    // A local file only; the screen is the one for any path a program reports.
    if (!isOnLocalDrive(target)) return false;
    return isLocalExecutableInfo(pathInfo(target) orelse return false);
}

/// Room for the longest alias target `readAppExecLinkTarget` reads, as UTF-8.
const AppExecLinkTargetBuf = [3 * app_exec_link_target_max]u8;
const app_exec_link_target_max = 1024;

/// The target of the App Execution Alias open at `handle`, as UTF-8 in `buf`,
/// or null when the reparse data is not such an alias (see `appExecLinkTarget`).
/// A target that is not valid UTF-16 is an error.
fn readAppExecLinkTarget(handle: windows.HANDLE, buf: *AppExecLinkTargetBuf) std.unicode.Utf16LeToUtf8Error!?[]const u8 {
    var data: [windows.MAXIMUM_REPARSE_DATA_BUFFER_SIZE]u8 align(4) = @splat(0);
    const record = readReparseData(handle, &data) orelse return null;
    var target_w: [app_exec_link_target_max]u16 = undefined;
    const target_len = appExecLinkTarget(record, &target_w) orelse return null;
    const target_end = try std.unicode.utf16LeToUtf8(buf, target_w[0..target_len]);
    return buf[0..target_end];
}

/// The target of an App Execution Alias, copied as UTF-16 into `out`, from the
/// output of `FSCTL_GET_REPARSE_POINT`: the reparse header (tag, data length,
/// reserved), a version `3`, and four NUL-terminated UTF-16 strings, namely
/// the package family name, the AppUserModelID, the target path and the
/// application type. Layout as read from the aliases of installed packages
/// (the same one libuv reads). Returns the length of the target, or null for
/// any other tag, a version, or a record that is not exactly those four
/// strings: the buffer is zeroed before the call, so a length header that
/// claims more than the call returned reads as empty strings and fails here.
fn appExecLinkTarget(data: []const u8, out: []u16) ?usize {
    if (data.len < 12 or std.mem.readInt(u32, data[0..4], .little) != IO_REPARSE_TAG_APPEXECLINK) return null;
    const end = 8 + @as(usize, std.mem.readInt(u16, data[4..6], .little));
    if (end > data.len or end < 12 or std.mem.readInt(u32, data[8..12], .little) != 3) return null;
    const strings = data[12..end];
    var index: usize = 0;
    var start: usize = 0;
    var fields: usize = 0;
    var target: []const u8 = &.{};
    while (index + 2 <= strings.len and fields < 4) : (index += 2) {
        if (strings[index] != 0 or strings[index + 1] != 0) continue;
        if (fields == 2) target = strings[start..index];
        fields += 1;
        start = index + 2;
    }
    if (fields != 4 or start != strings.len or target.len == 0 or target.len / 2 > out.len) return null;
    for (0..target.len / 2) |i| out[i] = std.mem.readInt(u16, target[2 * i ..][0..2], .little);
    return target.len / 2;
}

test "PKG08 round2 child executable lookup respects PATHEXT and local PATH" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "nu.exe", .data = "exe" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "nu.com", .data = "com" });
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    var env = std.process.Environ.Map.init(alloc);
    try env.put("PATH", try std.fmt.allocPrint(alloc, "relative;;\\\\server\\share;\\??\\UNC\\server\\share;\"{s}\"", .{dir}));
    try env.put("PATHEXT", ".com;.exe");
    try std.testing.expectEqualStrings(try tmp.dir.realPathFileAlloc(std.testing.io, "nu.com", alloc), (try lookupChildExecutable(alloc, "nu", &env)).?);
    try env.put("PATHEXT", ".exe;.com");
    try std.testing.expectEqualStrings(try tmp.dir.realPathFileAlloc(std.testing.io, "nu.exe", alloc), (try lookupChildExecutable(alloc, "nu", &env)).?);
    // An explicit extension is looked up exactly, regardless of PATHEXT.
    try env.put("PATHEXT", ".com");
    try std.testing.expectEqualStrings(try tmp.dir.realPathFileAlloc(std.testing.io, "nu.exe", alloc), (try lookupChildExecutable(alloc, "nu.exe", &env)).?);
    // Preserve a cmd/batch wrapper that wins PATHEXT instead of skipping it.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "nu.cmd", .data = "wrapper" });
    try env.put("PATHEXT", ".cmd;.exe");
    try std.testing.expect(try lookupChildExecutable(alloc, "nu", &env) == null);
    try std.testing.expect(try lookupChildExecutable(alloc, "missing", &env) == null);
    try tmp.dir.createDir(std.testing.io, "directory.exe", .default_dir);
    try std.testing.expect(try lookupChildExecutable(alloc, "directory.exe", &env) == null);
    for ([_][]const u8{ "C:nu", ".\\nu", "\\nu", "\\\\server\\nu" }) |value|
        try std.testing.expect(try lookupChildExecutable(alloc, value, &env) == null);
}

test "PKG08 round3 child lookup accepts a real App Execution Alias" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var host_env = try std.testing.environ.createMap(alloc);
    const local_app_data = host_env.get("LOCALAPPDATA") orelse return error.SkipZigTest;
    const dir = try std.fs.path.join(alloc, &.{ local_app_data, "Microsoft", "WindowsApps" });
    if (internal_os.path.isNetworkOrDevicePath(dir) or
        dir.len < 3 or dir[1] != ':' or
        internal_os.windows_ext.driveTypeForLetter(dir[0]) == internal_os.windows_ext.DRIVE_REMOTE)
        return error.SkipZigTest;
    var env = std.process.Environ.Map.init(alloc);
    try env.put("PATH", dir);
    try env.put("PATHEXT", ".EXE");
    // These aliases are installed by Store PowerShell or the Windows Python
    // launcher. Do not launch them: an unconfigured alias can open the Store.
    for ([_][]const u8{ "pwsh.exe", "python.exe", "python3.exe" }) |name| {
        const path = try std.fs.path.join(alloc, &.{ dir, name });
        const attributes = win32_sys.getFileAttributes(path) catch continue;
        if (attributes & win32_types.FILE_ATTRIBUTE_REPARSE_POINT == 0 or
            attributes & win32_types.FILE_ATTRIBUTE_DIRECTORY != 0) continue;
        const result = try lookupChildExecutable(alloc, name, &env);
        try std.testing.expect(result != null);
        try std.testing.expectEqualStrings(path, result.?);
        const normalized = try executableCommand(alloc, .{ .shell = try alloc.dupeSentinel(u8, path, 0) });
        try std.testing.expect(normalized == .direct);
        try std.testing.expectEqualStrings(path, normalized.direct[0]);
        return;
    }
    return error.SkipZigTest;
}

test "PKG08 whole executable path with spaces launches directly" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "PowerShell 7", .default_dir);
    const exe = try tmp.dir.createFile(std.testing.io, "PowerShell 7/pwsh.exe", .{});
    exe.close(std.testing.io);
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "PowerShell 7/pwsh.exe", alloc);
    const input: Command = .{ .shell = try alloc.dupeSentinel(u8, path, 0) };
    const result = try prepareCommandWithLookup(std.testing.allocator, input, null, false, false, lookupExecutable);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(result == .direct);
    try std.testing.expectEqual(@as(usize, 1), result.direct.len);
    try std.testing.expectEqualStrings(path, result.direct[0]);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "PowerShell 7/wsl.exe", .data = "" });
    const wsl = try tmp.dir.realPathFileAlloc(std.testing.io, "PowerShell 7/wsl.exe", alloc);
    try std.testing.expect(isWslLaunch(.{ .shell = try alloc.dupeSentinel(u8, wsl, 0) }));
    try std.testing.expect(!isWslLaunch(.{ .shell = "wsl.exe -d Ubuntu" }));
    try std.testing.expect(!isWslLaunch(.{ .shell = "relative\\wsl.exe" }));

    const current = try std.process.currentPathAlloc(std.testing.io, alloc);
    const relative = try std.fs.path.relativeAlloc(alloc, current, null, current, path);
    const relative_input: Command = .{ .shell = try alloc.dupeSentinel(u8, relative, 0) };
    const preserved = try executableCommand(alloc, relative_input);
    try std.testing.expect(preserved == .shell);
    try std.testing.expectEqualStrings(relative, preserved.shell);
    for ([_][:0]const u8{ "C:pwsh.exe", "\\pwsh.exe", "\\\\server\\share\\pwsh.exe" }) |value| {
        try std.testing.expect((try executableCommand(alloc, .{ .shell = value })) == .shell);
    }
}

/// Prepare a command for Windows spawning. This applies the guarded UTF-8
/// preamble to payload-free cmd launches and translates WSL working
/// directories into `wsl.exe --cd ...` without paying a shell trampoline cost.
pub fn prepareCommand(
    alloc: Allocator,
    command: Command,
    cwd: ?[]const u8,
    working_directory_home: bool,
    utf8_console: bool,
) !Command {
    return try prepareCommandWithLookup(
        alloc,
        command,
        cwd,
        working_directory_home,
        utf8_console,
        lookupExecutable,
    );
}

/// Determine a safe Windows host cwd for launching a command. This is
/// primarily needed for WSL, where the terminal cwd may be a WSL path or
/// `home` while CreateProcess still requires a Windows-local directory.
pub fn spawnCwd(
    alloc: Allocator,
    cwd: ?[]const u8,
    working_directory_home: bool,
) !?[]const u8 {
    if (cwd) |v| {
        if (isWindowsUriPath(v)) return try uriPathToWindows(alloc, v);
        if (isDriveAbsolutePath(v)) return try alloc.dupe(u8, v);
        if (isWslPath(v)) return try defaultWindowsHome(alloc);
        return try defaultWindowsHome(alloc);
    }

    _ = working_directory_home;
    return try defaultWindowsHome(alloc);
}

/// Determine a safe shell-visible PWD for Windows launches.
///
/// Non-WSL shells should only receive native Windows paths. WSL launches can
/// receive normalized WSL-style paths or the home sentinel. Obviously invalid
/// Windows cwd values such as `\\` are dropped entirely.
pub fn shellPwd(
    alloc: Allocator,
    cwd: ?[]const u8,
    is_wsl: bool,
) !?[]const u8 {
    const value = cwd orelse return null;

    const result: ?[]const u8 = result: {
        if (isWindowsUriPath(value)) break :result try uriPathToWindows(alloc, value);
        if (isDriveAbsolutePath(value)) break :result try alloc.dupe(u8, value);
        if (!is_wsl) break :result null;
        if (std.mem.eql(u8, value, "~")) break :result try alloc.dupe(u8, value);
        if (isWslPath(value)) break :result try normalizeWslPath(alloc, value);
        log.warn("dropping unsupported windows shell pwd cwd={f} is_wsl={}", .{ internal_os.redact.bytes(value), is_wsl });
        break :result null;
    };
    if (result) |path| {
        if (!isSafeWindowsPath(path)) {
            log.warn("dropping windows shell pwd with unsafe path bytes len={}", .{path.len});
            alloc.free(path);
            return null;
        }
    }
    return result;
}

/// Determine a safe CreateProcess cwd for Windows launches while preserving
/// inherit semantics when the caller did not request a specific cwd.
pub fn safeCurrentDirectory(
    alloc: Allocator,
    cwd: ?[]const u8,
    working_directory_home: bool,
    is_wsl: bool,
) !?[]const u8 {
    const current = try currentWindowsDirectory(alloc);

    const result = try safeCurrentDirectoryWithCurrent(
        alloc,
        cwd,
        working_directory_home,
        is_wsl,
        current,
    );
    if (result) |path| {
        if (!isSafeWindowsPath(path)) {
            log.warn("dropping windows current directory with unsafe path bytes len={}", .{path.len});
            alloc.free(path);
            return null;
        }
    }
    return result;
}

/// Takes ownership of `current` and frees it on every path.
fn safeCurrentDirectoryWithCurrent(
    alloc: Allocator,
    cwd: ?[]const u8,
    working_directory_home: bool,
    is_wsl: bool,
    current: ?[]const u8,
) !?[]const u8 {
    defer if (current) |value| alloc.free(value);

    if (cwd) |value| {
        if (isWindowsUriPath(value)) return try uriPathToWindows(alloc, value);
        if (isDriveAbsolutePath(value)) return try alloc.dupe(u8, value);
        if (is_wsl or isWslPath(value) or isObviouslyInvalidWindowsCurrentDirectory(value)) {
            log.warn("falling back to windows home for unsafe cwd cwd={f} is_wsl={}", .{ internal_os.redact.bytes(value), is_wsl });
            return try defaultWindowsHome(alloc);
        }

        log.warn("falling back to windows home for unsupported cwd cwd={f} is_wsl={}", .{ internal_os.redact.bytes(value), is_wsl });
        return try defaultWindowsHome(alloc);
    }

    if (current) |value| {
        if (isDriveAbsolutePath(value)) return try alloc.dupe(u8, value);
        if (isWindowsUriPath(value)) return try uriPathToWindows(alloc, value);
        if (isObviouslyInvalidWindowsCurrentDirectory(value)) {
            log.warn("falling back to windows home for inherited unsafe cwd cwd={f} is_wsl={}", .{ internal_os.redact.bytes(value), is_wsl });
            return try defaultWindowsHome(alloc);
        }

        log.warn("using inherited windows cwd cwd={f} is_wsl={}", .{ internal_os.redact.bytes(value), is_wsl });
        return try alloc.dupe(u8, value);
    }

    if (working_directory_home or is_wsl) return try defaultWindowsHome(alloc);
    return null;
}

fn currentWindowsDirectory(alloc: Allocator) !?[]const u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = std.process.currentPath(global.io(), &buf) catch |err| {
        log.warn("failed to read current windows cwd err={}", .{err});
        return null;
    };
    return try alloc.dupe(u8, buf[0..len]);
}

fn prepareCommandWithLookup(
    alloc: Allocator,
    command_: Command,
    cwd: ?[]const u8,
    working_directory_home: bool,
    utf8_console: bool,
    lookup: anytype,
) !Command {
    return try prepareCommandWithHost(
        alloc,
        command_,
        cwd,
        working_directory_home,
        utf8_console,
        lookup,
        DefaultShellHost,
    );
}

/// `prepareCommandWithLookup` with the machine that names the system
/// directory (`Host.systemPath`) passed in, for the cmd preamble's `chcp`.
fn prepareCommandWithHost(
    alloc: Allocator,
    command_: Command,
    cwd: ?[]const u8,
    working_directory_home: bool,
    utf8_console: bool,
    lookup: anytype,
    comptime Host: type,
) !Command {
    const command = try executableCommand(alloc, command_);
    defer if (command_ == .shell and command == .direct) command.deinit(alloc);
    if (utf8_console) {
        if (try prepareCmdUtf8(alloc, command, Host)) |prepared| return prepared;
    }

    if (!isWslCommand(command)) return try command.clone(alloc);

    const target_cwd: ?[]const u8 = cwd_: {
        if (cwd) |v| break :cwd_ try pathToWsl(alloc, v);
        // Home is also where a pane starts when nobody chose a directory,
        // so the one the command line itself names wins over it.
        if (working_directory_home and !wslNamesDirectory(command)) break :cwd_ try alloc.dupe(u8, "~");
        break :cwd_ null;
    };
    defer if (target_cwd) |v| alloc.free(v);

    return switch (command) {
        .direct => |argv| try prepareWslDirect(alloc, argv, target_cwd, lookup),

        // We only auto-rewrite WSL direct launches. A shell command is assumed
        // to be user-authored and remains untouched.
        .shell => try command.clone(alloc),
    };
}

/// The silent code-page switch we run before an interactive Command Prompt
/// draws its first prompt: `<system directory>\chcp.com 65001 >nul`. `chcp`
/// is idempotent, so this is a no-op when the console already uses code page
/// 65001.
///
/// `chcp` is named by its absolute path. cmd finds a bare name in a `/K`
/// command with its own search, the current folder first, and a pane starts
/// in a folder a program reported (OSC 7, OSC 9;9), so a `chcp.cmd` in a
/// cloned repository would run. `NoDefaultCurrentDirectoryInExePath` does not
/// help: `configureShellSearch` sets it only for the `cmd /C` wrapper, and an
/// interactive Command Prompt keeps cmd's own search for the user.
///
/// Null (no preamble) when the system directory is unknown, or when its path
/// would need quoting inside the `/K` command: cmd strips the quotes around
/// a `/K` command that holds `>`, so a quoted path would split at a space,
/// and `%`, `!`, `^` and the like would be read as cmd syntax.
fn cmdUtf8Preamble(alloc: Allocator, comptime Host: type) !?[]u8 {
    const chcp = (try Host.systemPath(alloc, "chcp.com")) orelse return null;
    defer alloc.free(chcp);
    if (!isPlainCmdPath(chcp)) return null;
    return try std.fmt.allocPrint(alloc, "{s} 65001 >nul", .{chcp});
}

/// Whether `path` is a drive-absolute `X:\...` path cmd reads as one word, as
/// it is. Only letters, digits, non-ASCII text and `\ . _ - ~ $ # ' { }` pass
/// after the drive, so a space, a quote, a control byte and every character
/// cmd treats as syntax or as a separator (`& | < > ^ ( ) % ! , ; = @ / +`)
/// fail.
fn isPlainCmdPath(path: []const u8) bool {
    if (path.len < 3 or !std.ascii.isAlphabetic(path[0]) or
        path[1] != ':' or path[2] != '\\') return false;
    for (path[2..]) |c| {
        if (std.ascii.isAlphanumeric(c) or c >= 0x80) continue;
        if (std.mem.indexOfScalar(u8, "\\._-~$#'{}", c) == null) return false;
    }
    return true;
}

/// Build the UTF-8 preamble form of a `cmd.exe` launch, or `null` when the
/// launch must be left byte-for-byte unchanged.
///
/// Only an interactive Command Prompt that carries no command payload of its
/// own is rewritten. Non-payload switches (`/d`, `/q`, `/v:on`, ...) are kept
/// in their original order and `/K "<system directory>\chcp.com 65001 >nul"`
/// is appended after them (`cmdUtf8Preamble`; no preamble when it is null).
fn prepareCmdUtf8(alloc: Allocator, command: Command, comptime Host: type) !?Command {
    var arg_iter = try command.argIterator(alloc);
    defer arg_iter.deinit();

    var args: std.ArrayList([]const u8) = .empty;
    defer args.deinit(alloc);

    const argv0 = arg_iter.next() orelse return null;
    if (!isExecutableName(argv0, "cmd") and
        !isExecutableName(argv0, "cmd.exe")) return null;
    try args.append(alloc, argv0);

    while (arg_iter.next()) |arg| {
        if (classifyCmdArg(arg) == .unsupported) return null;
        try args.append(alloc, arg);
    }

    const preamble = (try cmdUtf8Preamble(alloc, Host)) orelse {
        log.warn("skipping the cmd UTF-8 preamble: no plain system path for chcp", .{});
        return null;
    };
    defer alloc.free(preamble);
    try args.append(alloc, "/K");
    try args.append(alloc, preamble);
    return try directCommand(alloc, args.items);
}

const CmdArg = enum {
    /// A switch run carrying only non-payload options. Safe to preserve and
    /// to append our own `/K` after.
    option,

    /// A command payload switch or a token we don't recognize. The launch is
    /// left untouched.
    unsupported,
};

/// Classify one `cmd.exe` argument.
///
/// `cmd.exe` only treats `/` as a switch prefix (`-c` is a positional), and it
/// accepts fused switch runs such as `/d/q/c` and `/v:on/c`, so a run has to be
/// walked to the end before it can be called payload-free.
fn classifyCmdArg(arg: []const u8) CmdArg {
    if (arg.len < 2 or arg[0] != '/') return .unsupported;

    var i: usize = 0;
    while (i < arg.len) {
        // A fused run repeats the `/` separator: `/d/q/v:on`.
        if (arg[i] == '/') {
            i += 1;
            if (i >= arg.len) return .unsupported;
        }

        switch (std.ascii.toLower(arg[i])) {
            // `/c` and `/r` run a command and terminate; `/k` runs a command
            // and stays interactive. All three carry the user's own payload,
            // which we never touch.
            'c', 'r', 'k' => return .unsupported,

            // Valueless options: ANSI/Unicode piped output, quiet echo,
            // AutoRun suppression, and quoting mode. `/x` and `/y` are the
            // OS/2-compatibility spellings of `/e:on` and `/e:off`, which
            // `cmd /?` documents and which take no value.
            'a', 'u', 'q', 'd', 's', 'x', 'y' => i += 1,

            // `/e:on`, `/f:off`, `/v:on`.
            'e', 'f', 'v' => {
                i += 1;
                if (i >= arg.len or arg[i] != ':') return .unsupported;
                i += 1;
                if (asciiStartsWithIgnoreCase(arg[i..], "off")) {
                    i += "off".len;
                } else if (asciiStartsWithIgnoreCase(arg[i..], "on")) {
                    i += "on".len;
                } else return .unsupported;
            },

            // `/t:fg` takes one or two hex color digits.
            't' => {
                i += 1;
                if (i >= arg.len or arg[i] != ':') return .unsupported;
                i += 1;
                var digits: usize = 0;
                while (digits < 2 and i < arg.len and std.ascii.isHex(arg[i])) {
                    i += 1;
                    digits += 1;
                }
                if (digits == 0) return .unsupported;
            },

            else => return .unsupported,
        }

        // A run either ends here or continues with another `/`. Anything else
        // is a fused payload such as `/cecho hi`.
        if (i < arg.len and arg[i] != '/') return .unsupported;
    }

    return .option;
}

/// Before executableCommand runs, a command may still be a single path
/// in shell form. Do not treat a cmd line with arguments as direct WSL.
pub fn isWslLaunch(command: Command) bool {
    if (command == .direct) return isWslCommand(command);
    if (builtin.os.tag != .windows) return false;
    const path = stripOuterQuotes(std.mem.trim(u8, command.shell, " \t"));
    return isExecutableName(path, "wsl.exe") and isWholeExecutablePath(path);
}

pub fn isWslCommand(command: Command) bool {
    return switch (command) {
        .direct => |argv| isWslArgv(argv),
        .shell => false,
    };
}

pub fn isWslArgv(argv: []const []const u8) bool {
    if (argv.len == 0) return false;
    return isExecutableName(argv[0], "wsl") or isExecutableName(argv[0], "wsl.exe");
}

pub const isWslPath = internal_os.path.isWslPath;

/// Translate a Windows or WSL-style path into a WSL path. Returns `null` for
/// paths we can't confidently map.
pub fn pathToWsl(alloc: Allocator, path: []const u8) !?[]const u8 {
    if (path.len == 0) return null;
    if (isWindowsUriPath(path)) return try pathToWsl(alloc, path[1..]);
    if (isUncUriPath(path)) return try pathToWsl(alloc, path[1..]);
    if (isWslPath(path)) return try normalizeWslPath(alloc, path);

    if (!isDriveAbsolutePath(path)) return null;

    const rest = trimLeadingSeparators(path[2..]);
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(alloc);

    try buf.appendSlice(alloc, "/mnt/");
    try buf.append(alloc, std.ascii.toLower(path[0]));
    if (rest.len == 0) {
        return try buf.toOwnedSlice(alloc);
    }

    try buf.append(alloc, '/');
    try appendNormalizedPath(&buf, alloc, rest);
    return try buf.toOwnedSlice(alloc);
}

/// Machine lookups return owned paths or null, and fail only on allocation.
/// Discovery requires guarded metadata; the final cmd fallback uses the system
/// path even when that metadata is unavailable, avoiding a current-dir search.
const DefaultShellHost = struct {
    /// `pwsh.exe` on the process's `PATH`.
    fn findPwsh(alloc: Allocator) !?[]u8 {
        return try lookupExecutable(alloc, "pwsh.exe");
    }

    /// `relative` below the Windows system directory. The built-in shells are
    /// taken from there, not from `PATH`, so a `powershell.exe` or `cmd.exe`
    /// placed earlier on `PATH` does not become the default shell.
    fn systemShell(alloc: Allocator, relative: []const u8) !?[]u8 {
        const path = (try systemPath(alloc, relative)) orelse return null;
        if (isLaunchableFile(path)) return path;
        alloc.free(path);
        return null;
    }

    fn systemPath(alloc: Allocator, relative: []const u8) !?[]u8 {
        if (builtin.os.tag != .windows) return null;
        var buf: [windows.MAX_PATH:0]u16 = undefined;
        const len = win32_sys.GetSystemDirectoryW(&buf, buf.len);
        if (len == 0 or len >= buf.len) return null;
        const dir = std.unicode.utf16LeToUtf8Alloc(alloc, buf[0..len]) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        defer alloc.free(dir);
        return try std.fs.path.join(alloc, &.{ dir, relative });
    }
};

const windows_powershell_relative = "WindowsPowerShell\\v1.0\\powershell.exe";

fn defaultCommandWithHost(alloc: Allocator, comptime Host: type) !Command {
    if (try Host.findPwsh(alloc)) |path| {
        defer alloc.free(path);
        return try directCommand(alloc, &.{path});
    }
    if (try Host.systemShell(alloc, windows_powershell_relative)) |path| {
        defer alloc.free(path);
        return try directCommand(alloc, &.{path});
    }
    return try commandPromptWithHost(alloc, Host, &.{});
}

fn commandPromptWithHost(alloc: Allocator, comptime Host: type, switches: []const []const u8) !Command {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(alloc);
    const found = (try Host.systemShell(alloc, "cmd.exe")) orelse
        try Host.systemPath(alloc, "cmd.exe");
    defer if (found) |path| alloc.free(path);
    // Only an unavailable system directory leaves a bare-name fallback.
    try argv.append(alloc, found orelse "cmd.exe");
    try argv.appendSlice(alloc, switches);
    return try directCommand(alloc, argv.items);
}

fn listProfilesWithLookupAndProbeAndWslList(
    alloc: Allocator,
    lookup: anytype,
    probe: anytype,
    list_wsl: anytype,
) ![]Profile {
    return try listProfilesWithLookupAndProbeAndWslListAndOrder(
        alloc,
        lookup,
        probe,
        list_wsl,
        null,
        null,
    );
}

fn listProfilesWithLookupAndProbeAndWslListAndOrder(
    alloc: Allocator,
    lookup: anytype,
    probe: anytype,
    list_wsl: anytype,
    order_hint: ?[]const u8,
    complete: ?*bool,
) ![]Profile {
    var profiles: std.ArrayList(Profile) = .empty;
    errdefer {
        for (profiles.items) |*profile| profile.deinit(alloc);
        profiles.deinit(alloc);
    }

    if (try lookup(alloc, "wsl.exe")) |path| {
        defer alloc.free(path);

        const wsl_ready = try probe(alloc, path);
        if (!wsl_ready) {
            if (complete) |value| value.* = false;
        } else {
            try appendProfile(
                alloc,
                &profiles,
                .wsl_default,
                "wsl-default",
                "WSL (Default)",
                &.{path},
            );

            // The default distribution starts without the list. A list that
            // fails or comes late (`WslListTimeout`, `WslListFailed`) costs
            // the distributions and marks the discovery incomplete, so it is
            // retried; it must not cost every other profile.
            const distros: []const []u8 = list_wsl(alloc, path) catch |err| failed: {
                const any: anyerror = err;
                if (any == error.OutOfMemory) return err;
                if (complete) |value| value.* = false;
                break :failed &.{};
            };
            defer deinitOwnedStringList(alloc, distros);

            for (distros) |distro| {
                const key = try std.fmt.allocPrint(alloc, "wsl:{s}", .{distro});
                defer alloc.free(key);
                const label = try std.fmt.allocPrint(alloc, "WSL: {s}", .{distro});
                defer alloc.free(label);
                try appendProfile(
                    alloc,
                    &profiles,
                    .wsl_distro,
                    key,
                    label,
                    &.{ path, "-d", distro },
                );
            }
        }
    }

    try appendProfileIfFound(alloc, &profiles, lookup, .pwsh, "pwsh.exe", "PowerShell");
    try appendProfileIfFound(alloc, &profiles, lookup, .powershell, "powershell.exe", "Windows PowerShell");

    if (try lookupGitBash(alloc, lookup)) |path| {
        defer alloc.free(path);
        try appendProfile(
            alloc,
            &profiles,
            .git_bash,
            "git-bash",
            "Git Bash",
            &.{ path, "--login", "-i" },
        );
    }

    try appendProfileIfFound(alloc, &profiles, lookup, .cmd, "cmd.exe", "Command Prompt");

    if (order_hint) |hint| applyProfileOrderHint(profiles.items, hint);

    return try profiles.toOwnedSlice(alloc);
}

fn appendProfileIfFound(
    alloc: Allocator,
    profiles: *std.ArrayList(Profile),
    lookup: anytype,
    kind: ProfileKind,
    exe: []const u8,
    label: []const u8,
) !void {
    if (try lookup(alloc, exe)) |path| {
        defer alloc.free(path);
        try appendProfile(alloc, profiles, kind, exe, label, &.{path});
    }
}

fn appendProfile(
    alloc: Allocator,
    profiles: *std.ArrayList(Profile),
    kind: ProfileKind,
    key: []const u8,
    label: []const u8,
    argv: []const []const u8,
) !void {
    var profile = try makeProfile(alloc, kind, key, label, argv);
    errdefer profile.deinit(alloc);
    try profiles.append(alloc, profile);
}

fn makeProfile(
    alloc: Allocator,
    kind: ProfileKind,
    key: []const u8,
    label: []const u8,
    argv: []const []const u8,
) !Profile {
    const owned_key = try alloc.dupe(u8, key);
    errdefer alloc.free(owned_key);
    const owned_label = try alloc.dupe(u8, label);
    errdefer alloc.free(owned_label);
    return .{
        .kind = kind,
        .key = owned_key,
        .label = owned_label,
        .command = try directCommand(alloc, argv),
    };
}

fn appendSshProfiles(
    alloc: Allocator,
    shell_profiles: []Profile,
    hosts: []const windows_ssh_hosts.Host,
    ssh_path: []const u8,
) ![]Profile {
    var profiles: std.ArrayList(Profile) = .empty;
    profiles.ensureTotalCapacity(alloc, shell_profiles.len + hosts.len) catch |err| {
        deinitProfiles(alloc, shell_profiles);
        return err;
    };
    profiles.appendSliceAssumeCapacity(shell_profiles);
    alloc.free(shell_profiles);
    errdefer deinitProfileList(alloc, &profiles);

    for (hosts) |host| {
        const key = try std.fmt.allocPrint(alloc, "ssh:{s}", .{host.alias});
        defer alloc.free(key);
        const label = try std.fmt.allocPrint(alloc, "SSH: {s}", .{host.alias});
        defer alloc.free(label);
        const palette_title = try std.fmt.allocPrint(alloc, "Connect to {s}", .{host.alias});
        defer alloc.free(palette_title);
        try appendProfile(
            alloc,
            &profiles,
            .ssh,
            key,
            label,
            &.{ ssh_path, host.alias },
        );
        profiles.items[profiles.items.len - 1].palette_title = try alloc.dupe(u8, palette_title);
    }

    return try profiles.toOwnedSlice(alloc);
}

fn resolveSshExecutable(alloc: Allocator, lookup: anytype, access: anytype) !?[]u8 {
    const path_result = lookup(alloc, "ssh.exe") catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => null,
    };
    if (path_result) |path| return path;

    const fallback = "C:\\Windows\\System32\\OpenSSH\\ssh.exe";
    access(fallback) catch return null;
    return try alloc.dupe(u8, fallback);
}

fn accessAbsolute(path: []const u8) !void {
    try std.Io.Dir.accessAbsolute(global.io(), path, .{});
}

fn warnSshDiscoveryOnce(err: anyerror) void {
    ssh_missing_mutex.lockUncancelable(global.io());
    defer ssh_missing_mutex.unlock(global.io());
    if (ssh_missing_logged) return;
    ssh_missing_logged = true;
    log.warn("SSH hosts skipped: discovery failed err={}", .{err});
}

fn warnMissingSshOnce() void {
    ssh_missing_mutex.lockUncancelable(global.io());
    defer ssh_missing_mutex.unlock(global.io());
    if (ssh_missing_logged) return;
    ssh_missing_logged = true;
    log.warn("SSH hosts skipped: ssh.exe was not found on PATH or in Windows OpenSSH", .{});
}

fn deinitProfileList(alloc: Allocator, profiles: *std.ArrayList(Profile)) void {
    for (profiles.items) |*profile| profile.deinit(alloc);
    profiles.deinit(alloc);
}

fn detectProfileOrderHint(alloc: Allocator) ?[]u8 {
    const raw = envVarOwned(alloc, "NOCTTY_WIN32_PROFILE_ORDER") catch
        return null;
    errdefer alloc.free(raw);

    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) {
        alloc.free(raw);
        return null;
    }

    if (trimmed.ptr == raw.ptr and trimmed.len == raw.len) return raw;

    const copy = alloc.dupe(u8, trimmed) catch return null;
    alloc.free(raw);
    return copy;
}

fn applyProfileOrderHint(profiles: []Profile, order_hint: []const u8) void {
    if (profiles.len <= 1 or order_hint.len == 0) return;

    var i: usize = 1;
    while (i < profiles.len) : (i += 1) {
        var j = i;
        while (j > 0 and shouldProfileSortBefore(order_hint, profiles[j], profiles[j - 1])) : (j -= 1) {
            std.mem.swap(Profile, &profiles[j], &profiles[j - 1]);
        }
    }
}

fn shouldProfileSortBefore(order_hint: []const u8, lhs: Profile, rhs: Profile) bool {
    const lhs_rank = profileOrderRank(order_hint, lhs);
    const rhs_rank = profileOrderRank(order_hint, rhs);
    if (lhs_rank != rhs_rank) return lhs_rank < rhs_rank;
    return false;
}

fn profileOrderRank(order_hint: []const u8, profile: Profile) usize {
    var index: usize = 0;
    var it = std.mem.splitAny(u8, order_hint, ",;");
    while (it.next()) |raw_token| {
        const token = std.mem.trim(u8, raw_token, " \t\r\n");
        if (token.len == 0) continue;
        if (profileOrderTokenMatches(token, profile)) return index;
        index += 1;
    }
    return std.math.maxInt(usize);
}

fn profileOrderTokenMatches(token: []const u8, profile: Profile) bool {
    if (std.ascii.eqlIgnoreCase(token, profile.key)) return true;
    if (std.ascii.eqlIgnoreCase(token, profile.label)) return true;
    if (profile.kind == .wsl_distro and profile.label.len > 5 and
        std.ascii.eqlIgnoreCase(profile.label[0..5], "WSL: ") and
        std.ascii.eqlIgnoreCase(token, profile.label[5..])) return true;
    // A distribution's own name (`Ubuntu` for `wsl:Ubuntu`), which only this
    // variable takes; a reference in the config writes `wsl:<name>`.
    if (profile.kind == .wsl_distro and profile.key.len > 4 and
        std.ascii.eqlIgnoreCase(profile.key[0..4], "wsl:") and
        std.ascii.eqlIgnoreCase(token, profile.key[4..])) return true;
    return profileAliasMatches(token, profile);
}

/// Whether `token` is one of the fixed words for `profile`'s kind (`pwsh`,
/// `git`, `cmd`, `wsl`, ...; `profile_alias_words`).
fn profileAliasMatches(token: []const u8, profile: Profile) bool {
    for (profile_alias_words) |alias| {
        if (alias.kind == profile.kind and std.ascii.eqlIgnoreCase(token, alias.word)) return true;
    }
    return false;
}

/// The fixed words that name a detected profile besides its key. Each is
/// reserved as a user profile id (`profile_map.reserved_ids`; the test
/// "every profile alias word is reserved as an id" holds that), so a bare
/// word names one thing.
pub const profile_alias_words = [_]struct { kind: ProfileKind, word: []const u8 }{
    .{ .kind = .wsl_default, .word = "wsl" },
    .{ .kind = .wsl_default, .word = "wsl-default" },
    .{ .kind = .wsl_default, .word = "default-wsl" },
    .{ .kind = .wsl_distro, .word = "wsl-distro" },
    .{ .kind = .wsl_distro, .word = "distro" },
    .{ .kind = .wsl_distro, .word = "wsl" },
    .{ .kind = .pwsh, .word = "pwsh" },
    .{ .kind = .pwsh, .word = "powershell-7" },
    .{ .kind = .pwsh, .word = "powershell-core" },
    .{ .kind = .powershell, .word = "powershell" },
    .{ .kind = .powershell, .word = "windows-powershell" },
    .{ .kind = .powershell, .word = "ps" },
    .{ .kind = .git_bash, .word = "git-bash" },
    .{ .kind = .git_bash, .word = "gitbash" },
    .{ .kind = .git_bash, .word = "git" },
    .{ .kind = .cmd, .word = "cmd" },
    .{ .kind = .cmd, .word = "cmd.exe" },
    .{ .kind = .cmd, .word = "command-prompt" },
};

test "a vs: key of either shell is a reference that can name a profile" {
    const Ids = struct {
        pub fn contains(_: @This(), _: []const u8) bool {
            return false;
        }
    };
    for ([_][]const u8{ "vs:deadbeef:cmd", "VS:6bb7cfd9:PWSH", "vs:newest:cmd", "vs:newest:pwsh" }) |ref| {
        try std.testing.expect(referenceCanName(ref, Ids{}));
    }
    for ([_][]const u8{ "vs:", "vs:newest", "vs:x:bash", "vs::cmd", "vs:a b:cmd", "vs:newest:cmd # x" }) |ref| {
        try std.testing.expect(!referenceCanName(ref, Ids{}));
    }
}

test "every profile alias word is reserved as an id" {
    const profile_map = @import("profile_map.zig");
    for (profile_alias_words) |alias| {
        std.testing.expect(profile_map.isReservedId(alias.word)) catch |err| {
            std.debug.print("not reserved: {s}\n", .{alias.word});
            return err;
        };
    }
}

/// Whether `reference` (a `default-profile`, `profile-order` or
/// `profile-hidden` value) names `profile`, one of `profiles`. A bare word
/// names the user profile with that id when `profiles` has one; otherwise
/// it is a key (`pwsh.exe`, `wsl:Ubuntu`, `user:<id>`; an `ssh:` key's
/// prefix in any case, as `resolveProfileReference` takes it, and its alias
/// exactly, as OpenSSH aliases are case-sensitive) or one of the
/// fixed words (`pwsh`, `git`, `wsl`, ...; `profile_alias_words`), which can
/// name several profiles. The ids reserve those words, so the classes never
/// overlap. A distribution is always `wsl:<name>`, and labels are not
/// references: they change.
pub fn referenceNames(profiles: []const Profile, reference: []const u8, profile: Profile) bool {
    return referenceNamesWithNewest(profiles, reference, profile, .of(profiles));
}

/// The keys `vs:newest:cmd` and `vs:newest:pwsh` stand for in a list: the
/// Visual Studio profile of each kind that discovery marked newest
/// (`Profile.newest_visual_studio`; its newest instance with that shell,
/// shown or hidden), so ordering the list (`profile-order`, the Settings
/// rows) does not change it. A list nobody marked (built by hand) takes the
/// first of each kind.
pub const NewestVisualStudio = struct {
    cmd: ?[]const u8 = null,
    pwsh: ?[]const u8 = null,

    pub fn of(profiles: []const Profile) NewestVisualStudio {
        var marked: NewestVisualStudio = .{};
        var first: NewestVisualStudio = .{};
        for (profiles) |profile| {
            const kind_slot: struct { marked: *?[]const u8, first: *?[]const u8 } = switch (profile.kind) {
                .vs_dev_cmd => .{ .marked = &marked.cmd, .first = &first.cmd },
                .vs_dev_shell => .{ .marked = &marked.pwsh, .first = &first.pwsh },
                else => continue,
            };
            if (kind_slot.first.* == null) kind_slot.first.* = profile.key;
            if (profile.newest_visual_studio and kind_slot.marked.* == null) kind_slot.marked.* = profile.key;
        }
        return .{ .cmd = marked.cmd orelse first.cmd, .pwsh = marked.pwsh orelse first.pwsh };
    }

    /// The concrete key `reference` stands for when it is `vs:newest:cmd`
    /// or `vs:newest:pwsh` (any case): a key, or "" when the list has no
    /// such shell. Null for any other reference.
    pub fn resolve(self: NewestVisualStudio, reference: []const u8) ?[]const u8 {
        return switch (newestVisualStudioKind(reference) orelse return null) {
            .vs_dev_cmd => self.cmd orelse "",
            .vs_dev_shell => self.pwsh orelse "",
            else => unreachable,
        };
    }
};

/// The kind `vs:newest:cmd` or `vs:newest:pwsh` names, any case.
fn newestVisualStudioKind(reference: []const u8) ?ProfileKind {
    if (std.ascii.eqlIgnoreCase(reference, "vs:newest:cmd")) return .vs_dev_cmd;
    if (std.ascii.eqlIgnoreCase(reference, "vs:newest:pwsh")) return .vs_dev_shell;
    return null;
}

fn referenceNamesWithNewest(
    profiles: []const Profile,
    reference: []const u8,
    profile: Profile,
    newest: NewestVisualStudio,
) bool {
    const ref = resolvedReference(reference, newest) orelse return false;
    if (userProfileWithId(profiles, ref)) |named| return named == profile.key.ptr;
    return referenceNamesNotUser(ref, profile);
}

/// `reference` trimmed, `vs:newest:*` resolved to its key; null when it
/// names nothing (empty, or no such Visual Studio shell).
fn resolvedReference(reference: []const u8, newest: NewestVisualStudio) ?[]const u8 {
    var ref = std.mem.trim(u8, reference, &std.ascii.whitespace);
    if (newest.resolve(ref)) |key| ref = key;
    return if (ref.len == 0) null else ref;
}

/// The indexes of the profiles of `profiles` that `reference` names, as
/// `referenceNames` reads it for each, into `out`: the reference is read
/// once (`newest` is `NewestVisualStudio.of(profiles)`), so a list of values
/// costs a pass over the profiles per value, not one per value and profile.
pub fn referenceNamedIndexes(
    alloc: Allocator,
    profiles: []const Profile,
    reference: []const u8,
    newest: NewestVisualStudio,
    out: *std.ArrayListUnmanaged(usize),
) Allocator.Error!void {
    const ref = resolvedReference(reference, newest) orelse return;
    if (userProfileWithId(profiles, ref)) |named| {
        for (profiles, 0..) |profile, index| {
            if (profile.key.ptr == named) return out.append(alloc, index);
        }
        return;
    }
    for (profiles, 0..) |profile, index| {
        if (referenceNamesNotUser(ref, profile)) try out.append(alloc, index);
    }
}

/// Whether `ref` (resolved, `resolvedReference`), which names no user
/// profile by id, names `profile`: its key (an `ssh:` alias exactly), or a
/// fixed word that names it.
fn referenceNamesNotUser(ref: []const u8, profile: Profile) bool {
    if (profile.kind == .ssh) {
        const prefix = "ssh:";
        return ref.len == profile.key.len and
            std.ascii.startsWithIgnoreCase(ref, prefix) and
            std.ascii.startsWithIgnoreCase(profile.key, prefix) and
            std.mem.eql(u8, ref[prefix.len..], profile.key[prefix.len..]);
    }
    if (std.ascii.eqlIgnoreCase(ref, profile.key)) return true;
    return profileAliasMatches(ref, profile);
}

/// The index of the one profile in `profiles` that a `default-profile` value
/// starts, by the rules `resolveProfileReference` applies, but read from a
/// listed set instead of looked up: a bare id or `user:<id>` names a user
/// profile, any other value a key (an `ssh:` key exactly, as OpenSSH aliases
/// are case-sensitive), and a name such as `pwsh`, `git`, `cmd` or `wsl` the
/// fixed profile it starts (`wsl` the default distribution, never another).
/// Null when the list has no such profile. The Settings selector shows the
/// saved value with this, so `default-profile = pwsh` preselects PowerShell.
/// `complete`: the list is the whole answer. A partial one may lack the
/// newest Visual Studio instance, so `vs:newest:*` names nothing in it, as
/// `resolveProfileReference` names nothing from a partial Setup
/// Configuration answer (an older instance's row would be shown, and
/// choosing it would keep `vs:newest:*`).
pub fn referenceProfileIndex(profiles: []const Profile, reference: []const u8, complete: bool) ?usize {
    var ref = std.mem.trim(u8, reference, &std.ascii.whitespace);
    // `vs:newest:<shell>` is the newest listed instance's key ("" for none).
    if (newestVisualStudioKind(ref) != null and !complete) return null;
    if (NewestVisualStudio.of(profiles).resolve(ref)) |key| ref = key;
    if (ref.len == 0) return null;
    const user_id = if (std.ascii.startsWithIgnoreCase(ref, "user:")) ref["user:".len..] else ref;
    if (userProfileWithId(profiles, user_id)) |named| {
        for (profiles, 0..) |profile, index| if (profile.key.ptr == named) return index;
    }
    if (user_id.len != ref.len) return null;
    for (profiles, 0..) |profile, index| {
        // `ssh:` in any case, the alias exactly, as `resolveProfileReference`.
        const same = if (profile.kind == .ssh)
            ref.len == profile.key.len and std.ascii.startsWithIgnoreCase(ref, "ssh:") and
                std.mem.eql(u8, ref["ssh:".len..], profile.key["ssh:".len..])
        else
            std.ascii.eqlIgnoreCase(ref, profile.key);
        if (same) return index;
    }
    // The fixed profiles, first match wins, as in `resolveProfileReference`.
    for ([_]ProfileKind{ .pwsh, .powershell, .git_bash, .cmd, .wsl_default }) |kind| {
        const probe: Profile = .{ .kind = kind, .key = "", .label = "", .command = .{ .direct = &.{} } };
        if (!profileAliasMatches(ref, probe)) continue;
        for (profiles, 0..) |profile, index| if (profile.kind == kind) return index;
        return null;
    }
    return null;
}

/// The label `resolveProfileReference` gives a reference it builds from the
/// reference alone, without a list: `wsl:<distribution>` and `ssh:<alias>`
/// with one plain argument ("WSL: <distribution>", "SSH: <alias>"). Null for
/// any other reference. Whether wsl.exe or ssh.exe is installed is not
/// checked. Settings shows a saved value the list lacks by this label, so a
/// value that does start is not called missing.
pub fn referenceLabelWithoutList(alloc: Allocator, reference: []const u8) Allocator.Error!?[]u8 {
    const ref = std.mem.trim(u8, reference, &std.ascii.whitespace);
    inline for (.{ .{ "wsl:", "WSL: " }, .{ "ssh:", "SSH: " } }) |form| {
        if (std.ascii.startsWithIgnoreCase(ref, form[0])) {
            const argument = ref[form[0].len..];
            if (!isPlainReferenceArgument(argument)) return null;
            return try std.fmt.allocPrint(alloc, form[1] ++ "{s}", .{argument});
        }
    }
    return null;
}

test "referenceLabelWithoutList names what wsl: and ssh: references start" {
    const alloc = std.testing.allocator;
    const ssh = (try referenceLabelWithoutList(alloc, " SSH:box ")).?;
    defer alloc.free(ssh);
    try std.testing.expectEqualStrings("SSH: box", ssh);
    const wsl = (try referenceLabelWithoutList(alloc, "wsl:Ubuntu")).?;
    defer alloc.free(wsl);
    try std.testing.expectEqualStrings("WSL: Ubuntu", wsl);
    for ([_][]const u8{ "ssh:", "ssh:a b", "wsl:-d", "user:py", "pwsh", "vs:newest:cmd" }) |ref| {
        try std.testing.expect((try referenceLabelWithoutList(alloc, ref)) == null);
    }
}

test "referenceProfileIndex finds the profile a default-profile value starts" {
    const testing = std.testing;
    const profiles = [_]Profile{
        .{ .kind = .pwsh, .key = "pwsh.exe", .label = "PowerShell", .command = .{ .direct = &.{} } },
        .{ .kind = .cmd, .key = "cmd.exe", .label = "Command Prompt", .command = .{ .direct = &.{} } },
        .{ .kind = .wsl_distro, .key = "wsl:Ubuntu", .label = "WSL: Ubuntu", .command = .{ .direct = &.{} } },
        .{ .kind = .wsl_default, .key = "wsl-default", .label = "WSL (Default)", .command = .{ .direct = &.{} } },
        .{ .kind = .user, .key = "user:py312", .label = "Python 3.12", .command = .{ .direct = &.{} } },
        .{ .kind = .ssh, .key = "ssh:Box", .label = "SSH: Box", .command = .{ .direct = &.{} } },
    };
    try testing.expectEqual(@as(?usize, 4), referenceProfileIndex(&profiles, "py312", true));
    try testing.expectEqual(@as(?usize, 4), referenceProfileIndex(&profiles, "USER:PY312", true));
    try testing.expectEqual(@as(?usize, 1), referenceProfileIndex(&profiles, " CMD.EXE ", true));
    try testing.expectEqual(@as(?usize, 0), referenceProfileIndex(&profiles, "pwsh", true));
    try testing.expectEqual(@as(?usize, 2), referenceProfileIndex(&profiles, "wsl:ubuntu", true));
    // A distribution's own name is no reference.
    try testing.expectEqual(@as(?usize, null), referenceProfileIndex(&profiles, "Ubuntu", true));
    // `wsl` starts the default distribution, not the first listed one.
    try testing.expectEqual(@as(?usize, 3), referenceProfileIndex(&profiles, "wsl", true));
    try testing.expectEqual(@as(?usize, 5), referenceProfileIndex(&profiles, "ssh:Box", true));
    try testing.expectEqual(@as(?usize, null), referenceProfileIndex(&profiles, "ssh:box", true));
    // The prefix in any case, the alias exactly.
    try testing.expectEqual(@as(?usize, 5), referenceProfileIndex(&profiles, "SSH:Box", true));
    // Git Bash is not listed here, and labels are not references.
    try testing.expectEqual(@as(?usize, null), referenceProfileIndex(&profiles, "git", true));
    try testing.expectEqual(@as(?usize, null), referenceProfileIndex(&profiles, "Python 3.12", true));
    try testing.expectEqual(@as(?usize, null), referenceProfileIndex(&profiles, "user:gone", true));
    try testing.expectEqual(@as(?usize, null), referenceProfileIndex(&profiles, "", true));

    // `vs:newest:<shell>` is the first listed instance with that shell.
    const vs = [_]Profile{
        .{ .kind = .cmd, .key = "cmd.exe", .label = "Command Prompt", .command = .{ .direct = &.{} } },
        .{ .kind = .vs_dev_cmd, .key = "vs:new1:cmd", .label = "Developer Command Prompt for VS 18", .command = .{ .direct = &.{} } },
        .{ .kind = .vs_dev_cmd, .key = "vs:old2:cmd", .label = "Developer Command Prompt for VS 2022", .command = .{ .direct = &.{} } },
    };
    try testing.expectEqual(@as(?usize, 1), referenceProfileIndex(&vs, "VS:Newest:Cmd", true));
    try testing.expectEqual(@as(?usize, 2), referenceProfileIndex(&vs, "vs:old2:cmd", true));
    try testing.expectEqual(@as(?usize, null), referenceProfileIndex(&vs, "vs:newest:pwsh", true));
    // The rows in another order (`profile-order` put the older instance
    // first): the one discovery marked newest is still the one named.
    const reordered = [_]Profile{
        .{ .kind = .vs_dev_cmd, .key = "vs:old2:cmd", .label = "Developer Command Prompt for VS 2022", .command = .{ .direct = &.{} } },
        .{ .kind = .vs_dev_cmd, .key = "vs:new1:cmd", .label = "Developer Command Prompt for VS 18", .command = .{ .direct = &.{} }, .newest_visual_studio = true },
    };
    try testing.expectEqual(@as(?usize, 1), referenceProfileIndex(&reordered, "vs:newest:cmd", true));
    // A partial list (Setup Configuration answered in part) may lack the
    // newest instance: `vs:newest:*` names none of its rows, while a
    // concrete key and every other reference still do.
    const partial = [_]Profile{
        .{ .kind = .vs_dev_cmd, .key = "vs:old2:cmd", .label = "Developer Command Prompt for VS 2022", .command = .{ .direct = &.{} }, .newest_visual_studio = true },
    };
    try testing.expectEqual(@as(?usize, null), referenceProfileIndex(&partial, "vs:newest:cmd", false));
    try testing.expectEqual(@as(?usize, 0), referenceProfileIndex(&partial, "vs:old2:cmd", false));
    try testing.expectEqual(@as(?usize, 0), referenceProfileIndex(&profiles, "pwsh", false));
}

/// The key of the user profile in `profiles` whose id is `id`, as a pointer
/// that identifies it.
fn userProfileWithId(profiles: []const Profile, id: []const u8) ?[*]const u8 {
    for (profiles) |profile| {
        if (profile.kind != .user or profile.key.len != "user:".len + id.len) continue;
        if (std.ascii.eqlIgnoreCase(profile.key["user:".len..], id)) return profile.key.ptr;
    }
    return null;
}

/// Apply `profile-order` and `profile-hidden` to a finished list, in place.
/// The profiles `order` names come first, in the order of the first
/// reference that names each, the rest keep their order. Then every profile
/// `hidden` names is marked hidden, and every hidden one (also one that
/// discovery hid) is moved after all the shown ones, so the shown profiles
/// are always `profiles[0..visibleProfileCount(profiles)]`.
pub fn arrangeProfiles(
    profiles: []Profile,
    order: []const []const u8,
    hidden: []const []const u8,
) void {
    // `vs:newest:*` stands for a key of the list as discovery made it: the
    // sort below moves profiles, so it is resolved once, here.
    const newest: NewestVisualStudio = .of(profiles);
    if (order.len > 0 and profiles.len > 1) {
        // A stable insertion sort by rank: lists are short.
        var i: usize = 1;
        while (i < profiles.len) : (i += 1) {
            var j = i;
            while (j > 0 and referenceRank(profiles, order, profiles[j], newest) <
                referenceRank(profiles, order, profiles[j - 1], newest)) : (j -= 1)
            {
                std.mem.swap(Profile, &profiles[j], &profiles[j - 1]);
            }
        }
    }
    for (profiles) |*profile| {
        for (hidden) |reference| {
            if (referenceNamesWithNewest(profiles, reference, profile.*, newest)) {
                profile.hidden = true;
                break;
            }
        }
    }
    // Stable partition: shown first. Discovery hides profiles too (an older
    // Visual Studio under `visual-studio-profiles = newest`).
    var shown: usize = 0;
    for (0..profiles.len) |index| {
        if (profiles[index].hidden) continue;
        const moved = profiles[index];
        var k = index;
        while (k > shown) : (k -= 1) profiles[k] = profiles[k - 1];
        profiles[shown] = moved;
        shown += 1;
    }
}

fn referenceRank(
    profiles: []const Profile,
    order: []const []const u8,
    profile: Profile,
    newest: NewestVisualStudio,
) usize {
    for (order, 0..) |reference, index| {
        if (referenceNamesWithNewest(profiles, reference, profile, newest)) return index;
    }
    return std.math.maxInt(usize);
}

/// How many profiles at the start of an arranged list are shown.
pub fn visibleProfileCount(profiles: []const Profile) usize {
    for (profiles, 0..) |profile, index| {
        if (profile.hidden) return index;
    }
    return profiles.len;
}

/// The profiles an arranged list shows (the picker, the palette, the jump
/// list, the quick slots); the hidden ones follow them in the same slice.
pub fn visibleProfiles(profiles: []Profile) []Profile {
    return profiles[0..visibleProfileCount(profiles)];
}

/// What `resolveProfileReference` needs from the system: the lookups
/// discovery uses, noctty's environment for `%NAME%` in a user profile,
/// and Visual Studio's instances (`visual-studio-profiles`) for a `vs:` key;
/// and the automatic default shell, for a config load (`pane_launch`).
pub const ReferenceHost = struct {
    visual_studio: VisualStudioProfiles = .newest,

    pub fn lookup(_: ReferenceHost, alloc: Allocator, exe: []const u8) !?[]u8 {
        return try lookupExecutable(alloc, exe);
    }

    pub fn gitBash(_: ReferenceHost, alloc: Allocator) !?[]u8 {
        return try lookupGitBash(alloc, lookupExecutable);
    }

    pub fn sshExecutable(_: ReferenceHost, alloc: Allocator) !?[]u8 {
        return try resolveSshExecutable(alloc, lookupExecutable, accessAbsolute);
    }

    pub fn get(_: ReferenceHost, alloc: Allocator, name: []const u8) Allocator.Error!?[]u8 {
        return try ProcessEnvironment.get(.{}, alloc, name);
    }

    /// Visual Studio's developer shells, hidden ones included; `complete`
    /// false when Setup Configuration did not answer in full.
    pub fn visualStudio(self: ReferenceHost, alloc: Allocator, complete: *bool) ![]Profile {
        return try appendVisualStudioProfiles(
            alloc,
            try alloc.alloc(Profile, 0),
            self.visual_studio,
            visual_studio.build_arch,
            visual_studio.ComSource{},
            VisualStudioHost{},
            complete,
        );
    }

    pub fn defaultShell(_: ReferenceHost, alloc: Allocator) !?Command {
        return try defaultCommand(alloc);
    }
};

/// The profile `reference` (`default-profile`) names, built without listing
/// the profiles: a user profile from `user`, a fixed detected key or alias
/// through the lookups discovery uses, `wsl:<distro>` as `wsl.exe -d
/// <distro>`, `ssh:<alias>` as `ssh.exe <alias>`, and a Visual Studio key
/// (`vs:<instance>:cmd`, `vs:<instance>:pwsh`) from the instances
/// `host.visualStudio` lists (none for a host without it). WSL is never probed and
/// its distributions are never listed, so a stopped or hung WSL costs
/// nothing here. Null when nothing by that name can start: an unknown
/// reference, a program that is not installed, an alias that names no single
/// profile (`distro`).
pub fn resolveProfileReference(
    alloc: Allocator,
    reference: []const u8,
    user: []const UserProfiles.Definition,
    host: anytype,
) !?Profile {
    const ref = std.mem.trim(u8, reference, &std.ascii.whitespace);
    if (ref.len == 0) return null;

    const user_id = if (std.ascii.startsWithIgnoreCase(ref, "user:")) ref["user:".len..] else ref;
    for (user) |definition| {
        if (!std.ascii.eqlIgnoreCase(definition.id, user_id)) continue;
        return userProfile(alloc, definition, host) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
    }
    if (user_id.len != ref.len) return null;

    if (std.ascii.startsWithIgnoreCase(ref, "wsl:")) {
        const distro = ref["wsl:".len..];
        if (!isPlainReferenceArgument(distro)) return null;
        const wsl = (try host.lookup(alloc, "wsl.exe")) orelse return null;
        defer alloc.free(wsl);
        const key = try std.fmt.allocPrint(alloc, "wsl:{s}", .{distro});
        defer alloc.free(key);
        const label = try std.fmt.allocPrint(alloc, "WSL: {s}", .{distro});
        defer alloc.free(label);
        return try makeProfile(alloc, .wsl_distro, key, label, &.{ wsl, "-d", distro });
    }
    if (std.ascii.startsWithIgnoreCase(ref, "vs:")) {
        if (comptime !@hasDecl(@TypeOf(host), "visualStudio")) return null;
        var complete = true;
        const profiles = try host.visualStudio(alloc, &complete);
        defer deinitProfiles(alloc, profiles);
        // `vs:newest:<shell>` is the first instance, newest first, that has
        // that shell; the profile keeps its concrete key, so a pane started
        // through it remembers the instance it ran. A partial answer may
        // lack the newest instance, so it names none: an older one would be
        // started, and remembered by every pane started through it.
        if (!complete and newestVisualStudioKind(ref) != null) return error.VisualStudioUnavailable;
        const want = NewestVisualStudio.of(profiles).resolve(ref) orelse ref;
        for (profiles) |profile| {
            if (std.ascii.eqlIgnoreCase(profile.key, want)) return try profile.clone(alloc);
        }
        // Setup Configuration failed: the install may well be there.
        if (!complete) return error.VisualStudioUnavailable;
        return null;
    }
    if (std.ascii.startsWithIgnoreCase(ref, "ssh:")) {
        const alias = ref["ssh:".len..];
        if (!isPlainReferenceArgument(alias)) return null;
        const ssh = (try host.sshExecutable(alloc)) orelse return null;
        defer alloc.free(ssh);
        const key = try std.fmt.allocPrint(alloc, "ssh:{s}", .{alias});
        defer alloc.free(key);
        const label = try std.fmt.allocPrint(alloc, "SSH: {s}", .{alias});
        defer alloc.free(label);
        var profile = try makeProfile(alloc, .ssh, key, label, &.{ ssh, alias });
        errdefer profile.deinit(alloc);
        profile.palette_title = try std.fmt.allocPrint(alloc, "Connect to {s}", .{alias});
        return profile;
    }

    // The fixed detected profiles, by key or alias. `wsl` names the default
    // distribution here; the aliases of every distribution (`distro`) name
    // no single profile.
    const Fixed = struct { kind: ProfileKind, key: []const u8, label: []const u8 };
    for ([_]Fixed{
        .{ .kind = .pwsh, .key = "pwsh.exe", .label = "PowerShell" },
        .{ .kind = .powershell, .key = "powershell.exe", .label = "Windows PowerShell" },
        .{ .kind = .git_bash, .key = "git-bash", .label = "Git Bash" },
        .{ .kind = .cmd, .key = "cmd.exe", .label = "Command Prompt" },
        .{ .kind = .wsl_default, .key = "wsl-default", .label = "WSL (Default)" },
    }) |fixed| {
        const probe: Profile = .{ .kind = fixed.kind, .key = fixed.key, .label = fixed.label, .command = .{ .direct = &.{} } };
        if (!std.ascii.eqlIgnoreCase(ref, fixed.key) and !profileAliasMatches(ref, probe)) continue;
        const path = (try switch (fixed.kind) {
            .git_bash => host.gitBash(alloc),
            .wsl_default => host.lookup(alloc, "wsl.exe"),
            else => host.lookup(alloc, fixed.key),
        }) orelse return null;
        defer alloc.free(path);
        const argv: []const []const u8 = if (fixed.kind == .git_bash) &.{ path, "--login", "-i" } else &.{path};
        return try makeProfile(alloc, fixed.kind, fixed.key, fixed.label, argv);
    }
    return null;
}

/// A distribution or SSH alias a reference may pass as one argument: not
/// empty, not an option, no whitespace or control character.
fn isPlainReferenceArgument(value: []const u8) bool {
    if (value.len == 0 or value[0] == '-') return false;
    for (value) |ch| {
        if (ch <= ' ' or ch == 0x7f) return false;
    }
    return true;
}

/// Whether `reference` (a `profile-order` or `profile-hidden` value) can name
/// a profile, decided without listing any: a fixed key or word; `wsl:<x>` or
/// `ssh:<x>` with `<x>` one plain argument; `vs:<x>:cmd` or `vs:<x>:pwsh`
/// (`vs:newest:*` included); an id, bare or as `user:<id>`,
/// that `commands` (the `profile-command` map) holds, also a removed one.
/// Whether such a profile exists depends on the machine, so a shared config
/// that names a shell this one lacks loads quietly; anything else, a typo or
/// a comment after the value, can name nothing anywhere.
pub fn referenceCanName(reference: []const u8, commands: anytype) bool {
    const ref = std.mem.trim(u8, reference, &std.ascii.whitespace);
    if (ref.len == 0) return false;
    for ([_][]const u8{ "pwsh.exe", "powershell.exe", "cmd.exe", "git-bash", "wsl-default" }) |key| {
        if (std.ascii.eqlIgnoreCase(ref, key)) return true;
    }
    for (profile_alias_words) |alias| {
        if (std.ascii.eqlIgnoreCase(ref, alias.word)) return true;
    }
    for ([_][]const u8{ "wsl:", "ssh:" }) |prefix| {
        if (std.ascii.startsWithIgnoreCase(ref, prefix)) return isPlainReferenceArgument(ref[prefix.len..]);
    }
    if (std.ascii.startsWithIgnoreCase(ref, "vs:")) {
        const rest = ref["vs:".len..];
        const colon = std.mem.indexOfScalar(u8, rest, ':') orelse return false;
        const shell = rest[colon + 1 ..];
        return isPlainReferenceArgument(rest[0..colon]) and
            (std.ascii.eqlIgnoreCase(shell, "cmd") or std.ascii.eqlIgnoreCase(shell, "pwsh"));
    }
    const id = if (std.ascii.startsWithIgnoreCase(ref, "user:")) ref["user:".len..] else ref;
    return commands.contains(id);
}

/// The `resolveProfileReference` host for tests: fixed install paths, no
/// `%NAME%` expansion, and counters for every lookup and for the WSL calls
/// discovery makes (`probe`, `listWsl`), which resolution must never make.
const TestReferenceHost = struct {
    pwsh: bool = true,
    lookups: *usize,
    wsl_probes: *usize,
    wsl_lists: *usize,

    pub fn lookup(self: TestReferenceHost, alloc: Allocator, exe: []const u8) !?[]u8 {
        self.lookups.* += 1;
        if (std.mem.eql(u8, exe, "pwsh.exe") and !self.pwsh) return null;
        for ([_][2][]const u8{
            .{ "pwsh.exe", "C:\\Program Files\\PowerShell\\7\\pwsh.exe" },
            .{ "powershell.exe", "C:\\Windows\\System32\\WindowsPowerShell\\v1.0\\powershell.exe" },
            .{ "cmd.exe", "C:\\Windows\\System32\\cmd.exe" },
            .{ "wsl.exe", "C:\\Windows\\System32\\wsl.exe" },
        }) |entry| {
            if (std.mem.eql(u8, exe, entry[0])) return try alloc.dupe(u8, entry[1]);
        }
        return null;
    }

    pub fn gitBash(self: TestReferenceHost, alloc: Allocator) !?[]u8 {
        self.lookups.* += 1;
        return try alloc.dupe(u8, "C:\\Program Files\\Git\\bin\\bash.exe");
    }

    pub fn sshExecutable(self: TestReferenceHost, alloc: Allocator) !?[]u8 {
        self.lookups.* += 1;
        return try alloc.dupe(u8, "C:\\Windows\\System32\\OpenSSH\\ssh.exe");
    }

    pub fn get(_: TestReferenceHost, _: Allocator, _: []const u8) Allocator.Error!?[]u8 {
        return null;
    }

    // What discovery would call; resolution has no business with them.
    pub fn probe(self: TestReferenceHost, _: Allocator, _: []const u8) !bool {
        self.wsl_probes.* += 1;
        return true;
    }

    pub fn listWsl(self: TestReferenceHost, alloc: Allocator, _: []const u8) ![][]u8 {
        self.wsl_lists.* += 1;
        return try alloc.alloc([]u8, 0);
    }
};

test "default-profile references resolve without listing profiles or asking WSL" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var lookups: usize = 0;
    var wsl_probes: usize = 0;
    var wsl_lists: usize = 0;
    const host: TestReferenceHost = .{ .lookups = &lookups, .wsl_probes = &wsl_probes, .wsl_lists = &wsl_lists };
    const definitions = [_]UserProfiles.Definition{
        .{ .id = "VS18-cmd", .name = "Developer Command Prompt for VS 18", .command = test_vs18_cmd_line, .env = &.{.{ .key = "VSCMD_SKIP_SENDTELEMETRY", .value = "1" }} },
        .{ .id = "py", .command = "cmd.exe", .working_directory = "D:\\src" },
    };

    const Want = struct { ref: []const u8, kind: ProfileKind, key: []const u8, argv: []const []const u8 };
    for ([_]Want{
        // A user profile, by its id in any case or by its key.
        .{ .ref = "vs18-CMD", .kind = .user, .key = "user:vs18-cmd", .argv = &.{ "cmd.exe", "/k" } },
        .{ .ref = " user:VS18-cmd ", .kind = .user, .key = "user:vs18-cmd", .argv = &.{ "cmd.exe", "/k" } },
        .{ .ref = "py", .kind = .user, .key = "user:py", .argv = &.{"cmd.exe"} },
        // The fixed detected profiles, by key and by alias.
        .{ .ref = "pwsh.exe", .kind = .pwsh, .key = "pwsh.exe", .argv = &.{"C:\\Program Files\\PowerShell\\7\\pwsh.exe"} },
        .{ .ref = "PWSH", .kind = .pwsh, .key = "pwsh.exe", .argv = &.{"C:\\Program Files\\PowerShell\\7\\pwsh.exe"} },
        .{ .ref = "powershell", .kind = .powershell, .key = "powershell.exe", .argv = &.{"C:\\Windows\\System32\\WindowsPowerShell\\v1.0\\powershell.exe"} },
        .{ .ref = "cmd", .kind = .cmd, .key = "cmd.exe", .argv = &.{"C:\\Windows\\System32\\cmd.exe"} },
        .{ .ref = "command-prompt", .kind = .cmd, .key = "cmd.exe", .argv = &.{"C:\\Windows\\System32\\cmd.exe"} },
        .{ .ref = "git", .kind = .git_bash, .key = "git-bash", .argv = &.{ "C:\\Program Files\\Git\\bin\\bash.exe", "--login", "-i" } },
        .{ .ref = "wsl", .kind = .wsl_default, .key = "wsl-default", .argv = &.{"C:\\Windows\\System32\\wsl.exe"} },
        // A distribution and an SSH alias, without asking WSL or the SSH config.
        .{ .ref = "wsl:Ubuntu", .kind = .wsl_distro, .key = "wsl:Ubuntu", .argv = &.{ "C:\\Windows\\System32\\wsl.exe", "-d", "Ubuntu" } },
        .{ .ref = "ssh:prod", .kind = .ssh, .key = "ssh:prod", .argv = &.{ "C:\\Windows\\System32\\OpenSSH\\ssh.exe", "prod" } },
    }) |want| {
        var profile = (try resolveProfileReference(alloc, want.ref, &definitions, host)) orelse {
            std.debug.print("unresolved: {s}\n", .{want.ref});
            return error.TestUnexpectedResult;
        };
        defer profile.deinit(alloc);
        try testing.expectEqual(want.kind, profile.kind);
        try testing.expectEqualStrings(want.key, profile.key);
        for (want.argv, 0..) |arg, i| try testing.expectEqualStrings(arg, profile.command.direct[i]);
        if (want.kind != .user) try testing.expectEqual(want.argv.len, profile.command.direct.len);
    }

    // A user profile comes with what discovery would give it.
    {
        var profile = (try resolveProfileReference(alloc, "vs18-cmd", &definitions, host)).?;
        defer profile.deinit(alloc);
        try testing.expectEqualStrings("Developer Command Prompt for VS 18", profile.label);
        try testing.expectEqualStrings(test_vs18_cmd_line, profile.user.?.command_line);
        try testing.expectEqualStrings("1", profile.user.?.env[0].value);
        try testing.expectEqual(@as(usize, 6), profile.command.direct.len);
        var py = (try resolveProfileReference(alloc, "py", &definitions, host)).?;
        defer py.deinit(alloc);
        try testing.expectEqualStrings("D:\\src", py.working_directory.?.path);
        var ssh = (try resolveProfileReference(alloc, "ssh:prod", &definitions, host)).?;
        defer ssh.deinit(alloc);
        try testing.expectEqualStrings("Connect to prod", ssh.palette_title.?);
    }

    // Nothing that can start: an unknown name, `user:` of no profile, an
    // alias of every distribution, an empty or option-shaped distribution
    // or alias, a program that is not installed.
    for ([_][]const u8{ "", "  ", "nosuch", "user:nosuch", "user:pwsh.exe", "distro", "wsl-distro", "wsl:", "wsl:-x", "wsl:a b", "ssh:", "ssh:-oProxyCommand=calc" }) |ref| {
        try testing.expect((try resolveProfileReference(alloc, ref, &definitions, host)) == null);
    }
    const no_pwsh: TestReferenceHost = .{ .pwsh = false, .lookups = &lookups, .wsl_probes = &wsl_probes, .wsl_lists = &wsl_lists };
    try testing.expect((try resolveProfileReference(alloc, "pwsh", &definitions, no_pwsh)) == null);

    // A user id shadows the alias it spells.
    const shadow = [_]UserProfiles.Definition{.{ .id = "pwsh", .command = "C:\\tools\\my-pwsh.exe -NoLogo" }};
    {
        var profile = (try resolveProfileReference(alloc, "pwsh", &shadow, host)).?;
        defer profile.deinit(alloc);
        try testing.expectEqualStrings("user:pwsh", profile.key);
        var detected = (try resolveProfileReference(alloc, "pwsh.exe", &shadow, host)).?;
        defer detected.deinit(alloc);
        try testing.expectEqual(ProfileKind.pwsh, detected.kind);
    }

    try testing.expect(lookups > 0);
    try testing.expectEqual(@as(usize, 0), wsl_probes);
    try testing.expectEqual(@as(usize, 0), wsl_lists);
}

test "resolveProfileReference frees what it built when an allocation fails" {
    var lookups: usize = 0;
    var wsl_probes: usize = 0;
    var wsl_lists: usize = 0;
    const host: TestReferenceHost = .{ .lookups = &lookups, .wsl_probes = &wsl_probes, .wsl_lists = &wsl_lists };
    const definitions = [_]UserProfiles.Definition{.{ .id = "py", .command = "cmd.exe /k py", .working_directory = "D:\\src", .env = &.{.{ .key = "A", .value = "1" }} }};
    for ([_][]const u8{ "py", "wsl:Ubuntu", "ssh:prod", "git" }) |ref| {
        var fail_index: usize = 0;
        while (true) : (fail_index += 1) {
            var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
            var profile = (resolveProfileReference(failing.allocator(), ref, &definitions, host) catch |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                continue;
            }).?;
            profile.deinit(failing.allocator());
            break;
        }
    }
}

/// A profile for the arrangement tests; nothing to free.
fn testArrangeProfile(kind: ProfileKind, key: []const u8, label: []const u8) Profile {
    return .{ .kind = kind, .key = key, .label = label, .command = .{ .direct = &.{} } };
}

fn expectProfileKeys(profiles: []const Profile, keys: []const []const u8) !void {
    try std.testing.expectEqual(keys.len, profiles.len);
    for (keys, profiles) |key, profile| try std.testing.expectEqualStrings(key, profile.key);
}

test "profile-order puts the profiles it names first and profile-hidden moves the hidden ones last" {
    const testing = std.testing;
    const all = [_]Profile{
        testArrangeProfile(.wsl_default, "wsl-default", "WSL (Default)"),
        testArrangeProfile(.wsl_distro, "wsl:Ubuntu", "WSL: Ubuntu"),
        testArrangeProfile(.wsl_distro, "wsl:docker-desktop", "WSL: docker-desktop"),
        testArrangeProfile(.pwsh, "pwsh.exe", "PowerShell"),
        testArrangeProfile(.git_bash, "git-bash", "Git Bash"),
        testArrangeProfile(.cmd, "cmd.exe", "Command Prompt"),
        testArrangeProfile(.user, "user:vs18-cmd", "Developer Command Prompt for VS 18"),
        testArrangeProfile(.user, "user:py", "Python"),
        testArrangeProfile(.ssh, "ssh:Prod", "SSH: Prod"),
    };

    // Nothing set: the list as discovery made it, nothing hidden.
    {
        var profiles = all;
        arrangeProfiles(&profiles, &.{}, &.{});
        try expectProfileKeys(&profiles, &.{ "wsl-default", "wsl:Ubuntu", "wsl:docker-desktop", "pwsh.exe", "git-bash", "cmd.exe", "user:vs18-cmd", "user:py", "ssh:Prod" });
        try testing.expectEqual(profiles.len, visibleProfileCount(&profiles));
    }

    // Order by a bare id, a key in another case and an alias; the rest keep
    // their order after them.
    {
        var profiles = all;
        arrangeProfiles(&profiles, &.{ "VS18-CMD", "CMD.EXE", "pwsh" }, &.{});
        try expectProfileKeys(&profiles, &.{ "user:vs18-cmd", "cmd.exe", "pwsh.exe", "wsl-default", "wsl:Ubuntu", "wsl:docker-desktop", "git-bash", "user:py", "ssh:Prod" });
    }

    // An alias can name several profiles: they keep their order among
    // themselves. An SSH alias is exact; a label is no reference.
    {
        var profiles = all;
        arrangeProfiles(&profiles, &.{ "ssh:prod", "Python", "ssh:Prod", "wsl" }, &.{});
        try expectProfileKeys(&profiles, &.{ "ssh:Prod", "wsl-default", "wsl:Ubuntu", "wsl:docker-desktop", "pwsh.exe", "git-bash", "cmd.exe", "user:vs18-cmd", "user:py" });
    }

    // The `ssh:` prefix takes any case, as `default-profile` and the
    // reference check take it; the alias still does not.
    {
        var profiles = all;
        arrangeProfiles(&profiles, &.{"SSH:Prod"}, &.{});
        try testing.expectEqualStrings("ssh:Prod", profiles[0].key);
    }
    {
        var profiles = all;
        arrangeProfiles(&profiles, &.{}, &.{"SSH:Prod"});
        try testing.expectEqualStrings("ssh:Prod", profiles[profiles.len - 1].key);
        try testing.expect(profiles[profiles.len - 1].hidden);
        try testing.expectEqual(profiles.len - 1, visibleProfileCount(&profiles));
    }
    {
        var profiles = all;
        arrangeProfiles(&profiles, &.{}, &.{"SSH:prod"});
        try testing.expectEqual(profiles.len, visibleProfileCount(&profiles));
    }

    // Hidden by key and by a fixed word: marked, and after every shown one,
    // each side in its order. A distribution's own name is no reference
    // (`wsl:<name>` is), and a word that names nothing hides nothing.
    {
        var profiles = all;
        arrangeProfiles(&profiles, &.{"py"}, &.{ "wsl:docker-desktop", "ubuntu", "git", "nosuch" });
        try expectProfileKeys(&profiles, &.{ "user:py", "wsl-default", "wsl:Ubuntu", "pwsh.exe", "cmd.exe", "user:vs18-cmd", "ssh:Prod", "wsl:docker-desktop", "git-bash" });
        try testing.expectEqual(@as(usize, 7), visibleProfileCount(&profiles));
        try testing.expectEqual(@as(usize, 7), visibleProfiles(&profiles).len);
        for (profiles, 0..) |profile, index| try testing.expectEqual(index >= 7, profile.hidden);
    }
    {
        var profiles = all;
        arrangeProfiles(&profiles, &.{"Ubuntu"}, &.{"WSL:ubuntu"});
        try testing.expectEqualStrings("wsl:Ubuntu", profiles[profiles.len - 1].key);
        try testing.expect(profiles[profiles.len - 1].hidden);
        try testing.expectEqualStrings("wsl-default", profiles[0].key);
    }

    // The fixed words name the detected profiles: `git` is Git Bash (no user
    // id can be `git`; `profile_map.reserved_ids`).
    {
        var profiles = all;
        arrangeProfiles(&profiles, &.{}, &.{"git"});
        try testing.expectEqualStrings("git-bash", profiles[profiles.len - 1].key);
        try testing.expectEqual(profiles.len - 1, visibleProfileCount(&profiles));
    }

    // Hiding everything leaves nothing shown, and every profile in the list.
    {
        var profiles = all;
        arrangeProfiles(&profiles, &.{}, &.{ "wsl", "pwsh", "git", "cmd", "vs18-cmd", "py", "ssh:Prod" });
        try testing.expectEqual(@as(usize, 0), visibleProfileCount(&profiles));
        try testing.expectEqual(all.len, profiles.len);
    }
}

test "listing applies profile-order and profile-hidden after SSH and the user profiles" {
    // The stages `listProfiles` runs, with the definitions a config makes.
    const testing = std.testing;
    const alloc = testing.allocator;
    const Config = @import("Config.zig");
    var cfg = try Config.default(alloc);
    defer cfg.deinit();
    const arena = cfg._arena.?.allocator();
    try cfg.@"profile-command".parseCLI(arena, "py: cmd.exe /k py");
    try cfg.@"profile-order".parseCLI(arena, "ssh:prod");
    try cfg.@"profile-order".parseCLI(arena, "py");
    try cfg.@"profile-hidden".parseCLI(arena, "pwsh.exe");
    try cfg.finalize();
    try testing.expect(cfg._diagnostics.empty());
    var user = try UserProfiles.init(alloc, &cfg);
    defer user.deinit();
    try testing.expectEqual(@as(usize, 2), user.order.len);
    try testing.expectEqualStrings("pwsh.exe", user.hidden[0]);

    const shell = try listProfilesWithLookupAndProbeAndWslListAndOrder(alloc, struct {
        fn lookup(a: Allocator, exe: []const u8) !?[]u8 {
            if (std.mem.eql(u8, exe, "pwsh.exe")) return try a.dupe(u8, "C:\\Program Files\\PowerShell\\7\\pwsh.exe");
            if (std.mem.eql(u8, exe, "cmd.exe")) return try a.dupe(u8, "C:\\Windows\\System32\\cmd.exe");
            return null;
        }
    }.lookup, struct {
        fn probe(_: Allocator, _: []const u8) !bool {
            return true;
        }
    }.probe, struct {
        fn list(a: Allocator, _: []const u8) ![][]u8 {
            return try a.alloc([]u8, 0);
        }
    }.list, null, null);
    const local = try appendUserProfiles(alloc, shell, user.definitions, TestEnvironment{});
    const hosts = [_]windows_ssh_hosts.Host{.{ .alias = "prod" }};
    const profiles = try appendSshProfiles(alloc, local, &hosts, "C:\\Windows\\System32\\OpenSSH\\ssh.exe");
    defer deinitProfiles(alloc, profiles);
    arrangeProfiles(profiles, user.order, user.hidden);
    try expectProfileKeys(profiles, &.{ "ssh:prod", "user:py", "cmd.exe", "pwsh.exe" });
    try testing.expectEqual(@as(usize, 3), visibleProfileCount(profiles));
    // Copies keep the mark (a worker's list is cloned onto each host).
    const copy = try cloneProfiles(alloc, profiles);
    defer deinitProfiles(alloc, copy);
    try testing.expect(copy[3].hidden and !copy[2].hidden);
}

test "UserProfiles frees profile-order and profile-hidden when no profile is defined" {
    // With no `profile-command` the definitions take no arena memory, so
    // the first copy below creates the arena's first node.
    const testing = std.testing;
    const Config = @import("Config.zig");
    var cfg = try Config.default(testing.allocator);
    defer cfg.deinit();
    const arena = cfg._arena.?.allocator();
    try cfg.@"profile-hidden".parseCLI(arena, "wsl:docker-desktop");
    try cfg.@"profile-order".parseCLI(arena, "cmd");
    var user = try UserProfiles.init(testing.allocator, &cfg);
    defer user.deinit();
    try testing.expectEqual(@as(usize, 0), user.definitions.len);
    try testing.expectEqualStrings("cmd", user.order[0]);
    try testing.expectEqualStrings("wsl:docker-desktop", user.hidden[0]);
}

/// `probeWslExecutable`, asked until it succeeds once: a failure may be one
/// slow start, so the next listing asks again, while a success stays for the
/// process.
fn probeWslExecutableCached(alloc: Allocator, exe_path: []const u8) !bool {
    if (builtin.os.tag != .windows) return true;

    wsl_probe_mutex.lockUncancelable(global.io());
    defer wsl_probe_mutex.unlock(global.io());

    if (!wsl_responsive) wsl_responsive = try probeWslExecutable(alloc, exe_path);
    return wsl_responsive;
}

fn probeWslExecutable(alloc: Allocator, exe_path: []const u8) !bool {
    if (builtin.os.tag != .windows) return true;
    // A spawn takes no allocator: the Io allocates what it needs.
    _ = alloc;
    const io = global.io();

    var child = windows_ext.spawnChildHoldingInheritLock(io, .{
        .argv = &.{ exe_path, "--status" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .create_no_window = true,
    }) catch |err| {
        log.warn("failed to probe wsl responsiveness exe={s} err={}", .{ exe_path, err });
        return false;
    };
    errdefer child.kill(io);

    win32_sys.waitForSingleObjectEx(child.id.?, wsl_probe_timeout_ms, false) catch |err| switch (err) {
        error.WaitTimeOut => {
            log.warn("skipping unresponsive wsl default shell exe={s} timeout_ms={}", .{
                exe_path,
                wsl_probe_timeout_ms,
            });
            child.kill(io);
            return false;
        },

        else => {
            log.warn("wsl probe wait failed exe={s} err={}", .{ exe_path, err });
            child.kill(io);
            return false;
        },
    };

    _ = child.wait(io) catch |err| {
        log.warn("wsl probe wait cleanup failed exe={s} err={}", .{ exe_path, err });
        return false;
    };
    return true;
}

fn prepareWslDirect(
    alloc: Allocator,
    argv: []const [:0]const u8,
    target_cwd: ?[]const u8,
    lookup: anytype,
) !Command {
    const resolved_exe = try resolveExecutableForArgv0(alloc, argv, lookup);
    defer if (resolved_exe) |path| alloc.free(path);

    if (argv.len == 0) {
        if (resolved_exe) |path| return try directCommand(alloc, &.{path});
        return try directCommand(alloc, &.{"wsl.exe"});
    }

    var args: std.ArrayList([]const u8) = .empty;
    defer args.deinit(alloc);
    try args.append(alloc, resolved_exe orelse argv[0]);
    if (target_cwd) |cwd| try args.appendSlice(alloc, &.{ "--cd", cwd });

    // Only the options are wsl.exe's: a `~` or `--cd` after them belongs to
    // the Linux command. The pane's directory replaces theirs; with none,
    // theirs stays. wsl.exe takes a `~` only as its first word and refuses
    // `--cd=<dir>`, so both become `--cd <dir>`. The last `--cd` wins, so
    // a leading home shorthand gives way to a directory the line names.
    var rest = argv[1..];
    if (rest.len != 0 and std.mem.eql(u8, rest[0], "~")) {
        if (target_cwd == null) try args.appendSlice(alloc, &.{ "--cd", "~" });
        rest = rest[1..];
    }
    while (wslOptionLen(rest)) |len| {
        if (target_cwd == null or !isWslDirectoryOption(rest[0])) {
            if (std.mem.startsWith(u8, rest[0], "--cd="))
                try args.appendSlice(alloc, &.{ "--cd", rest[0]["--cd=".len..] })
            else
                try args.appendSlice(alloc, rest[0..len]);
        }
        rest = rest[len..];
    }
    try args.appendSlice(alloc, rest);
    return try directCommand(alloc, args.items);
}

/// How many words the `wsl.exe` option that starts `args` takes, its value
/// included. Null where the Linux command starts: at `--`, `-e` or `--exec`,
/// or at the first word that is no option. The caller handles a leading ~.
fn wslOptionLen(args: []const [:0]const u8) ?usize {
    if (args.len == 0) return null;
    const arg = args[0];
    if (arg.len == 0 or arg[0] != '-' or std.mem.eql(u8, arg, "--") or
        std.mem.eql(u8, arg, "-e") or std.mem.eql(u8, arg, "--exec")) return null;
    for ([_][]const u8{ "-d", "--distribution", "--distribution-id", "-u", "--user", "--cd", "--shell-type" }) |option| {
        if (std.mem.eql(u8, arg, option)) return @min(2, args.len);
    }
    return 1;
}

/// Whether `command` runs `wsl.exe` with an option that picks the directory
/// WSL starts in.
pub fn wslNamesDirectory(command: Command) bool {
    if (!isWslCommand(command)) return false;
    var rest = command.direct[1..];
    if (rest.len != 0 and std.mem.eql(u8, rest[0], "~")) return true;
    while (wslOptionLen(rest)) |len| {
        if (isWslDirectoryOption(rest[0])) return true;
        rest = rest[len..];
    }
    return false;
}

fn resolveExecutableForArgv0(
    alloc: Allocator,
    argv: []const [:0]const u8,
    lookup: anytype,
) !?[]u8 {
    if (argv.len == 0) return try lookup(alloc, "wsl.exe");
    if (!isExecutableName(argv[0], "wsl") and !isExecutableName(argv[0], "wsl.exe")) return null;
    if (std.fs.path.isAbsolute(argv[0])) return try alloc.dupe(u8, argv[0]);
    return try lookup(alloc, "wsl.exe");
}

fn directCommand(alloc: Allocator, argv: []const []const u8) !Command {
    const args = try alloc.alloc([:0]const u8, argv.len);
    var filled: usize = 0;
    errdefer {
        for (args[0..filled]) |arg| alloc.free(arg);
        alloc.free(args);
    }
    for (argv, args) |arg, *dst| {
        dst.* = try alloc.dupeSentinel(u8, arg, 0);
        filled += 1;
    }
    return .{ .direct = args };
}

/// A program by bare name, for the profile list and the SSH lookup. The same
/// search `defaultCommand` uses for pwsh.exe, so the picker and a new tab agree
/// on what is installed: local absolute `PATH` entries only, quoted entries
/// understood, and guarded metadata handles (no reparse ancestor is followed).
fn lookupExecutable(alloc: Allocator, exe: []const u8) !?[]u8 {
    if (builtin.os.tag != .windows or std.mem.indexOfAny(u8, exe, "\\/:") != null) {
        var environ_map = try global.environ().createMap(alloc);
        defer environ_map.deinit();
        return try internal_os.path.expand(global.io(), alloc, &environ_map, exe);
    }
    // The built-in shells live in the system directory, where `defaultCommand`
    // takes them from, so the picker lists exactly the executable a new tab runs.
    if (std.ascii.eqlIgnoreCase(exe, "cmd.exe")) {
        return try DefaultShellHost.systemShell(alloc, "cmd.exe");
    } else if (std.ascii.eqlIgnoreCase(exe, "powershell.exe")) {
        return try DefaultShellHost.systemShell(alloc, windows_powershell_relative);
    }
    const path = envVarOwned(alloc, "PATH") catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer alloc.free(path);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const found = searchPath(&buf, exe, path, null, true, isLaunchableFile) orelse return null;
    return try alloc.dupe(u8, found);
}

/// Git for Windows' `bash.exe`, from the most to the least trustworthy source:
/// the install that `git.exe` on PATH belongs to, the install its installer
/// registered, and last a `bash.exe` on PATH that is not a WSL launcher.
///
/// The last source can name a `bash.exe` that is not Git's, such as MSYS2's or
/// Cygwin's; it is still offered as the "Git Bash" profile, as it was before
/// this lookup existed, and gets the same automatic shell integration.
///
/// A plain PATH search is not enough. The installer puts only `Git\cmd` on
/// PATH, so on a machine with WSL the first `bash.exe` is the launcher in
/// System32, and the "Git Bash" profile would open a Linux distribution.
fn lookupGitBash(alloc: Allocator, lookup: anytype) !?[]u8 {
    return try lookupGitBashWithHost(alloc, lookup, GitBashHost);
}

/// Hives `GitBashHost.registryInstallRoot` reads: HKCU, then HKLM.
const git_registry_hives = 2;

const GitBashHost = struct {
    fn fileExists(path: []const u8) bool {
        std.Io.Dir.cwd().access(global.io(), path, .{}) catch return false;
        return true;
    }

    /// `InstallPath` of the Git for Windows installer in hive `index`: the
    /// per-user install (0) is tried before the all-users one (1).
    fn registryInstallRoot(alloc: Allocator, index: usize) !?[]u8 {
        // Tests must not depend on whether this machine has Git installed.
        if (builtin.is_test) return null;
        const hives = [git_registry_hives]windows.HKEY{ windows.HKEY_CURRENT_USER, windows.HKEY_LOCAL_MACHINE };
        return try registryString(
            alloc,
            hives[index],
            std.unicode.utf8ToUtf16LeStringLiteral("SOFTWARE\\GitForWindows"),
            std.unicode.utf8ToUtf16LeStringLiteral("InstallPath"),
        );
    }

    fn systemRoot(alloc: Allocator) ![]u8 {
        return envVarOwned(alloc, "SystemRoot") catch |err| switch (err) {
            error.EnvironmentVariableMissing, error.InvalidWtf8 => try alloc.dupe(u8, "C:\\Windows"),
            else => |e| return e,
        };
    }
};

/// A non-empty `REG_SZ` value as UTF-8, or null when the key or value is
/// missing, not a string, or empty.
fn registryString(
    alloc: Allocator,
    hive: windows.HKEY,
    subkey: [*:0]const u16,
    name: [*:0]const u16,
) !?[]u8 {
    var buf: [windows.PATH_MAX_WIDE:0]u16 = undefined;
    var bytes: windows.DWORD = @sizeOf(@TypeOf(buf));
    const status = win32_sys.RegGetValueW(
        hive,
        subkey,
        name,
        win32_types.RRF.RT_REG_SZ | win32_types.RRF.ZEROONFAILURE,
        null,
        @ptrCast(&buf),
        &bytes,
    );
    if (status != @backingInt(windows.Win32Error.SUCCESS)) return null;
    // The size counts the terminator.
    if (bytes < @sizeOf(u16) or bytes % @sizeOf(u16) != 0) return null;
    const len = bytes / @sizeOf(u16) - 1;
    if (len == 0) return null;
    // WTF-8 holds any registry text, an unpaired surrogate included.
    return try std.unicode.wtf16LeToWtf8Alloc(alloc, buf[0..len]);
}

fn lookupGitBashWithHost(alloc: Allocator, lookup: anytype, comptime Host: type) !?[]u8 {
    if (try lookup(alloc, "git.exe")) |git_path| {
        defer alloc.free(git_path);
        if (try gitBashBesideGit(alloc, git_path, Host)) |path| return path;
    }

    // A hive can name an install that was removed while the other holds a
    // working one, so each root is checked before the next hive is read.
    for (0..git_registry_hives) |hive| {
        const root = (try Host.registryInstallRoot(alloc, hive)) orelse continue;
        defer alloc.free(root);
        if (try bashInInstall(alloc, root, Host)) |path| return path;
    }

    const path = (try lookup(alloc, "bash.exe")) orelse return null;
    errdefer alloc.free(path);
    const system_root = try Host.systemRoot(alloc);
    defer alloc.free(system_root);
    if (isWslBashLauncher(path, system_root)) {
        alloc.free(path);
        return null;
    }
    return path;
}

/// `bin\bash.exe` of the Git install `git_path` belongs to. `git.exe` lives in
/// `cmd` (what the installer adds to PATH), in `bin`, or in a MinGW
/// environment's `bin` (`mingw64\bin`); any other folder is not recognised as
/// part of an install, so a shim or an unrelated `git.exe` leads nowhere.
fn gitBashBesideGit(alloc: Allocator, git_path: []const u8, comptime Host: type) !?[]u8 {
    const dir = std.fs.path.dirname(git_path) orelse return null;
    var root = std.fs.path.dirname(dir) orelse return null;
    const leaf = std.fs.path.basename(dir);
    if (std.ascii.eqlIgnoreCase(leaf, "bin")) {
        const env = std.fs.path.basename(root);
        if (std.ascii.startsWithIgnoreCase(env, "mingw") or
            std.ascii.eqlIgnoreCase(env, "ucrt64") or
            std.ascii.eqlIgnoreCase(env, "clang64") or
            std.ascii.eqlIgnoreCase(env, "clangarm64"))
        {
            root = std.fs.path.dirname(root) orelse return null;
        }
    } else if (!std.ascii.eqlIgnoreCase(leaf, "cmd")) {
        return null;
    }

    return try bashInInstall(alloc, root, Host);
}

/// `bin\bash.exe` below the Git install `root`, when that file exists.
fn bashInInstall(alloc: Allocator, root: []const u8, comptime Host: type) !?[]u8 {
    const candidate = try std.fs.path.join(alloc, &.{ root, "bin", "bash.exe" });
    if (Host.fileExists(candidate)) return candidate;
    alloc.free(candidate);
    return null;
}

/// True for the `bash.exe` that starts WSL: the launcher in System32 (or its
/// SysWOW64 and Sysnative views) and the WindowsApps alias. Neither is Git
/// Bash, and shell integration cannot reach into the Linux side (the
/// environment it relies on does not cross into WSL), so a bash started there
/// would stay in POSIX mode.
fn isWslBashLauncher(path: []const u8, system_root: []const u8) bool {
    if (pathIsUnder(path, system_root)) return true;
    var it = std.mem.tokenizeAny(u8, path, "/\\");
    while (it.next()) |component| {
        if (std.ascii.eqlIgnoreCase(component, "WindowsApps")) return true;
    }
    return false;
}

/// Whether `path` is `dir` or below it, ignoring case and the kind of
/// separator, as Windows does.
fn pathIsUnder(path: []const u8, dir: []const u8) bool {
    const root = std.mem.trimEnd(u8, dir, "/\\");
    if (root.len == 0 or path.len <= root.len) return false;
    for (root, path[0..root.len]) |a, b| {
        if (isSeparator(a) and isSeparator(b)) continue;
        if (std.ascii.toLower(a) != std.ascii.toLower(b)) return false;
    }
    return isSeparator(path[root.len]);
}

/// `isWslBashLauncher` for a path from the command line, which shell
/// integration must leave alone.
pub fn isWslBashLauncherPath(alloc: Allocator, path: []const u8) !bool {
    const system_root = try GitBashHost.systemRoot(alloc);
    defer alloc.free(system_root);
    return isWslBashLauncher(path, system_root);
}

const WslOutputDrain = struct {
    /// The read end of a pipe opened for overlapped I/O, as
    /// `std.process.Child` makes a child's stdout and stderr.
    pipe: std.Io.File,
    /// Set when a read completes (manual reset; `ReadFile` resets it).
    io_event: windows.HANDLE,
    /// Set by `stop` (manual reset), and left set: the read in progress ends,
    /// and none starts after.
    stop_event: windows.HANDLE,
    stopping: std.atomic.Value(bool) = .init(false),
    bytes: ?[]u8 = null,
    /// Why it read no whole output: a read that failed, or that `stop`
    /// ended (`error.WslListCancelled`). Null when the pipe ended.
    err: ?anyerror = null,

    fn init(pipe: std.Io.File) !WslOutputDrain {
        const io_event = try win32_sys.createEventExW(null, null, win32_types.CREATE_EVENT_MANUAL_RESET, win32_types.EVENT_ALL_ACCESS);
        errdefer windows.CloseHandle(io_event);
        const stop_event = try win32_sys.createEventExW(null, null, win32_types.CREATE_EVENT_MANUAL_RESET, win32_types.EVENT_ALL_ACCESS);
        return .{ .pipe = pipe, .io_event = io_event, .stop_event = stop_event };
    }

    /// Ends the reader at once: the flag first, then the event its wait
    /// watches. A reader between reads sees the flag before its next one;
    /// one that started a read after its last look at the flag finds the
    /// event already set, cancels that read and waits for it to be done.
    /// Nothing needs to be tried again, so the join after it is bounded.
    fn stop(self: *WslOutputDrain) void {
        self.stopping.store(true, .release);
        _ = SetEvent(self.stop_event);
    }

    /// Reads the pipe to its end, at most 64 KiB, on its own thread, one
    /// overlapped read at a time (`readOnce`).
    fn run(self: *WslOutputDrain) void {
        const role_scope = thread_role.enter(.{ .worker = "wsl-drain" });
        defer role_scope.exit();
        const alloc = std.heap.page_allocator;
        var list: std.ArrayListUnmanaged(u8) = .empty;
        self.bytes = read: {
            var buf: [4096]u8 = undefined;
            while (true) {
                if (builtin.is_test) if (test_wsl_before_read) |hook| hook();
                if (self.stopping.load(.acquire)) break :read self.fail(&list, error.WslListCancelled);
                const read = self.readOnce(&buf) catch |err| break :read self.fail(&list, err);
                // The pipe's end.
                if (read == 0) break;
                if (list.items.len + read > wsl_output_max) break :read self.fail(&list, error.StreamTooLong);
                list.appendSlice(alloc, buf[0..read]) catch |err| break :read self.fail(&list, err);
            }
            break :read list.toOwnedSlice(alloc) catch |err| self.fail(&list, err);
        };
    }

    /// One overlapped read into `buf`, with an `OVERLAPPED` that lives until
    /// the kernel is done with it: its byte count, 0 at the pipe's end. A
    /// `stop` cancels the read and waits for it to complete before this
    /// returns, so `buf` is never written after.
    fn readOnce(self: *WslOutputDrain, buf: []u8) !windows.DWORD {
        var overlapped = std.mem.zeroes(win32_types.OVERLAPPED);
        overlapped.hEvent = self.io_event;
        if (win32_sys.ReadFile(self.pipe.handle, buf.ptr, @intCast(buf.len), null, &overlapped) == 0) switch (windows.GetLastError()) {
            .IO_PENDING => {},
            .BROKEN_PIPE, .HANDLE_EOF => return 0,
            else => |code| return windows.unexpectedError(code),
        };
        const events = [2]windows.HANDLE{ self.io_event, self.stop_event };
        const waited = win32_sys.WaitForMultipleObjects(events.len, &events, win32_types.FALSE, win32_types.INFINITE);
        if (waited != win32_types.WAIT_OBJECT_0) _ = win32_sys.CancelIoEx(self.pipe.handle, &overlapped);
        var transferred: windows.DWORD = 0;
        if (win32_sys.GetOverlappedResult(self.pipe.handle, &overlapped, &transferred, win32_types.TRUE) == 0) return switch (windows.GetLastError()) {
            .OPERATION_ABORTED => error.WslListCancelled,
            .BROKEN_PIPE, .HANDLE_EOF => 0,
            else => |code| windows.unexpectedError(code),
        };
        return transferred;
    }

    fn fail(self: *WslOutputDrain, list: *std.ArrayListUnmanaged(u8), err: anyerror) ?[]u8 {
        list.deinit(std.heap.page_allocator);
        self.err = err;
        return null;
    }

    fn deinit(self: *WslOutputDrain) void {
        if (self.bytes) |bytes| std.heap.page_allocator.free(bytes);
        windows.CloseHandle(self.io_event);
        windows.CloseHandle(self.stop_event);
    }
};

extern "kernel32" fn SetEvent(event: windows.HANDLE) callconv(.winapi) win32_types.BOOL;

/// Tests only: called by a drain before each read, on its own thread
/// (`WslOutputDrain.run`), so a test can hold it there.
var test_wsl_before_read: if (builtin.is_test) ?*const fn () void else void = if (builtin.is_test) null else {};

fn listWslDistros(alloc: Allocator, exe_path: []const u8) ![][]u8 {
    var env = try global.environ().createMap(alloc);
    defer env.deinit();
    return listWslDistrosIn(alloc, exe_path, &env);
}

/// Pins the encoding `wsl -l -q` writes in, so `decodeWslList` reads it
/// without a guess: UTF-16LE, by leaving `WSL_UTF8` out of its environment.
/// The WSL of the open source (`WslClient::Main`, microsoft/WSL) writes
/// UTF-8 only when `WSL_UTF8` is exactly "1", and UTF-16 otherwise. WSL
/// 0.64.0 (July 2022) added it as an opt-in to force UTF-8, so the versions
/// before it, and the inbox WSL of Windows 10, write UTF-16 whatever it is
/// (inferred from that opt-in, not run). An inherited `WSL_UTF8`, in any
/// case (the map compares names as Windows does), would otherwise decide it.
fn pinWslOutputEncoding(env: *std.process.Environ.Map) void {
    _ = env.swapRemove("WSL_UTF8");
}

/// Tests only: called with the `wsl -l -q` child's spawn options just
/// before it would be spawned (`listWslDistrosIn`); an error it returns ends
/// the list there.
var test_wsl_list_spawn: if (builtin.is_test) ?*const fn (*const std.process.SpawnOptions) anyerror!void else void = if (builtin.is_test) null else {};

/// `listWslDistros` with `env` (this process's) for `wsl.exe`'s
/// environment, which it pins first (`pinWslOutputEncoding`).
fn listWslDistrosIn(alloc: Allocator, exe_path: []const u8, env: *std.process.Environ.Map) ![][]u8 {
    pinWslOutputEncoding(env);
    const io = global.io();
    const options: std.process.SpawnOptions = .{
        .argv = &.{ exe_path, "-l", "-q" },
        .environ_map = env,
        .stdin = .ignore,
        .stdout = .pipe,
        // Its errors are read on a failure, wherever wsl.exe writes them: the
        // Store WSL writes them to stdout, and the inbox stub's stream is not
        // known. A success's warnings on stderr are not distribution names.
        .stderr = .pipe,
        .create_no_window = true,
    };

    if (builtin.is_test) if (test_wsl_list_spawn) |hook| try hook(&options);
    var child = try windows_ext.spawnChildHoldingInheritLock(io, options);
    var child_running = true;
    errdefer {
        if (child_running) child.kill(io);
    }

    const stdout = child.stdout orelse {
        child.kill(io);
        return error.Unexpected;
    };
    const stderr = child.stderr orelse {
        child.kill(io);
        return error.Unexpected;
    };

    // Drain concurrently so a large distro list cannot fill an anonymous
    // pipe and prevent wsl.exe from reaching the signaled state below. Every
    // path joins the threads before `child.wait()` closes the pipes
    // (`joinWslDrains`).
    var drain: WslOutputDrain = try .init(stdout);
    defer drain.deinit();
    var errors: WslOutputDrain = try .init(stderr);
    defer errors.deinit();
    // No thread reads the pipes yet: the errdefer may kill.
    const drain_thread = try std.Thread.spawn(.{}, WslOutputDrain.run, .{&drain});
    const errors_thread = std.Thread.spawn(.{}, WslOutputDrain.run, .{&errors}) catch |err| {
        win32_sys.terminateProcess(child.id.?, 1) catch {};
        joinWslDrains(&.{&drain}, &.{drain_thread});
        _ = child.wait(io) catch {};
        child_running = false;
        return err;
    };
    const drains = [_]*WslOutputDrain{ &drain, &errors };
    const threads = [_]std.Thread{ drain_thread, errors_thread };

    win32_sys.waitForSingleObjectEx(child.id.?, wsl_list_timeout_ms, false) catch |err| {
        if (err == error.WaitTimeOut) log.warn("WSL distro enumeration timed out exe={s} timeout_ms={}", .{
            exe_path,
            wsl_list_timeout_ms,
        });
        win32_sys.terminateProcess(child.id.?, 1) catch {};
        joinWslDrains(&drains, &threads);
        _ = child.wait(io) catch {};
        child_running = false;
        return if (err == error.WaitTimeOut) error.WslListTimeout else err;
    };

    joinWslDrains(&drains, &threads);
    // The whole exit code, before `child.wait()` keeps only its low byte: a
    // crash whose code ends in a zero byte is no success.
    var code: windows.DWORD = undefined;
    const exit_code: ?u32 = if (win32_sys.GetExitCodeProcess(child.id.?, &code) != 0) code else null;
    _ = try child.wait(io);
    child_running = false;
    // Stdout read whole to the pipe's end, or the list is not complete: a
    // read that failed or was stopped may have cut it short.
    if (drain.err) |err| {
        return err;
    }
    return wslDistrosFrom(alloc, .{
        .exit_code = exit_code,
        .output = drain.bytes orelse "",
        // Stderr is read only to tell an absence from a failure, when
        // wsl.exe failed. One that could not be read whole is left out, its
        // error with it: without it an absence reads as a failure at worst,
        // which stays incomplete and is tried again.
        .errors = if (errors.err == null) errors.bytes orelse "" else "",
    }, &wslDistroRegistered);
}

/// The most `WslOutputDrain` reads from one pipe.
const wsl_output_max = 64 * 1024;

/// How long a drain is given to end on its own once `wsl.exe` has ended.
const wsl_drain_grace_ms = 500;

/// Joins the drain threads of a `wsl -l -q` that has ended, or been
/// terminated, while its pipes are still open. `child.wait()` and `kill()`
/// close them, and a thread still reading a handle closed under it could
/// read another object's data once Windows reuses the value. A drain still
/// reading after `wsl_drain_grace_ms` (a process `wsl.exe` started may still
/// hold the pipe's write end; inferred, not seen) is stopped
/// (`WslOutputDrain.stop`), which ends it without a retry, and counts as
/// failed.
fn joinWslDrains(drains: []const *WslOutputDrain, threads: []const std.Thread) void {
    for (drains, threads) |drain, thread| {
        win32_sys.waitForSingleObjectEx(thread.getHandle(), wsl_drain_grace_ms, false) catch drain.stop();
        thread.join();
    }
}

/// How `wsl -l -q` ended (`listWslDistros`): its whole exit code (null
/// when it could not be read; WSL's own errors exit -1, 0xFFFFFFFF) and
/// what it wrote to stdout, where wsl.exe also writes its errors. The seam a
/// test fills to stand for any WSL there is.
const WslListRun = struct {
    exit_code: ?u32,
    output: []const u8,
    /// What it wrote to stderr, read only on a failure.
    errors: []const u8 = "",
};

/// Why WSL lists no distribution and never will until the user changes
/// something (`classifyWslList`): a complete answer, not a failure.
const WslAbsence = enum {
    /// The inbox `wsl.exe` of Windows 11 24H2 with WSL not installed.
    not_installed,
    /// WSL's optional component is not enabled.
    not_enabled,
    /// WSL is there with no distribution, as versions before 2025 reported
    /// it as an error for `wsl -l` (whether also with `-q` is not known).
    no_distributions,
};

const WslListOutcome = union(enum) {
    /// The distributions listed (none, too, is a complete answer), WSL's
    /// own service distributions left out.
    distros: [][]u8,
    /// WSL is absent: complete, with no distribution.
    absent: WslAbsence,
    /// Anything else (the service failed, an unknown error): incomplete,
    /// so discovery is tried again.
    failed,
};

/// What `wsl -l -q` answered, read without running it. From WSL's own source
/// (`ListDistributionsHelper`, `WslClient::Main` and `wslutil::ErrorToString`,
/// microsoft/WSL, open since 2025) and reported output, not from a machine
/// without WSL:
/// - exit 0: its distributions, one a line, from stdout, in the UTF-16LE
///   `listWslDistros` pins (`decodeWslList`). With `-q` the WSL of the open
///   source never fails for having none: it writes nothing.
/// - a failure (exit -1 from that WSL) names its error after "Error code:"
///   as `Wsl/<context>/<NAME>` (or the HRESULT in hex), untranslated, on
///   stdout. `WSL_E_WSL_OPTIONAL_COMPONENT_REQUIRED`, or `0x8007019e`
///   (`ERROR_LINUX_SUBSYSTEM_NOT_PRESENT`) from older versions, is the
///   optional component not enabled. `WSL_E_DEFAULT_DISTRO_NOT_FOUND` is no
///   distribution, as versions before 2025 reported `wsl -l` (microsoft/WSL
///   #9338); whether they failed so with `-q` is not known, and today's WSL
///   prints no code for it at all, so this reads only such an older output.
/// - exit 1 with "wsl.exe --install": the inbox stub of Windows 11 24H2 with
///   WSL not installed ("…is not installed. You can install by running
///   'wsl.exe --install'."), which aborts its "Press any key to install"
///   prompt with no console input. That is a third party's report of a
///   console launch (rancher-desktop#7975); that the stub answers so when
///   discovery starts it, with no window and no stdin, is inferred. A stub
///   that waits for a key instead times the list out, which stays a failure
///   as before. The stub is not open source, so its stream is not known
///   either: a failure's stdout and stderr are both read. The Store WSL's
///   own errors exit -1, so its messages that suggest
///   `wsl.exe --install --no-distribution` are not taken for the stub.
/// Anything else is a failure. The returned names are `alloc`'s.
fn classifyWslList(alloc: Allocator, run: WslListRun) Allocator.Error!WslListOutcome {
    const exit_code = run.exit_code orelse return .failed;
    if (exit_code == 0) {
        // Not a whole list (cut short, or not the pinned encoding): no
        // complete list.
        const list = try decodeWslList(alloc, run.output) orelse return .failed;
        defer alloc.free(list);
        return .{ .distros = try parseWslDistros(alloc, list) };
    }
    // A failure's message, its encoding guessed: it is only searched for
    // an error's code, which a guess finds only where the output has it.
    const out = try decodeWslOutput(alloc, run.output);
    defer alloc.free(out);
    const err = try decodeWslOutput(alloc, run.errors);
    defer alloc.free(err);
    const text = try std.mem.concat(alloc, u8, &.{ out, "\n", err });
    defer alloc.free(text);
    if (std.ascii.findIgnoreCase(text, "WSL_E_DEFAULT_DISTRO_NOT_FOUND") != null) return .{ .absent = .no_distributions };
    if (std.ascii.findIgnoreCase(text, "WSL_E_WSL_OPTIONAL_COMPONENT_REQUIRED") != null or
        std.ascii.findIgnoreCase(text, "0x8007019e") != null) return .{ .absent = .not_enabled };
    if (exit_code == 1 and std.ascii.findIgnoreCase(text, "wsl.exe --install") != null) return .{ .absent = .not_installed };
    return .failed;
}

/// `classifyWslList` as discovery takes it: the distributions, none when WSL
/// is absent (a complete list), or `error.WslListFailed` (incomplete). WSL's
/// own answer of none (an empty list, or "no distribution") is checked
/// against the distributions Windows has registered (`registered`,
/// `wslDistroRegistered`): a list that came back empty (microsoft/WSL#41937)
/// or a wrong "no distribution" (stale binaries) is not taken as complete.
/// WSL not installed or not enabled is: a distribution still registered then
/// is a leftover that cannot run.
fn wslDistrosFrom(alloc: Allocator, run: WslListRun, registered: *const fn () bool) ![][]u8 {
    return switch (try classifyWslList(alloc, run)) {
        .distros => |names| distros: {
            if (names.len != 0 or !registered()) break :distros names;
            alloc.free(names);
            log.warn("WSL listed no distribution though one is registered; the profile list is incomplete", .{});
            break :distros error.WslListFailed;
        },
        .absent => |why| absent: {
            if (why == .no_distributions and registered()) {
                log.warn("WSL answered it has no distribution ({t}) though one is registered; the profile list is incomplete", .{why});
                break :absent error.WslListFailed;
            }
            log.info("WSL has no distribution to list ({t}); the profile list is complete without one", .{why});
            break :absent try alloc.alloc([]u8, 0);
        },
        .failed => failed: {
            log.warn("WSL distro enumeration exited unsuccessfully exit_code={?d}", .{run.exit_code});
            break :failed error.WslListFailed;
        },
    };
}

/// Whether Windows has a WSL distribution registered for this user, one not
/// of the service distributions (`isWslServiceDistro`): the subkeys of
/// `HKCU\Software\Microsoft\Windows\CurrentVersion\Lxss` and their
/// `DistributionName`, the key Windows Terminal's `WslDistroGenerator` reads.
fn wslDistroRegistered() bool {
    if (builtin.os.tag != .windows) return false;
    var registry: LxssRegistry = .{};
    return lxssRecordsDistribution(&registry);
}

/// A step of reading Windows' record of the WSL distributions: what it
/// found, that there is nothing there, or that it could not be read.
fn LxssRead(comptime T: type) type {
    return union(enum) { found: T, missing, failed };
}

/// The most subkeys `lxssRecordsDistribution` reads.
const lxss_subkeys_max = 256;

/// Whether `reader` (`LxssRegistry`, or a test's) records a WSL distribution
/// other than WSL's service ones: false only when it records none for sure.
/// No key, or none past the last subkey, is none; a subkey without a
/// `DistributionName` is no distribution, as Windows Terminal skips it.
/// Anything it cannot read (the key, a subkey, a name) counts as one
/// registered, and so does a subkey past the most it reads: an answer of
/// none from WSL is then not taken as complete, which errs toward trying
/// again. Windows Terminal also skips some subkeys this counts (`Modern`
/// ones, and names not 38 characters long), which errs the same way.
fn lxssRecordsDistribution(reader: anytype) bool {
    switch (reader.open()) {
        .found => {},
        .missing => return false,
        .failed => return true,
    }
    defer reader.close();
    var index: u32 = 0;
    while (true) : (index += 1) {
        var name_buf: [256:0]u16 = undefined;
        const name = switch (reader.subkey(index, &name_buf)) {
            .found => |name| name,
            .missing => return false,
            .failed => return true,
        };
        if (index == lxss_subkeys_max) return true;
        var text_buf: [1024]u8 = undefined;
        const distro = switch (reader.distributionName(name, &text_buf)) {
            .found => |distro| distro,
            .missing => continue,
            .failed => return true,
        };
        if (!isWslServiceDistro(distro)) return true;
    }
}

/// `lxssRecordsDistribution`'s reader of the registry, the current user's.
const LxssRegistry = struct {
    key: windows.HKEY = undefined,

    // The Win32 errors these tell apart.
    const error_file_not_found = 2;
    const error_no_more_items = 259;

    fn open(self: *LxssRegistry) LxssRead(void) {
        const path = std.unicode.utf8ToUtf16LeStringLiteral("Software\\Microsoft\\Windows\\CurrentVersion\\Lxss");
        return switch (win32_sys.RegOpenKeyExW(windows.HKEY_CURRENT_USER, path, 0, win32_types.KEY_READ, &self.key)) {
            0 => .{ .found = {} },
            error_file_not_found => .missing,
            else => .failed,
        };
    }

    fn close(self: *LxssRegistry) void {
        _ = win32_sys.RegCloseKey(self.key);
    }

    fn subkey(self: *LxssRegistry, index: u32, buf: *[256:0]u16) LxssRead([:0]const u16) {
        var len: u32 = buf.len;
        return switch (RegEnumKeyExW(self.key, index, buf, &len, null, null, null, null)) {
            0 => found: {
                buf[len] = 0;
                break :found .{ .found = buf[0..len :0] };
            },
            error_no_more_items => .missing,
            else => .failed,
        };
    }

    /// The subkey's `DistributionName`, as WTF-8 in `out`. An empty one is
    /// none; one of another type, or too long for `out`, cannot be read.
    fn distributionName(self: *LxssRegistry, name: [:0]const u16, out: []u8) LxssRead([]const u8) {
        var buf: [windows.PATH_MAX_WIDE:0]u16 = undefined;
        var bytes: windows.DWORD = @sizeOf(@TypeOf(buf));
        switch (win32_sys.RegGetValueW(
            self.key,
            name,
            std.unicode.utf8ToUtf16LeStringLiteral("DistributionName"),
            win32_types.RRF.RT_REG_SZ,
            null,
            @ptrCast(&buf),
            &bytes,
        )) {
            0 => {},
            error_file_not_found => return .missing,
            else => return .failed,
        }
        // The size counts the terminator.
        if (bytes < @sizeOf(u16) or bytes % @sizeOf(u16) != 0) return .failed;
        const len = bytes / @sizeOf(u16) - 1;
        if (len == 0) return .missing;
        var fixed: std.heap.FixedBufferAllocator = .init(out);
        const text = std.unicode.wtf16LeToWtf8Alloc(fixed.allocator(), buf[0..len]) catch return .failed;
        return .{ .found = text };
    }
};

extern "advapi32" fn RegEnumKeyExW(
    key: windows.HKEY,
    index: u32,
    name: [*]u16,
    name_len: *u32,
    reserved: ?*u32,
    class: ?[*]u16,
    class_len: ?*u32,
    last_write: ?*windows.FILETIME,
) callconv(.winapi) i32;

/// A failure's message from wsl.exe as UTF-8, its encoding guessed: the
/// Windows 11 24H2 inbox stub's is not known, and may not follow
/// `pinWslOutputEncoding`. UTF-16 is told by its byte order mark, or by a
/// zero byte in an odd place (every ASCII character has one, the line ends
/// included), so an even-length UTF-8 answer is not read as UTF-16. A last
/// odd byte is left out. Only searched for an error's code
/// (`classifyWslList`); a list is never read so (`decodeWslList`).
fn decodeWslOutput(alloc: Allocator, raw: []const u8) Allocator.Error![]u8 {
    if (!wslOutputUtf16(raw)) return try alloc.dupe(u8, raw);
    return wslUtf16ToUtf8(alloc, raw[0 .. raw.len - raw.len % 2]);
}

/// UTF-16LE bytes (an even count) as UTF-8, a byte order mark left out. An
/// unpaired surrogate is kept as WTF-8.
fn wslUtf16ToUtf8(alloc: Allocator, raw: []const u8) Allocator.Error![]u8 {
    // `bytesAsSlice` gives align(1) units, and the decoder wants align(2).
    const unaligned = std.mem.bytesAsSlice(u16, raw);
    const aligned = try alloc.alloc(u16, unaligned.len);
    defer alloc.free(aligned);
    @memcpy(aligned, unaligned);
    const data: []const u16 = if (aligned.len > 0 and aligned[0] == 0xFEFF) aligned[1..] else aligned;
    return std.unicode.wtf16LeToWtf8Alloc(alloc, data);
}

/// `wsl -l -q`'s list as UTF-8, read as the UTF-16LE `listWslDistros` pins
/// (`pinWslOutputEncoding`) and as nothing else, or null when it is no whole
/// list:
/// - an odd byte count: UTF-16 is written in whole units;
/// - a last line with no line end: `wsl -l -q` ends every name, the last
///   too, with one (`wprintf(L"%s\n", ...)`). NULs after it are allowed
///   (`parseWslDistros` drops them);
/// - a list whose only zero high bytes are its last line end's and the NULs
///   after it. Every WSL ends its lines with CR LF, whose CR has one, and so
///   does every ASCII character; 8-bit text ending in a line end and a NUL
///   reads the same, so its encoding is not known.
/// Output in another encoding (from a WSL that ignored the pin, or UTF-16
/// cut short so that it looks like UTF-8) is thereby no whole list either.
/// A cut that falls just after a line end cannot be told from a whole list.
fn decodeWslList(alloc: Allocator, raw: []const u8) Allocator.Error!?[]u8 {
    if (raw.len % 2 != 0) return null;
    const start: usize = if (raw.len >= 2 and raw[0] == 0xFF and raw[1] == 0xFE) 2 else 0;
    // The units before the NULs at the end.
    var end = raw.len;
    while (end >= start + 2 and raw[end - 2] == 0 and raw[end - 1] == 0) end -= 2;
    if (end == start) return try alloc.dupe(u8, "");
    if (raw[end - 2] != '\n' or raw[end - 1] != 0) return null;
    const known = for (raw[start .. end - 2], 0..) |byte, at| {
        if (at % 2 == 1 and byte == 0) break true;
    } else false;
    if (!known) return null;
    return try wslUtf16ToUtf8(alloc, raw[start..end]);
}

/// Whether wsl.exe wrote `raw` as UTF-16: a byte order mark, or a zero byte
/// in an odd place (`decodeWslOutput`).
fn wslOutputUtf16(raw: []const u8) bool {
    const bom = raw.len >= 2 and raw[0] == 0xFF and raw[1] == 0xFE;
    return raw.len >= 2 and (bom or for (raw, 0..) |byte, at| {
        if (at % 2 == 1 and byte == 0) break true;
    } else false);
}

/// The distribution names in `wsl -l -q`'s output, one a line, the service
/// distributions of Docker Desktop and Rancher Desktop left out (as Windows
/// Terminal does).
fn parseWslDistros(alloc: Allocator, text: []const u8) Allocator.Error![][]u8 {
    var result: std.ArrayList([]u8) = .empty;
    errdefer {
        for (result.items) |name| alloc.free(name);
        result.deinit(alloc);
    }
    var it = std.mem.splitAny(u8, text, "\r\n");
    while (it.next()) |line_raw| {
        const line = std.mem.trim(u8, line_raw, " \t\r\n\x00");
        if (line.len == 0) continue;
        if (isWslServiceDistro(line)) continue;
        const name = try alloc.dupe(u8, line);
        errdefer alloc.free(name);
        try result.append(alloc, name);
    }
    return try result.toOwnedSlice(alloc);
}

/// Returns true for WSL distros that are internal service distributions
/// (not intended for interactive use). Matches Windows Terminal's filtering.
fn isWslServiceDistro(name: []const u8) bool {
    return asciiStartsWithIgnoreCase(name, "docker-desktop") or
        asciiStartsWithIgnoreCase(name, "rancher-desktop");
}

fn asciiStartsWithIgnoreCase(haystack: []const u8, prefix: []const u8) bool {
    if (haystack.len < prefix.len) return false;
    return std.ascii.eqlIgnoreCase(haystack[0..prefix.len], prefix);
}

fn deinitOwnedStringList(alloc: Allocator, values: []const []u8) void {
    for (values) |value| alloc.free(value);
    alloc.free(values);
}

fn defaultWindowsHome(alloc: Allocator) !?[]const u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (try internal_os.windows_ext.knownFolderPathUtf8(
        &internal_os.windows_ext.FOLDERID_Profile,
        &buf,
    )) |path| {
        return try alloc.dupe(u8, path);
    }

    return null;
}

fn isExecutableName(path: []const u8, exe: []const u8) bool {
    return std.ascii.eqlIgnoreCase(std.fs.path.basename(path), exe);
}

/// Whether a `wsl.exe` option picks the directory WSL starts in.
fn isWslDirectoryOption(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "--cd") or std.mem.startsWith(u8, arg, "--cd=");
}

const isWindowsUriPath = internal_os.path.isWindowsUriPath;
const isUncUriPath = internal_os.path.isUncUriPath;
pub const isDriveAbsolutePath = internal_os.path.isDriveAbsolutePath;

/// A drive-absolute path that is not a network or device path and not on a
/// network drive, so a metadata query cannot wait on a network timeout.
fn isOnLocalDrive(path: []const u8) bool {
    return isDriveAbsolutePath(path) and
        !internal_os.path.isNetworkOrDevicePath(path) and
        internal_os.windows_ext.driveTypeForLetter(path[0]) != internal_os.windows_ext.DRIVE_REMOTE;
}

/// `value` without one pair of enclosing double quotes, if it has them.
fn stripOuterQuotes(value: []const u8) []const u8 {
    if (value.len >= 2 and value[0] == '"' and value[value.len - 1] == '"')
        return value[1 .. value.len - 1];
    return value;
}

fn isExeOrCom(extension: []const u8) bool {
    return std.ascii.eqlIgnoreCase(extension, ".exe") or
        std.ascii.eqlIgnoreCase(extension, ".com");
}

pub const isSafeWindowsPath = internal_os.path.isSafeWindowsPath;

fn isObviouslyInvalidWindowsCurrentDirectory(path: []const u8) bool {
    return path.len == 0 or
        std.mem.eql(u8, path, "\\") or
        std.mem.eql(u8, path, "\\\\") or
        std.mem.eql(u8, path, "/") or
        std.mem.startsWith(u8, path, "\\\\wsl.localhost\\") or
        std.mem.startsWith(u8, path, "\\\\wsl$\\");
}

fn isSeparator(c: u8) bool {
    return c == '/' or c == '\\';
}

fn trimLeadingSeparators(path: []const u8) []const u8 {
    return std.mem.trimStart(u8, path, "/\\");
}

const normalizeWslPath = internal_os.path.normalizeWslPath;
const uriPathToWindows = internal_os.path.uriPathToWindows;

fn appendNormalizedPath(
    buf: *std.ArrayList(u8),
    alloc: Allocator,
    path: []const u8,
) !void {
    for (path) |c| try buf.append(alloc, if (c == '\\') '/' else c);
}

/// A machine for `defaultCommandWithHost`: the `pwsh.exe` on `PATH` (null when
/// none is launchable) and which shells live in the system directory. Asking
/// for `wsl.exe` fails the test: the default never looks for it.
fn FakeDefaultShellHost(
    comptime pwsh: ?[]const u8,
    comptime system_shells: []const []const u8,
) type {
    return struct {
        fn findPwsh(a: Allocator) !?[]u8 {
            return if (pwsh) |path| try a.dupe(u8, path) else null;
        }

        fn systemShell(a: Allocator, relative: []const u8) !?[]u8 {
            try std.testing.expect(!std.ascii.eqlIgnoreCase(relative, "wsl.exe"));
            inline for (system_shells) |shell| {
                if (std.mem.eql(u8, shell, relative))
                    return try std.fs.path.join(a, &.{ "C:\\WINDOWS\\system32", relative });
            }
            return null;
        }

        fn systemPath(_: Allocator, _: []const u8) !?[]u8 {
            return null;
        }
    };
}

fn expectDefaultShell(expected: []const u8, command: Command) !void {
    defer command.deinit(std.testing.allocator);
    try std.testing.expect(command == .direct);
    try std.testing.expectEqual(@as(usize, 1), command.direct.len);
    try std.testing.expectEqualStrings(expected, command.direct[0]);
}

const test_pwsh = "C:\\Program Files\\PowerShell\\7\\pwsh.exe";
const test_windows_powershell = "C:\\WINDOWS\\system32\\WindowsPowerShell\\v1.0\\powershell.exe";
const test_cmd = "C:\\WINDOWS\\system32\\cmd.exe";

test "default command prefers pwsh, then Windows PowerShell, then cmd" {
    const alloc = std.testing.allocator;
    const all_system = [_][]const u8{ windows_powershell_relative, "cmd.exe" };

    try expectDefaultShell(test_pwsh, try defaultCommandWithHost(alloc, FakeDefaultShellHost(test_pwsh, &all_system)));
    try expectDefaultShell(test_windows_powershell, try defaultCommandWithHost(alloc, FakeDefaultShellHost(null, &all_system)));
    try expectDefaultShell(test_cmd, try defaultCommandWithHost(alloc, FakeDefaultShellHost(null, &.{"cmd.exe"})));
    // pwsh and cmd alone: pwsh still wins over the shells that are missing.
    try expectDefaultShell(test_pwsh, try defaultCommandWithHost(alloc, FakeDefaultShellHost(test_pwsh, &.{"cmd.exe"})));
}

test "default command falls back to bare cmd.exe when the system directory is unavailable" {
    try expectDefaultShell("cmd.exe", try defaultCommandWithHost(std.testing.allocator, FakeDefaultShellHost(null, &.{})));
}

test "cmd fallback uses absolute system path when guarded discovery rejects it" {
    const Host = struct {
        fn findPwsh(_: Allocator) !?[]u8 {
            return null;
        }
        fn systemShell(_: Allocator, _: []const u8) !?[]u8 {
            return null;
        }
        fn systemPath(a: Allocator, relative: []const u8) !?[]u8 {
            try std.testing.expectEqualStrings("cmd.exe", relative);
            return try a.dupe(u8, test_cmd);
        }
    };
    const alloc = std.testing.allocator;
    try expectDefaultShell(test_cmd, try defaultCommandWithHost(alloc, Host));
    const recovery = try commandPromptWithHost(alloc, Host, &.{"/D"});
    defer recovery.deinit(alloc);
    try std.testing.expectEqualStrings(test_cmd, recovery.direct[0]);
    try std.testing.expectEqualStrings("/D", recovery.direct[1]);
}

test "default command never picks WSL, which only the picker or an explicit command starts" {
    // wsl.exe is installed and answering as far as the profile picker is
    // concerned; the fake host fails the test if the default asks for it.
    const alloc = std.testing.allocator;
    try expectDefaultShell(test_cmd, try defaultCommandWithHost(alloc, FakeDefaultShellHost(null, &.{ "wsl.exe", "cmd.exe" })));
    try expectDefaultShell(test_pwsh, try defaultCommandWithHost(alloc, FakeDefaultShellHost(test_pwsh, &.{ "wsl.exe", "cmd.exe" })));
}

test "the picker starts on the profile the default command runs, not on WSL" {
    const profiles = [_]Profile{
        .{ .kind = .wsl_default, .key = "wsl-default", .label = "WSL (Default)", .command = .{ .direct = &.{"C:\\WINDOWS\\system32\\wsl.exe"} } },
        .{ .kind = .wsl_distro, .key = "wsl:Ubuntu", .label = "WSL: Ubuntu", .command = .{ .direct = &.{ "C:\\WINDOWS\\system32\\wsl.exe", "-d", "Ubuntu" } } },
        .{ .kind = .pwsh, .key = "pwsh.exe", .label = "PowerShell", .command = .{ .direct = &.{test_pwsh} } },
        .{ .kind = .powershell, .key = "powershell.exe", .label = "Windows PowerShell", .command = .{ .direct = &.{test_windows_powershell} } },
        .{ .kind = .cmd, .key = "cmd.exe", .label = "Command Prompt", .command = .{ .direct = &.{test_cmd} } },
    };
    try std.testing.expectEqual(@as(?usize, 2), profileIndexForDefaultCommand(&profiles, .{ .direct = &.{test_pwsh} }));
    try std.testing.expectEqual(@as(?usize, 3), profileIndexForDefaultCommand(&profiles, .{ .direct = &.{test_windows_powershell} }));
    try std.testing.expectEqual(@as(?usize, 4), profileIndexForDefaultCommand(&profiles, .{ .direct = &.{"cmd.exe"} }));
    // A pwsh that is not in the list (the picker found none) leaves the choice to the caller.
    try std.testing.expectEqual(@as(?usize, null), profileIndexForDefaultCommand(profiles[0..2], .{ .direct = &.{test_pwsh} }));
    // A command that is none of the three shells is not this function's to map.
    try std.testing.expectEqual(@as(?usize, null), profileIndexForDefaultCommand(&profiles, .{ .direct = &.{"C:\\WINDOWS\\system32\\wsl.exe"} }));
    try std.testing.expectEqual(@as(?usize, null), profileIndexForDefaultCommand(&profiles, .{ .shell = "pwsh.exe" }));
}

test "the recovery command keeps /D through launch preparation" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const recovery = try recoveryCommand(alloc);
    defer recovery.deinit(alloc);
    for ([_]bool{ false, true }) |utf8_console| {
        const prepared = try prepareCommand(alloc, recovery, null, false, utf8_console);
        defer if (prepared.direct.ptr != recovery.direct.ptr) prepared.deinit(alloc);
        try std.testing.expect(prepared == .direct);
        try std.testing.expect(std.ascii.eqlIgnoreCase(std.fs.path.basename(prepared.direct[0]), "cmd.exe"));
        // /D stays the first switch, ahead of anything the UTF-8 preamble adds.
        try std.testing.expectEqualStrings("/D", prepared.direct[1]);
        // The preamble names chcp by its system path, never as a bare word
        // cmd would look for in the pane's folder first.
        if (prepared.direct.len > 2) {
            try std.testing.expect(utf8_console);
            try std.testing.expect(isPlainCmdPath(prepared.direct[3][0 .. prepared.direct[3].len - " 65001 >nul".len]));
            try std.testing.expect(std.mem.endsWith(u8, prepared.direct[3], "\\chcp.com 65001 >nul"));
        }
    }
}

test "recovery command is cmd /D even when PowerShell is installed" {
    const alloc = std.testing.allocator;
    const all_system = [_][]const u8{ windows_powershell_relative, "cmd.exe" };
    const with_cmd = try commandPromptWithHost(alloc, FakeDefaultShellHost(test_pwsh, &all_system), &.{"/D"});
    defer with_cmd.deinit(alloc);
    try std.testing.expect(with_cmd == .direct);
    try std.testing.expectEqual(@as(usize, 2), with_cmd.direct.len);
    try std.testing.expectEqualStrings(test_cmd, with_cmd.direct[0]);
    try std.testing.expectEqualStrings("/D", with_cmd.direct[1]);

    const bare = try commandPromptWithHost(alloc, FakeDefaultShellHost(test_pwsh, &.{windows_powershell_relative}), &.{"/D"});
    defer bare.deinit(alloc);
    try std.testing.expectEqualStrings("cmd.exe", bare.direct[0]);
    try std.testing.expectEqualStrings("/D", bare.direct[1]);

    // The default command itself carries no switch.
    try expectDefaultShell(test_cmd, try defaultCommandWithHost(alloc, FakeDefaultShellHost(null, &.{"cmd.exe"})));
}

/// The bytes `FSCTL_GET_REPARSE_POINT` returns for an App Execution Alias made
/// of `strings`: header, version 3, each string NUL-terminated.
fn appExecLinkRecord(alloc: Allocator, strings: []const []const u8) ![]u8 {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(alloc);
    try body.appendSlice(alloc, &.{ 3, 0, 0, 0 });
    for (strings) |text| {
        const wide = try std.unicode.utf8ToUtf16LeAlloc(alloc, text);
        defer alloc.free(wide);
        try body.appendSlice(alloc, std.mem.sliceAsBytes(wide));
        try body.appendSlice(alloc, &.{ 0, 0 });
    }
    var record: std.ArrayList(u8) = .empty;
    errdefer record.deinit(alloc);
    try record.appendSlice(alloc, &.{ 0x1b, 0x00, 0x00, 0x80 });
    try record.appendSlice(alloc, &std.mem.toBytes(std.mem.nativeToLittle(u16, @intCast(body.items.len))));
    try record.appendSlice(alloc, &.{ 0, 0 });
    try record.appendSlice(alloc, body.items);
    return try record.toOwnedSlice(alloc);
}

/// Creates an empty file `name` in `dir` and makes it an App Execution Alias to
/// `target`, as the Store does for an installed package. Skips the test where
/// the volume refuses a reparse point.
fn createTestAppExecLink(dir: std.Io.Dir, name: []const u8, target: []const u8) !void {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    // Reopen it for the reparse write, without following what it will become.
    (try dir.createFile(std.testing.io, name, .{})).close(std.testing.io);
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = path_buf[0..try dir.realPathFile(std.testing.io, name, &path_buf)];
    const path_w = try prefixed_path.sliceToPrefixedFileW(path);
    const handle = win32_sys.CreateFileW(
        path_w.span().ptr,
        win32_types.GENERIC_WRITE,
        0,
        null,
        win32_types.OPEN_EXISTING,
        win32_types.FILE_FLAG_OPEN_REPARSE_POINT,
        null,
    );
    if (handle == windows.INVALID_HANDLE_VALUE) return error.SkipZigTest;
    defer windows.CloseHandle(handle);

    const alloc = std.testing.allocator;
    const record = try appExecLinkRecord(alloc, &.{ "Test.Pkg_abc", "Test.Pkg_abc!App", target, "0" });
    defer alloc.free(record);

    const FSCTL_SET_REPARSE_POINT: windows.DWORD = 0x900a4;
    win32_sys.deviceIoControl(handle, FSCTL_SET_REPARSE_POINT, record, null) catch return error.SkipZigTest;
}

test "appExecLinkTarget reads the third string and rejects a cut, foreign or odd record" {
    const alloc = std.testing.allocator;
    const target = "C:\\Program Files\\WindowsApps\\x\\pwsh.exe";
    const record = try appExecLinkRecord(alloc, &.{ "Microsoft.PowerShell_8wekyb3d8bbwe", "Microsoft.PowerShell_8wekyb3d8bbwe!App", target, "0" });
    defer alloc.free(record);

    var out: [128]u16 = undefined;
    const len = appExecLinkTarget(record, &out).?;
    var utf8: [128]u8 = undefined;
    const end = try std.unicode.utf16LeToUtf8(&utf8, out[0..len]);
    try std.testing.expectEqualStrings(target, utf8[0..end]);

    // Another tag, a wrong version, a length past the buffer and a record cut
    // short are all refused.
    var other = try alloc.dupe(u8, record);
    defer alloc.free(other);
    other[3] = 0xa0;
    try std.testing.expect(appExecLinkTarget(other, &out) == null);
    var version = try alloc.dupe(u8, record);
    defer alloc.free(version);
    version[8] = 2;
    try std.testing.expect(appExecLinkTarget(version, &out) == null);
    try std.testing.expect(appExecLinkTarget(record[0 .. record.len - 40], &out) == null);
    // Even the last terminator missing: only what the call returned counts.
    try std.testing.expect(appExecLinkTarget(record[0 .. record.len - 2], &out) == null);
    try std.testing.expect(appExecLinkTarget(record[0..8], &out) == null);
    var tiny: [4]u16 = undefined;
    try std.testing.expect(appExecLinkTarget(record, &tiny) == null);

    // A record that is not exactly four terminated strings is not one Windows
    // wrote, even when its length header fits: no application type, bytes after
    // it, an empty target.
    const three = try appExecLinkRecord(alloc, &.{ "pkg", "pkg!App", target });
    defer alloc.free(three);
    try std.testing.expect(appExecLinkTarget(three, &out) == null);
    const five = try appExecLinkRecord(alloc, &.{ "pkg", "pkg!App", target, "0", "extra" });
    defer alloc.free(five);
    try std.testing.expect(appExecLinkTarget(five, &out) == null);
    const empty = try appExecLinkRecord(alloc, &.{ "pkg", "pkg!App", "", "0" });
    defer alloc.free(empty);
    try std.testing.expect(appExecLinkTarget(empty, &out) == null);
    // The unfilled tail of the zeroed buffer after a short call reads as empty strings.
    var zeroed = @as([512]u8, @splat(0));
    @memcpy(zeroed[0..40], record[0..40]);
    try std.testing.expect(appExecLinkTarget(&zeroed, &out) == null);
}

test "ntOpenDontReparse refuses a path past PATH_MAX_WIDE before converting it" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    // Zig 0.17's `std.Io.Threaded.sliceToPrefixedFileW` converts a path into a
    // fixed buffer of PATH_MAX_WIDE units without checking that it fits, and
    // a panic there ends the process.
    for ([_]usize{ windows.PATH_MAX_WIDE + 1, 40000 }) |len| {
        const path = try alloc.alloc(u8, len);
        defer alloc.free(path);
        @memset(path, 'a');
        @memcpy(path[0..3], "C:\\");
        var handle: windows.HANDLE = undefined;
        try std.testing.expectEqual(@as(?windows.NTSTATUS, null), ntOpenDontReparse(path, win32_types.FILE_READ_ATTRIBUTES, 0, &handle));
    }
}

test "shell discovery refuses reparse ancestors before reading the target" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "real/bin");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "real/bin/pwsh.exe", .data = "MZ" });
    tmp.dir.symLink(std.testing.io, "real", "link", .{ .is_directory = true }) catch |err| switch (err) {
        error.AccessDenied => return error.SkipZigTest,
        else => return err,
    };
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(root);
    const path = try std.fmt.allocPrint(alloc, "{s}\\link\\bin\\pwsh.exe", .{root});
    defer alloc.free(path);
    // Even a local ancestor link is refused: the kernel guard must reject
    // traversal before any metadata query can contact an unchecked target.
    try std.testing.expect(pathAttributes(path) == null);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = std.fs.path.dirname(path).?;
    try std.testing.expect(searchPath(&buf, "pwsh.exe", dir, null, true, isLaunchableFile) == null);
}

test "shell discovery searches only ordinary local folders" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    // A real folder passes, a missing one does not (nothing to search).
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(root);
    try std.testing.expect(isLocalSearchDirectory(root));
    const missing = try std.fmt.allocPrint(alloc, "{s}\\absent", .{root});
    defer alloc.free(missing);
    try std.testing.expect(!isLocalSearchDirectory(missing));
}

/// Make the existing empty folder `link` a junction to the folder `target`
/// (both absolute), which needs no privilege, unlike a symlink.
fn testMakeJunction(alloc: Allocator, link: []const u8, target: []const u8) !void {
    const nt_target = try std.fmt.allocPrint(alloc, "\\??\\{s}", .{target});
    defer alloc.free(nt_target);
    const target_w = try std.unicode.utf8ToUtf16LeAlloc(alloc, nt_target);
    defer alloc.free(target_w);
    const link_w = try prefixed_path.sliceToPrefixedFileW(link);
    const handle = win32_sys.CreateFileW(link_w.span().ptr, win32_types.GENERIC_WRITE, 0, null, win32_types.OPEN_EXISTING, win32_types.FILE_FLAG_OPEN_REPARSE_POINT | win32_types.FILE_FLAG_BACKUP_SEMANTICS, null);
    if (handle == windows.INVALID_HANDLE_VALUE) return error.AccessDenied;
    defer windows.CloseHandle(handle);
    const bytes: u16 = @intCast(target_w.len * 2);
    var record: std.ArrayList(u8) = .empty;
    defer record.deinit(alloc);
    try record.appendSlice(alloc, &.{ 3, 0, 0, 0xa0 }); // mount point
    try record.appendSlice(alloc, &std.mem.toBytes(std.mem.nativeToLittle(u16, bytes + 12)));
    try record.appendSlice(alloc, &.{ 0, 0, 0, 0 }); // reserved, substitute offset
    try record.appendSlice(alloc, &std.mem.toBytes(std.mem.nativeToLittle(u16, bytes)));
    try record.appendSlice(alloc, &std.mem.toBytes(std.mem.nativeToLittle(u16, bytes + 2)));
    try record.appendSlice(alloc, &.{ 0, 0 }); // empty print name
    try record.appendSlice(alloc, std.mem.sliceAsBytes(target_w));
    try record.appendSlice(alloc, &.{ 0, 0, 0, 0 }); // terminators
    try win32_sys.deviceIoControl(handle, 0x900a4, record.items, null);
}

test "explicit commands and child PATH keep junctions with spaces" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "real");
    try tmp.dir.createDirPath(std.testing.io, "current tools");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "real/pwsh.exe", .data = "MZ" });
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(root);
    const link = try std.fmt.allocPrint(alloc, "{s}\\current tools", .{root});
    defer alloc.free(link);
    const real = try std.fmt.allocPrint(alloc, "{s}\\real", .{root});
    defer alloc.free(real);
    try testMakeJunction(alloc, link, real);
    const exe = try std.fmt.allocPrintSentinel(alloc, "{s}\\pwsh.exe", .{link}, 0);
    defer alloc.free(exe);
    const command = try executableCommand(alloc, .{ .shell = exe });
    defer command.deinit(alloc);
    try std.testing.expect(command == .direct);
    try std.testing.expectEqualStrings(exe, command.direct[0]);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("PATH", link);
    const child = (try lookupChildExecutable(alloc, "pwsh.exe", &env)).?;
    defer alloc.free(child);
    try std.testing.expectEqualStrings(exe, child);
    // The same layout is deliberately excluded from automatic discovery.
    try std.testing.expect(!isLaunchableFile(exe));
}

test "local executable data reparse tags exclude redirects and cloud files" {
    for ([_]u32{ 0x80000017, 0x80000013 }) |tag| {
        try std.testing.expect(isLocalExecutableInfo(.{ .FileAttributes = win32_types.FILE_ATTRIBUTE_REPARSE_POINT, .ReparseTag = tag }));
        try std.testing.expect(!isLocalExecutableInfo(.{ .FileAttributes = win32_types.FILE_ATTRIBUTE_REPARSE_POINT | win32_types.FILE_ATTRIBUTE_DIRECTORY, .ReparseTag = tag }));
    }
    for ([_]u32{ 0xa000000c, 0xa0000003, 0x9000001a, 0x8000001b }) |tag|
        try std.testing.expect(!isLocalExecutableInfo(.{ .FileAttributes = win32_types.FILE_ATTRIBUTE_REPARSE_POINT, .ReparseTag = tag }));
}

test "shell discovery uses the production DOS mapping before metadata opens" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const Reject = struct {
        fn map(_: [*:0]const u16, _: []u16) ?[]const u16 {
            return null;
        }
    };
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "pwsh.exe", .data = "not executed" });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "pwsh.exe", alloc);
    defer alloc.free(path);
    windows_ext.TestHooks.direct_volume_mapping = Reject.map;
    defer windows_ext.TestHooks.direct_volume_mapping = null;
    try std.testing.expectEqual(null, pathInfo(path));
    windows_ext.TestHooks.direct_volume_mapping = windows_ext.TestHooks.unavailableVolume;
    try std.testing.expectEqual(null, pathInfo(path));
    windows_ext.TestHooks.direct_volume_mapping = null;
    try std.testing.expect(pathInfo(path) != null);
}

test "shell discovery accepts a real installed Store execution alias" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const local = std.testing.environ.getAlloc(alloc, "LOCALAPPDATA") catch return error.SkipZigTest;
    defer alloc.free(local);
    for ([_][]const u8{ "wt.exe", "winget.exe" }) |name| {
        const path = try std.fs.path.join(alloc, &.{ local, "Microsoft", "WindowsApps", name });
        defer alloc.free(path);
        if (!windowsNonDirectoryPathExists(path)) continue;
        const info = pathInfo(path) orelse return error.TestUnexpectedResult;
        if (info.ReparseTag != IO_REPARSE_TAG_APPEXECLINK) continue;
        const handle = openPathNoRedirect(path) orelse return error.TestUnexpectedResult;
        defer windows.CloseHandle(handle);
        var target_buf: AppExecLinkTargetBuf = undefined;
        const target = (try readAppExecLinkTarget(handle, &target_buf)) orelse return error.TestUnexpectedResult;
        // Even a real alias's record is untrusted: screen its target before
        // the independent existence check can touch it.
        const checked = openPathNoRedirect(target) orelse {
            try std.testing.expect(!isLaunchableFile(path));
            continue;
        };
        defer windows.CloseHandle(checked);
        // A stale alias is valid evidence of layout, but not an installed
        // target. Its rejection is intentional; try another installed alias.
        if (!windowsNonDirectoryPathExists(target)) {
            try std.testing.expect(!isLaunchableFile(path));
            continue;
        }
        try std.testing.expect(isLaunchableFile(path));
        var search_buf: [std.fs.max_path_bytes]u8 = undefined;
        const found = searchPath(&search_buf, name, std.fs.path.dirname(path).?, null, true, isLaunchableFile) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(path, found);
        return;
    }
    return error.SkipZigTest;
}

test "pwsh search skips what cannot start and keeps going down PATH" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // 1: a directory named pwsh.exe. 2: an alias whose package is gone.
    // 3: the real thing. 4: one that must not be reached.
    try tmp.dir.createDirPath(std.testing.io, "dir/pwsh.exe");
    try tmp.dir.createDirPath(std.testing.io, "gone");
    try createTestAppExecLink(tmp.dir, "gone/pwsh.exe", "C:\\Program Files\\WindowsApps\\Missing.Package_1.0.0.0_x64__abc\\pwsh.exe");
    try tmp.dir.createDirPath(std.testing.io, "real");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "real/pwsh.exe", .data = "MZ" });
    try tmp.dir.createDirPath(std.testing.io, "later");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "later/pwsh.exe", .data = "MZ" });

    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(root);
    const path = try std.fmt.allocPrint(
        alloc,
        "\\\\server\\share;relative;\\??\\UNC\\server\\share;{s}\\dir;{s}\\gone;\"{s}\\real\";{s}\\later",
        .{ root, root, root, root },
    );
    defer alloc.free(path);
    const expected = try std.fmt.allocPrint(alloc, "{s}\\real\\pwsh.exe", .{root});
    defer alloc.free(expected);

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try std.testing.expectEqualStrings(expected, searchPath(&buf, "pwsh.exe", path, null, true, isLaunchableFile).?);

    // With only the dead alias and the directory on PATH nothing is found, so
    // the default moves on to Windows PowerShell instead of a shell that fails.
    const dead = try std.fmt.allocPrint(alloc, "{s}\\dir;{s}\\gone", .{ root, root });
    defer alloc.free(dead);
    try std.testing.expect(searchPath(&buf, "pwsh.exe", dead, null, true, isLaunchableFile) == null);
}

test "an App Execution Alias counts only while its target exists" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "pkg");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "pkg/pwsh.exe", .data = "MZ" });
    try tmp.dir.createDirPath(std.testing.io, "pkg/folder");
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(root);

    const present = try std.fmt.allocPrint(alloc, "{s}\\pkg\\pwsh.exe", .{root});
    defer alloc.free(present);
    const missing = try std.fmt.allocPrint(alloc, "{s}\\pkg\\nope.exe", .{root});
    defer alloc.free(missing);
    const folder = try std.fmt.allocPrint(alloc, "{s}\\pkg\\folder", .{root});
    defer alloc.free(folder);

    try createTestAppExecLink(tmp.dir, "to-present.exe", present);
    try createTestAppExecLink(tmp.dir, "to-missing.exe", missing);
    try createTestAppExecLink(tmp.dir, "to-folder.exe", folder);
    try createTestAppExecLink(tmp.dir, "to-network.exe", "\\\\server\\share\\pwsh.exe");
    try createTestAppExecLink(tmp.dir, "to-relative.exe", "pkg\\pwsh.exe");

    const check = struct {
        fn launchable(a: Allocator, dir: []const u8, name: []const u8) !bool {
            const full = try std.fmt.allocPrint(a, "{s}\\{s}", .{ dir, name });
            defer a.free(full);
            return isLaunchableFile(full);
        }
    }.launchable;
    try std.testing.expect(try check(alloc, root, "to-present.exe"));
    try std.testing.expect(!try check(alloc, root, "to-missing.exe"));
    try std.testing.expect(!try check(alloc, root, "to-folder.exe"));
    try std.testing.expect(!try check(alloc, root, "to-network.exe"));
    try std.testing.expect(!try check(alloc, root, "to-relative.exe"));
    // A plain file starts, a folder and a missing name do not.
    try std.testing.expect(try check(alloc, root, "pkg\\pwsh.exe"));
    try std.testing.expect(!try check(alloc, root, "pkg\\folder"));
    try std.testing.expect(!try check(alloc, root, "pkg\\absent.exe"));
}

test "the real machine yields a default command that exists" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const command = try defaultCommand(alloc);
    defer command.deinit(alloc);
    try std.testing.expect(command == .direct and command.direct.len == 1);
    const exe = std.fs.path.basename(command.direct[0]);
    try std.testing.expect(std.ascii.eqlIgnoreCase(exe, "pwsh.exe") or
        std.ascii.eqlIgnoreCase(exe, "powershell.exe") or std.ascii.eqlIgnoreCase(exe, "cmd.exe"));
    try std.testing.expect(isLaunchableFile(command.direct[0]));

    const recovery = try recoveryCommand(alloc);
    defer recovery.deinit(alloc);
    try std.testing.expect(std.ascii.eqlIgnoreCase(std.fs.path.basename(recovery.direct[0]), "cmd.exe"));
    try std.testing.expectEqualStrings("/D", recovery.direct[1]);
}

/// A machine for `lookupGitBashWithHost`: the files that exist and the install
/// the Git installer registered in HKCU and HKLM. SystemRoot is `C:\WINDOWS`.
fn FakeGitBashHost(
    comptime files: []const []const u8,
    comptime registry: [git_registry_hives]?[]const u8,
) type {
    return struct {
        fn fileExists(path: []const u8) bool {
            inline for (files) |file| {
                if (std.ascii.eqlIgnoreCase(file, path)) return true;
            }
            return false;
        }

        fn registryInstallRoot(a: Allocator, index: usize) !?[]u8 {
            return if (registry[index]) |root| try a.dupe(u8, root) else null;
        }

        fn systemRoot(a: Allocator) ![]u8 {
            return try a.dupe(u8, "C:\\WINDOWS");
        }
    };
}

/// A PATH holding `git` and `bash`, each possibly absent.
fn PathLookup(comptime git: ?[]const u8, comptime bash: ?[]const u8) type {
    return struct {
        fn lookup(a: Allocator, exe: []const u8) !?[]u8 {
            const found = if (std.mem.eql(u8, exe, "git.exe")) git else if (std.mem.eql(u8, exe, "bash.exe")) bash else null;
            return if (found) |path| try a.dupe(u8, path) else null;
        }
    };
}

fn expectGitBash(expected: ?[]const u8, actual: ?[]u8) !void {
    defer if (actual) |path| std.testing.allocator.free(path);
    if (expected) |want| {
        try std.testing.expectEqualStrings(want, actual orelse return error.TestExpectedEqual);
    } else {
        try std.testing.expect(actual == null);
    }
}

const test_wsl_launcher = "C:\\WINDOWS\\system32\\bash.exe";
const test_git_bash = "C:\\Program Files\\Git\\bin\\bash.exe";

test "lookupGitBash takes the install git.exe belongs to over a WSL launcher earlier on PATH" {
    const alloc = std.testing.allocator;
    // The installer puts only Git\cmd on PATH; System32 holds WSL's bash.exe.
    try expectGitBash(test_git_bash, try lookupGitBashWithHost(
        alloc,
        PathLookup("C:\\Program Files\\Git\\cmd\\git.exe", test_wsl_launcher).lookup,
        FakeGitBashHost(&.{test_git_bash}, .{ null, null }),
    ));
    // git.exe in bin, and in mingw64\bin, name the same install.
    try expectGitBash(test_git_bash, try lookupGitBashWithHost(
        alloc,
        PathLookup("C:\\Program Files\\Git\\bin\\git.exe", test_wsl_launcher).lookup,
        FakeGitBashHost(&.{test_git_bash}, .{ null, null }),
    ));
    try expectGitBash(test_git_bash, try lookupGitBashWithHost(
        alloc,
        PathLookup("C:\\Program Files\\Git\\mingw64\\bin\\git.exe", test_wsl_launcher).lookup,
        FakeGitBashHost(&.{test_git_bash}, .{ null, null }),
    ));
    // A MinGit without bash does not borrow a bash.exe from a folder above its install.
    try expectGitBash(null, try lookupGitBashWithHost(
        alloc,
        PathLookup("C:\\X\\Git\\cmd\\git.exe", null).lookup,
        FakeGitBashHost(&.{"C:\\X\\bin\\bash.exe"}, .{ null, null }),
    ));
}

test "lookupGitBash falls back to the registered install, then to a PATH bash that is not WSL" {
    const alloc = std.testing.allocator;
    // No git.exe on PATH (the installer's "Git Bash only" choice): the registry names the install.
    try expectGitBash(test_git_bash, try lookupGitBashWithHost(
        alloc,
        PathLookup(null, test_wsl_launcher).lookup,
        FakeGitBashHost(&.{test_git_bash}, .{ null, "C:\\Program Files\\Git" }),
    ));
    // A git.exe whose install has no bash.exe (a shim, a stale entry) is skipped.
    try expectGitBash(test_git_bash, try lookupGitBashWithHost(
        alloc,
        PathLookup("C:\\Users\\me\\scoop\\shims\\git.exe", test_wsl_launcher).lookup,
        FakeGitBashHost(&.{test_git_bash}, .{ null, "C:\\Program Files\\Git" }),
    ));
    // HKCU names a removed per-user install; the all-users one in HKLM still works.
    try expectGitBash(test_git_bash, try lookupGitBashWithHost(
        alloc,
        PathLookup(null, test_wsl_launcher).lookup,
        FakeGitBashHost(&.{test_git_bash}, .{ "C:\\Users\\me\\AppData\\Local\\Programs\\Git", "C:\\Program Files\\Git" }),
    ));
    // The registry points at deleted installs: PATH is next.
    try expectGitBash("C:\\msys64\\usr\\bin\\bash.exe", try lookupGitBashWithHost(
        alloc,
        PathLookup(null, "C:\\msys64\\usr\\bin\\bash.exe").lookup,
        FakeGitBashHost(&.{}, .{ "C:\\Gone\\Git", "C:\\Gone\\Too" }),
    ));
}

test "lookupGitBash offers no Git Bash when only WSL's bash.exe exists" {
    const alloc = std.testing.allocator;
    try expectGitBash(null, try lookupGitBashWithHost(
        alloc,
        PathLookup(null, test_wsl_launcher).lookup,
        FakeGitBashHost(&.{}, .{ null, null }),
    ));
    try expectGitBash(null, try lookupGitBashWithHost(
        alloc,
        PathLookup(null, "C:\\Users\\me\\AppData\\Local\\Microsoft\\WindowsApps\\bash.exe").lookup,
        FakeGitBashHost(&.{}, .{ null, null }),
    ));
    try expectGitBash(null, try lookupGitBashWithHost(
        alloc,
        PathLookup(null, null).lookup,
        FakeGitBashHost(&.{}, .{ null, null }),
    ));
}

test "registryString reads a string value and nothing else" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    const alloc = testing.allocator;
    const Reg = struct {
        extern "advapi32" fn RegCreateKeyExW(
            key: windows.HKEY,
            sub: [*:0]const u16,
            reserved: windows.DWORD,
            class: ?[*:0]const u16,
            options: windows.DWORD,
            sam: windows.DWORD,
            security: ?*anyopaque,
            result: *windows.HKEY,
            disposition: ?*windows.DWORD,
        ) callconv(.winapi) i32;
        extern "advapi32" fn RegSetValueExW(
            key: windows.HKEY,
            name: [*:0]const u16,
            reserved: windows.DWORD,
            kind: windows.DWORD,
            data: [*]const u8,
            size: windows.DWORD,
        ) callconv(.winapi) i32;
        extern "advapi32" fn RegDeleteKeyW(key: windows.HKEY, sub: [*:0]const u16) callconv(.winapi) i32;
    };
    const reg_sz: windows.DWORD = 1;
    const reg_dword: windows.DWORD = 4;
    const key_write: windows.DWORD = 0x20006;

    // A key of this test's own, under HKCU, deleted at the end.
    const key_name = try std.fmt.allocPrint(alloc, "Software\\noctty-test-pkg17-{d}", .{windows.GetCurrentProcessId()});
    defer alloc.free(key_name);
    const subkey = try std.unicode.utf8ToUtf16LeAllocZ(alloc, key_name);
    defer alloc.free(subkey);
    const value = std.unicode.utf8ToUtf16LeStringLiteral("InstallPath");

    try testing.expect((try registryString(alloc, windows.HKEY_CURRENT_USER, subkey, value)) == null);

    var key: windows.HKEY = undefined;
    try testing.expectEqual(@as(i32, 0), Reg.RegCreateKeyExW(windows.HKEY_CURRENT_USER, subkey, 0, null, 0, key_write, null, &key, null));
    defer _ = Reg.RegDeleteKeyW(windows.HKEY_CURRENT_USER, subkey);
    defer _ = win32_sys.RegCloseKey(key);

    // Present but not a string.
    const number: windows.DWORD = 7;
    try testing.expectEqual(@as(i32, 0), Reg.RegSetValueExW(key, value, 0, reg_dword, @ptrCast(&number), @sizeOf(windows.DWORD)));
    try testing.expect((try registryString(alloc, windows.HKEY_CURRENT_USER, subkey, value)) == null);

    // Empty.
    const empty = [_]u16{0};
    try testing.expectEqual(@as(i32, 0), Reg.RegSetValueExW(key, value, 0, reg_sz, @ptrCast(&empty), @sizeOf(@TypeOf(empty))));
    try testing.expect((try registryString(alloc, windows.HKEY_CURRENT_USER, subkey, value)) == null);

    const root = std.unicode.utf8ToUtf16LeStringLiteral("C:\\Program Files\\Git");
    try testing.expectEqual(@as(i32, 0), Reg.RegSetValueExW(key, value, 0, reg_sz, @ptrCast(root), @intCast((root.len + 1) * @sizeOf(u16))));
    const got = (try registryString(alloc, windows.HKEY_CURRENT_USER, subkey, value)).?;
    defer alloc.free(got);
    try testing.expectEqualStrings("C:\\Program Files\\Git", got);
}

test "isWslBashLauncher matches the Windows folders whatever the case or separator" {
    const root = "C:\\WINDOWS";
    try std.testing.expect(isWslBashLauncher("C:\\WINDOWS\\system32\\bash.exe", root));
    try std.testing.expect(isWslBashLauncher("c:\\windows\\System32\\bash.exe", root));
    try std.testing.expect(isWslBashLauncher("C:/Windows/Sysnative/bash.exe", root));
    try std.testing.expect(isWslBashLauncher("C:\\Windows\\SysWOW64\\bash.exe", "C:\\Windows\\"));
    try std.testing.expect(isWslBashLauncher("C:\\Users\\me\\AppData\\Local\\Microsoft\\windowsapps\\bash.exe", root));

    try std.testing.expect(!isWslBashLauncher("C:\\Program Files\\Git\\usr\\bin\\bash.exe", root));
    // A sibling folder that only shares the prefix, and the root itself.
    try std.testing.expect(!isWslBashLauncher("C:\\Windows.old\\bash.exe", root));
    try std.testing.expect(!isWslBashLauncher("C:\\WINDOWS", root));
}

test "listProfilesWithLookupAndProbeAndWslList enumerates windows profiles" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const profiles = try listProfilesWithLookupAndProbeAndWslList(alloc, struct {
        fn lookup(a: Allocator, exe: []const u8) !?[]u8 {
            if (std.mem.eql(u8, exe, "wsl.exe")) return try a.dupe(u8, "C:\\Windows\\System32\\wsl.exe");
            if (std.mem.eql(u8, exe, "pwsh.exe")) return try a.dupe(u8, "C:\\Program Files\\PowerShell\\7\\pwsh.exe");
            if (std.mem.eql(u8, exe, "powershell.exe")) return try a.dupe(u8, "C:\\Windows\\System32\\WindowsPowerShell\\v1.0\\powershell.exe");
            if (std.mem.eql(u8, exe, "bash.exe")) return try a.dupe(u8, "C:\\Program Files\\Git\\bin\\bash.exe");
            if (std.mem.eql(u8, exe, "cmd.exe")) return try a.dupe(u8, "C:\\Windows\\System32\\cmd.exe");
            return null;
        }
    }.lookup, struct {
        fn probe(_: Allocator, exe: []const u8) !bool {
            try testing.expectEqualStrings("C:\\Windows\\System32\\wsl.exe", exe);
            return true;
        }
    }.probe, struct {
        fn list(alloc_: Allocator, exe: []const u8) ![][]u8 {
            try testing.expectEqualStrings("C:\\Windows\\System32\\wsl.exe", exe);
            var values: std.ArrayList([]u8) = .empty;
            try values.append(alloc_, try alloc_.dupe(u8, "Ubuntu"));
            try values.append(alloc_, try alloc_.dupe(u8, "Debian"));
            return try values.toOwnedSlice(alloc_);
        }
    }.list);
    defer deinitProfiles(alloc, profiles);

    try testing.expectEqual(@as(usize, 7), profiles.len);
    try testing.expectEqual(ProfileKind.wsl_default, profiles[0].kind);
    try testing.expectEqualStrings("WSL (Default)", profiles[0].label);
    try testing.expectEqual(@as(usize, 1), profiles[0].command.direct.len);

    try testing.expectEqual(ProfileKind.wsl_distro, profiles[1].kind);
    try testing.expectEqualStrings("WSL: Ubuntu", profiles[1].label);
    try testing.expectEqual(@as(usize, 3), profiles[1].command.direct.len);
    try testing.expectEqualStrings("-d", profiles[1].command.direct[1]);
    try testing.expectEqualStrings("Ubuntu", profiles[1].command.direct[2]);

    try testing.expectEqual(ProfileKind.wsl_distro, profiles[2].kind);
    try testing.expectEqualStrings("WSL: Debian", profiles[2].label);
    try testing.expectEqual(ProfileKind.pwsh, profiles[3].kind);
    try testing.expectEqual(ProfileKind.powershell, profiles[4].kind);
    try testing.expectEqual(ProfileKind.git_bash, profiles[5].kind);
    try testing.expectEqual(ProfileKind.cmd, profiles[6].kind);
}

test "profile discovery reports a retryable WSL probe failure" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var complete = true;
    const profiles = try listProfilesWithLookupAndProbeAndWslListAndOrder(alloc, struct {
        fn lookup(a: Allocator, exe: []const u8) !?[]u8 {
            if (std.mem.eql(u8, exe, "wsl.exe")) return try a.dupe(u8, "C:\\Windows\\System32\\wsl.exe");
            if (std.mem.eql(u8, exe, "cmd.exe")) return try a.dupe(u8, "C:\\Windows\\System32\\cmd.exe");
            return null;
        }
    }.lookup, struct {
        fn probe(_: Allocator, _: []const u8) !bool {
            return false;
        }
    }.probe, struct {
        fn list(_: Allocator, _: []const u8) ![][]u8 {
            return error.UnexpectedWslList;
        }
    }.list, null, &complete);
    defer deinitProfiles(alloc, profiles);

    try testing.expect(!complete);
    try testing.expectEqual(@as(usize, 1), profiles.len);
    try testing.expectEqual(ProfileKind.cmd, profiles[0].kind);

    complete = true;
    const recovered = try listProfilesWithLookupAndProbeAndWslListAndOrder(alloc, struct {
        fn lookup(a: Allocator, exe: []const u8) !?[]u8 {
            if (std.mem.eql(u8, exe, "wsl.exe")) return try a.dupe(u8, "C:\\Windows\\System32\\wsl.exe");
            if (std.mem.eql(u8, exe, "cmd.exe")) return try a.dupe(u8, "C:\\Windows\\System32\\cmd.exe");
            return null;
        }
    }.lookup, struct {
        fn probe(_: Allocator, _: []const u8) !bool {
            return true;
        }
    }.probe, struct {
        fn list(a: Allocator, _: []const u8) ![][]u8 {
            return try a.alloc([]u8, 0);
        }
    }.list, null, &complete);
    defer deinitProfiles(alloc, recovered);
    try testing.expect(complete);
    try testing.expectEqual(@as(usize, 2), recovered.len);
    try testing.expectEqual(ProfileKind.wsl_default, recovered[0].kind);
}

/// `text` as wsl.exe writes it by default: UTF-16LE, from `alloc`.
fn testWslUtf16(alloc: Allocator, text: []const u8) ![]u8 {
    const units = try std.unicode.utf8ToUtf16LeAlloc(alloc, text);
    defer alloc.free(units);
    return try alloc.dupe(u8, std.mem.sliceAsBytes(units));
}

/// A case's stdout as wsl.exe would write it: UTF-16LE unless the case says
/// UTF-8, after a byte order mark or one byte short when it says so.
fn testWslOutput(alloc: Allocator, case: TestWslCase) ![]u8 {
    if (case.raw) |raw| return try alloc.dupe(u8, raw);
    const units = if (case.utf16) try testWslUtf16(alloc, case.text) else try alloc.dupe(u8, case.text);
    defer alloc.free(units);
    const body = if (case.cut) units[0 .. units.len - 1] else units;
    const nuls = try alloc.alloc(u8, case.nuls * @as(usize, if (case.utf16) 2 else 1));
    defer alloc.free(nuls);
    @memset(nuls, 0);
    return try std.mem.concat(alloc, u8, &.{ if (case.bom) "\xFF\xFE" else "", body, nuls });
}

/// What a `wsl -l -q` stands for in a discovery test (`testWslList`).
threadlocal var test_wsl_run: WslListRun = .{ .exit_code = 0, .output = "" };

/// A `list_wsl` for discovery that answers `test_wsl_run`, read as a real
/// run is, with no distribution registered: no wsl.exe runs.
fn testWslList(alloc: Allocator, _: []const u8) ![][]u8 {
    return wslDistrosFrom(alloc, test_wsl_run, &testNoneRegistered);
}

fn testNoneRegistered() bool {
    return false;
}

fn testOneRegistered() bool {
    return true;
}

const TestWslCase = struct {
    name: []const u8,
    exit_code: ?u32,
    text: []const u8 = "",
    /// What it wrote to stderr, as UTF-16LE when `utf16`.
    errors: []const u8 = "",
    /// The output starts with a byte order mark, or ends one byte short.
    bom: bool = false,
    cut: bool = false,
    /// NULs after the text, in its encoding.
    nuls: usize = 0,
    /// The output is UTF-16LE, as the pinned wsl.exe writes it
    /// (`pinWslOutputEncoding`), or UTF-8, as only a WSL that ignored the
    /// pin would.
    utf16: bool = true,
    /// The output's exact bytes, in place of `text` (and the above).
    raw: ?[]const u8 = null,
    complete: bool,
    /// The distributions discovery lists, one a line.
    distros: []const u8 = "",
};

const test_wsl_cases = [_]TestWslCase{
    // WSL with distributions; its service distributions are left out.
    .{ .name = "distributions", .exit_code = 0, .text = "Ubuntu\r\ndocker-desktop\r\nDebian\r\n", .complete = true, .distros = "Ubuntu\nDebian\n" },
    // (Sol) UTF-16LE for U+4141 U+010A cut after the first byte of the
    // second: `41 41 0A`, which as UTF-8 is "AA\n". No whole list.
    .{ .name = "UTF-16 cut to look like UTF-8", .exit_code = 0, .raw = "\x41\x41\x0A", .complete = false },
    // NULs after the last line end (as `parseWslDistros` drops them): a
    // whole list. Before it, or as half a unit, they are no line end.
    .{ .name = "a NUL after", .exit_code = 0, .text = "Ubuntu\r\n", .nuls = 1, .complete = true, .distros = "Ubuntu\n" },
    .{ .name = "NULs after", .exit_code = 0, .text = "Ubuntu\r\nDebian\r\n", .nuls = 2, .complete = true, .distros = "Ubuntu\nDebian\n" },
    .{ .name = "NULs after a BOM", .exit_code = 0, .text = "Ubuntu\r\n", .bom = true, .nuls = 1, .complete = true, .distros = "Ubuntu\n" },
    .{ .name = "nothing but NULs", .exit_code = 0, .text = "", .nuls = 1, .complete = true },
    .{ .name = "a NUL after a cut", .exit_code = 0, .text = "Ubuntu\r\nDeb", .nuls = 1, .complete = false },
    .{ .name = "half a NUL after", .exit_code = 0, .raw = "U\x00\r\x00\n\x00\x00", .complete = false },
    // UTF-8 (`WSL_UTF8=1`, were the pin ignored) is not the pinned
    // encoding: no whole list, with NULs after it or not.
    .{ .name = "UTF-8", .exit_code = 0, .text = "Ubuntu\r\n", .utf16 = false, .complete = false },
    .{ .name = "UTF-8, a NUL after", .exit_code = 0, .text = "Ubuntu\r\n", .utf16 = false, .nuls = 1, .complete = false },
    .{ .name = "UTF-8, a line feed and a NUL", .exit_code = 0, .text = "Ubuntu\n", .utf16 = false, .nuls = 1, .complete = false },
    // Line feeds alone: whole when another zero high byte shows UTF-16;
    // with none, 8-bit text ending in "\n\x00" reads the same.
    .{ .name = "line feeds", .exit_code = 0, .text = "Ubuntu\nDebian\n", .complete = true, .distros = "Ubuntu\nDebian\n" },
    .{ .name = "line feed, no ASCII", .exit_code = 0, .text = "\u{65e5}\u{672c}\n", .complete = false },
    // A byte order mark; a name with no ASCII.
    .{ .name = "BOM", .exit_code = 0, .text = "Ubuntu\r\n", .bom = true, .complete = true, .distros = "Ubuntu\n" },
    // Cut short: a byte missing from the last line end, within a name, or
    // between a name and its line end. None is a complete list.
    .{ .name = "cut short", .exit_code = 0, .text = "Ubuntu\r\nDebian\r\n", .cut = true, .complete = false },
    .{ .name = "cut within a name", .exit_code = 0, .text = "Ubuntu\r\nDeb", .complete = false },
    .{ .name = "cut between distributions", .exit_code = 0, .text = "Ubuntu\r\nDebian", .complete = false },
    .{ .name = "cut in a line end", .exit_code = 0, .text = "Ubuntu\r", .complete = false },
    .{ .name = "no ASCII", .exit_code = 0, .text = "\u{65e5}\u{672c}\r\n", .complete = true, .distros = "\u{65e5}\u{672c}\n" },
    // A success's warning on stderr is no distribution.
    .{ .name = "warning", .exit_code = 0, .text = "Ubuntu\r\n", .errors = "wsl: A localhost proxy configuration was detected but not mirrored into WSL.\r\n", .complete = true, .distros = "Ubuntu\n" },
    // The Store WSL with none: `-q` lists nothing, and succeeds.
    .{ .name = "none listed", .exit_code = 0, .text = "", .complete = true },
    // An older WSL with none: `-l` failed so (exit -1); whether also with
    // `-q` is not known.
    .{
        .name = "no distribution",
        .exit_code = 0xFFFF_FFFF,
        .text = "Windows Subsystem for Linux has no installed distributions.\r\nDistributions can be installed by visiting the Microsoft Store:\r\nhttps://aka.ms/wslstore\r\nError code: Wsl/WSL_E_DEFAULT_DISTRO_NOT_FOUND\r\n",
        .complete = true,
    },
    // The optional component is not enabled, in another language: the code
    // is what is read.
    .{
        .name = "component not enabled",
        .exit_code = 0xFFFF_FFFF,
        .text = "Diese Anwendung erfordert die optionale Komponente Windows-Subsystem f\u{fc}r Linux.\r\nFehlercode: Wsl/WSL_E_WSL_OPTIONAL_COMPONENT_REQUIRED\r\n",
        .complete = true,
    },
    .{ .name = "subsystem not present", .exit_code = 0xFFFF_FFFF, .text = "The Windows Subsystem for Linux has not been enabled.\r\nError code: Wsl/0x8007019e\r\n", .complete = true },
    // Windows 11 24H2's inbox wsl.exe with WSL not installed, on stdout
    // or on stderr (its stream is not known).
    .{
        .name = "not installed, stderr",
        .exit_code = 1,
        .text = "",
        .errors = "The Windows Subsystem for Linux is not installed. You can install by running 'wsl.exe --install'.\r\nOperation aborted\r\n",
        .complete = true,
    },
    .{
        .name = "not installed",
        .exit_code = 1,
        .text = "The Windows Subsystem for Linux is not installed. You can install by running 'wsl.exe --install'.\r\nFor more information please visit https://aka.ms/wslinstall\r\nPress any key to install Windows Subsystem for Linux.\r\nOperation aborted\r\n",
        .complete = true,
    },
    // The stub's encoding is not known, and may not follow the pin: a
    // failure's message is still read in either.
    .{
        .name = "not installed, UTF-8",
        .exit_code = 1,
        .text = "The Windows Subsystem for Linux is not installed. You can install by running 'wsl.exe --install'.\r\n",
        .utf16 = false,
        .complete = true,
    },
    // WSL is there and the list failed: tried again.
    .{ .name = "service failure", .exit_code = 0xFFFF_FFFF, .text = "Catastrophic failure\r\nError code: Wsl/Service/E_UNEXPECTED\r\n", .complete = false },
    .{ .name = "service missing", .exit_code = 0xFFFF_FFFF, .text = "Error code: Wsl/Service/ERROR_SERVICE_DOES_NOT_EXIST\r\n", .complete = false },
    // The Store WSL's own message that suggests an install fails with -1:
    // not the stub.
    .{
        .name = "install suggested",
        .exit_code = 0xFFFF_FFFF,
        .text = "Failed to start virtual networking - please install the optional component Virtual Machine Platform by running: wsl.exe --install --no-distribution\r\nError code: Wsl/Service/0x80070422\r\n",
        .complete = false,
    },
    .{ .name = "exit 1 otherwise", .exit_code = 1, .text = "The system cannot find the file specified.\r\n", .complete = false },
    .{ .name = "no exit", .exit_code = null, .text = "", .complete = false },
    // A crash whose code ends in a zero byte is no success.
    .{ .name = "crash", .exit_code = 0xC000_0100, .text = "", .complete = false },
};

test "wsl -l -q is read as distributions, as WSL absent (complete), or as a failure (tried again)" {
    const testing = std.testing;
    const alloc = testing.allocator;
    for (test_wsl_cases) |case| {
        const output = try testWslOutput(alloc, case);
        defer alloc.free(output);
        const errors = if (case.utf16) try testWslUtf16(alloc, case.errors) else try alloc.dupe(u8, case.errors);
        defer alloc.free(errors);
        const outcome = try classifyWslList(alloc, .{ .exit_code = case.exit_code, .output = output, .errors = errors });
        switch (outcome) {
            .distros => |names| {
                defer deinitOwnedStringList(alloc, names);
                var joined: std.Io.Writer.Allocating = .init(alloc);
                defer joined.deinit();
                for (names) |name| try joined.writer.print("{s}\n", .{name});
                testing.expectEqualStrings(case.distros, joined.written()) catch |err| {
                    std.debug.print("case {s}\n", .{case.name});
                    return err;
                };
                try testing.expect(case.complete);
            },
            .absent => {
                if (!case.complete or case.distros.len != 0) std.debug.print("case {s}\n", .{case.name});
                try testing.expect(case.complete and case.distros.len == 0);
            },
            .failed => {
                if (case.complete) std.debug.print("case {s}\n", .{case.name});
                try testing.expect(!case.complete);
            },
        }
    }
    // Each absence says which it is.
    for ([_]struct { name: []const u8, why: WslAbsence }{
        .{ .name = "no distribution", .why = .no_distributions },
        .{ .name = "component not enabled", .why = .not_enabled },
        .{ .name = "subsystem not present", .why = .not_enabled },
        .{ .name = "not installed", .why = .not_installed },
        .{ .name = "not installed, stderr", .why = .not_installed },
    }) |want| {
        const case = for (test_wsl_cases) |case| {
            if (std.mem.eql(u8, case.name, want.name)) break case;
        } else return error.TestExpectedCase;
        const output = try testWslUtf16(alloc, case.text);
        defer alloc.free(output);
        const errors = try testWslUtf16(alloc, case.errors);
        defer alloc.free(errors);
        const outcome = try classifyWslList(alloc, .{ .exit_code = case.exit_code, .output = output, .errors = errors });
        try testing.expectEqual(WslListOutcome{ .absent = want.why }, outcome);
    }
}

test "the distributions read are freed when memory runs out" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(alloc: Allocator) !void {
            const names = try parseWslDistros(alloc, "Ubuntu\r\nDebian\r\n");
            deinitOwnedStringList(alloc, names);
        }
    }.run, .{});
}

test "wsl -l -q answering none is not complete while Windows has a distribution registered" {
    const testing = std.testing;
    const alloc = testing.allocator;
    for (test_wsl_cases) |case| {
        const output = try testWslOutput(alloc, case);
        defer alloc.free(output);
        const errors = if (case.utf16) try testWslUtf16(alloc, case.errors) else try alloc.dupe(u8, case.errors);
        defer alloc.free(errors);
        const run: WslListRun = .{ .exit_code = case.exit_code, .output = output, .errors = errors };
        // With none registered, each case is as `classifyWslList` reads it.
        if (wslDistrosFrom(alloc, run, &testNoneRegistered)) |names| {
            deinitOwnedStringList(alloc, names);
            try testing.expect(case.complete);
        } else |err| {
            try testing.expectEqual(error.WslListFailed, err);
            try testing.expect(!case.complete);
        }
        // With one registered, WSL's own answer of none (an empty list, "no
        // distribution") is a failure. WSL not installed or not enabled is
        // still complete: a distribution registered then cannot run. A list
        // of distributions is still read.
        const outcome = try classifyWslList(alloc, run);
        const checked = switch (outcome) {
            .distros => |names| names.len == 0,
            .absent => |why| why == .no_distributions,
            .failed => false,
        };
        if (outcome == .distros) deinitOwnedStringList(alloc, outcome.distros);
        if (wslDistrosFrom(alloc, run, &testOneRegistered)) |names| {
            defer deinitOwnedStringList(alloc, names);
            try testing.expect(case.complete and !checked);
        } else |err| {
            try testing.expectEqual(error.WslListFailed, err);
            try testing.expect(checked or !case.complete);
        }
    }
}

/// A pipe for a drain test: overlapped for reading, as `std.process.Child`
/// makes a child's stdout and stderr, or not.
fn testWslPipe(read_end: *windows.HANDLE, write_end: *windows.HANDLE) !void {
    const Count = struct {
        var next: u32 = 0;
    };
    Count.next += 1;
    var name_buf: [96]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buf, "\\\\.\\pipe\\noctty-test-wsl-drain-{d}-{d}", .{ windows.GetCurrentProcessId(), Count.next });
    var wide: [96:0]u16 = undefined;
    const len = try std.unicode.utf8ToUtf16Le(&wide, name);
    wide[len] = 0;
    const rd = win32_sys.CreateNamedPipeW(wide[0..len :0], win32_types.PIPE_ACCESS_INBOUND | win32_types.FILE_FLAG_OVERLAPPED, win32_types.PIPE_TYPE_BYTE, 1, 4096, 4096, 0, null);
    if (rd == windows.INVALID_HANDLE_VALUE) return error.Unexpected;
    errdefer windows.CloseHandle(rd);
    const wr = win32_sys.CreateFileW(wide[0..len :0], win32_types.GENERIC_WRITE, 0, null, win32_types.OPEN_EXISTING, win32_types.FILE_ATTRIBUTE_NORMAL, null);
    if (wr == windows.INVALID_HANDLE_VALUE) return error.Unexpected;
    read_end.* = rd;
    write_end.* = wr;
}

/// `joinWslDrains` over one drain, on a thread of its own, which the test
/// waits for at most `limit_ms`. Takes the reader (`thread`) and the pipe's
/// write end (`write_end`) from the caller: however it returns, the reader
/// has been joined and the write end closed, so the caller may then free
/// the drain and the read end. A join still running at the limit is
/// unblocked by closing the write end, and the test fails rather than
/// hangs.
fn testJoinWithin(drain: *WslOutputDrain, thread: std.Thread, write_end: windows.HANDLE, limit_ms: u32) !void {
    const Joiner = struct {
        fn run(d: *WslOutputDrain, t: std.Thread) void {
            const role_scope = thread_role.enter(.test_support);
            defer role_scope.exit();
            joinWslDrains(&.{d}, &.{t});
        }
    };
    const joiner = std.Thread.spawn(.{}, Joiner.run, .{ drain, thread }) catch |err| {
        // No joiner: the reader is stopped, its pipe closed, and joined here.
        drain.stop();
        windows.CloseHandle(write_end);
        thread.join();
        return err;
    };
    const ended = if (win32_sys.waitForSingleObjectEx(joiner.getHandle(), limit_ms, false)) |_| true else |_| false;
    windows.CloseHandle(write_end);
    // Bounded too. With the write end closed, a read ends at the pipe's
    // end, and a reader held in a test hook is released by its test within
    // seconds. A join still running after this would leave the drain freed
    // under live threads if the test returned, so it ends the run instead.
    win32_sys.waitForSingleObjectEx(joiner.getHandle(), 10_000, false) catch
        @panic("a WSL drain's join did not end after its pipe closed");
    joiner.join();
    if (!ended) return error.TestJoinHung;
}

test "a WSL drain ends with what came when its pipe ends, and is stopped, then joined, when a held write end keeps it open" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    // The write end closes: the drain ends with what came.
    {
        var read_end: windows.HANDLE = undefined;
        var write_end: windows.HANDLE = undefined;
        try testWslPipe(&read_end, &write_end);
        defer windows.CloseHandle(read_end);
        var drain: WslOutputDrain = try .init(.{ .handle = read_end, .flags = .{ .nonblocking = true } });
        defer drain.deinit();
        _ = try win32_sys.writeFile(write_end, "Ubuntu\r\n", null);
        windows.CloseHandle(write_end);
        const thread = try std.Thread.spawn(.{}, WslOutputDrain.run, .{&drain});
        joinWslDrains(&.{&drain}, &.{thread});
        try testing.expect(drain.err == null);
        try testing.expectEqualStrings("Ubuntu\r\n", drain.bytes orelse return error.TestExpectedBytes);
    }
    // The write end stays open, as a process `wsl.exe` started may hold it:
    // the drain is stopped, fails, and is joined while its pipe is open.
    {
        var read_end: windows.HANDLE = undefined;
        var write_end: windows.HANDLE = undefined;
        try testWslPipe(&read_end, &write_end);
        // Closed only once the drain is joined (`testJoinWithin` joins it).
        defer windows.CloseHandle(read_end);
        var write_open: ?windows.HANDLE = write_end;
        defer if (write_open) |handle| windows.CloseHandle(handle);
        var drain: WslOutputDrain = try .init(.{ .handle = read_end, .flags = .{ .nonblocking = true } });
        defer drain.deinit();
        _ = try win32_sys.writeFile(write_end, "Ubuntu\r\n", null);
        const thread = try std.Thread.spawn(.{}, WslOutputDrain.run, .{&drain});
        // The reader and the write end are `testJoinWithin`'s from here.
        write_open = null;
        try testJoinWithin(&drain, thread, write_end, 3000);
        try testing.expectEqual(@as(?anyerror, error.WslListCancelled), drain.err);
        try testing.expect(drain.bytes == null);
    }
}

test "a WSL drain held outside its read until long after it was stopped still ends, and the join with it" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    const Hold = struct {
        var at_hook: ?windows.HANDLE = null;
        var release: ?windows.HANDLE = null;
        var held = false;
        var drain: ?*WslOutputDrain = null;

        /// The first read waits until the test releases it.
        fn before() void {
            if (held) return;
            held = true;
            _ = SetEvent(at_hook.?);
            win32_sys.waitForSingleObjectEx(release.?, win32_types.INFINITE, false) catch {};
        }

        /// Releases the reader once the join has stopped it (the drain's
        /// flag, observed) and 1.5 s more: the old join cancelled for 1 s
        /// after its 500 ms grace, so it would be done. That is not
        /// observed: under scheduler delay its cancels could still run
        /// when the reader is released. A late release only lets the old
        /// shape pass; the drain as it is passes whenever it comes.
        fn releaseAfterStop() void {
            var waited: u32 = 0;
            while (!drain.?.stopping.load(.acquire) and waited < 5000) : (waited += 10) {
                std.Io.sleep(std.testing.io, .fromMilliseconds(10), .awake) catch {};
            }
            std.Io.sleep(std.testing.io, .fromMilliseconds(1500), .awake) catch {};
            _ = SetEvent(release.?);
        }
    };
    Hold.at_hook = try win32_sys.createEventExW(null, null, win32_types.CREATE_EVENT_MANUAL_RESET, win32_types.EVENT_ALL_ACCESS);
    defer windows.CloseHandle(Hold.at_hook.?);
    Hold.release = try win32_sys.createEventExW(null, null, win32_types.CREATE_EVENT_MANUAL_RESET, win32_types.EVENT_ALL_ACCESS);
    defer windows.CloseHandle(Hold.release.?);
    Hold.held = false;
    test_wsl_before_read = &Hold.before;
    defer test_wsl_before_read = null;

    var read_end: windows.HANDLE = undefined;
    var write_end: windows.HANDLE = undefined;
    try testWslPipe(&read_end, &write_end);
    // Closed only once the reader is joined (the defers below run first).
    defer windows.CloseHandle(read_end);
    var write_open: ?windows.HANDLE = write_end;
    defer if (write_open) |handle| windows.CloseHandle(handle);
    var drain: WslOutputDrain = try .init(.{ .handle = read_end, .flags = .{ .nonblocking = true } });
    defer drain.deinit();
    Hold.drain = &drain;
    defer Hold.drain = null;
    // The write end stays open, and the reader is held before its first
    // read while the join gives it its grace and stops it.
    var reader: ?std.Thread = try std.Thread.spawn(.{}, WslOutputDrain.run, .{&drain});
    // Until `testJoinWithin` takes it, the reader is this test's: if the
    // test fails first, the reader is released, stopped and joined before
    // the drain it reads into, the hook and the pipe go.
    defer if (reader) |thread| {
        _ = SetEvent(Hold.release.?);
        drain.stop();
        thread.join();
    };
    try win32_sys.waitForSingleObjectEx(Hold.at_hook.?, 3000, false);
    const releaser = try std.Thread.spawn(.{}, Hold.releaseAfterStop, .{});
    defer releaser.join();
    // The reader and the write end are `testJoinWithin`'s from here: it
    // joins the one and closes the other however it returns. Released, the
    // reader sees it was stopped and ends; the join returns well within
    // the limit.
    const thread = reader.?;
    reader = null;
    write_open = null;
    try testJoinWithin(&drain, thread, write_end, 6000);
    try testing.expectEqual(@as(?anyerror, error.WslListCancelled), drain.err);
}

test "wsl -l -q runs without an inherited WSL_UTF8, so it writes the UTF-16LE its list is read in" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    const alloc = testing.allocator;
    const Spawn = struct {
        var pinned: ?bool = null;

        /// Reads the child's environment and stops before it runs: no
        /// wsl.exe runs.
        fn check(options: *const std.process.SpawnOptions) anyerror!void {
            const env = options.environ_map orelse return error.TestExpectedEnv;
            pinned = env.get("WSL_UTF8") == null and env.get("Path") != null;
            return error.TestNotSpawned;
        }
    };
    test_wsl_list_spawn = &Spawn.check;
    defer test_wsl_list_spawn = null;
    // Windows compares the names without case, and so does the map.
    for ([_][]const u8{ "WSL_UTF8", "wsl_utf8" }) |name| {
        var env = std.process.Environ.Map.init(alloc);
        defer env.deinit();
        try env.put("Path", "C:\\Windows\\System32");
        try env.put(name, "1");
        Spawn.pinned = null;
        try testing.expectError(error.TestNotSpawned, listWslDistrosIn(alloc, "C:\\noctty-test\\wsl.exe", &env));
        try testing.expectEqual(@as(?bool, true), Spawn.pinned);
    }
}

/// A stand-in for Windows' record of the WSL distributions
/// (`lxssRecordsDistribution`).
const TestLxss = struct {
    opened: enum { found, missing, failed } = .found,
    /// Each subkey's `DistributionName`; null for none.
    names: []const ?[]const u8 = &.{},
    /// Service distributions' subkeys after `names`, as many as this.
    services: u32 = 0,
    /// The subkey whose name, or whose `DistributionName`, cannot be read.
    subkey_fails: ?u32 = null,
    name_fails: ?u32 = null,
    closed: bool = false,

    fn open(self: *TestLxss) LxssRead(void) {
        return switch (self.opened) {
            .found => .{ .found = {} },
            .missing => .missing,
            .failed => .failed,
        };
    }

    fn close(self: *TestLxss) void {
        self.closed = true;
    }

    fn subkey(self: *TestLxss, index: u32, buf: *[256:0]u16) LxssRead([:0]const u16) {
        if (self.subkey_fails == index) return .failed;
        if (index >= self.names.len + self.services) return .missing;
        // The index, for `distributionName`.
        buf[0] = @intCast(index + 1);
        buf[1] = 0;
        return .{ .found = buf[0..1 :0] };
    }

    fn distributionName(self: *TestLxss, name: [:0]const u16, _: []u8) LxssRead([]const u8) {
        const index = name[0] - 1;
        if (self.name_fails == index) return .failed;
        if (index >= self.names.len) return .{ .found = "docker-desktop" };
        return if (self.names[index]) |distro| .{ .found = distro } else .missing;
    }
};

test "Windows' record of the WSL distributions counts one registered unless it records none for sure" {
    const testing = std.testing;
    const Case = struct { lxss: TestLxss, registered: bool };
    for ([_]Case{
        // No key, no subkey, or only WSL's service distributions and a
        // subkey with no name: none.
        .{ .lxss = .{ .opened = .missing }, .registered = false },
        .{ .lxss = .{}, .registered = false },
        .{ .lxss = .{ .names = &.{ "docker-desktop", null }, .services = 2 }, .registered = false },
        // A distribution.
        .{ .lxss = .{ .names = &.{ null, "Ubuntu" } }, .registered = true },
        // The key cannot be opened (not because it is missing).
        .{ .lxss = .{ .opened = .failed }, .registered = true },
        // A subkey's `DistributionName` cannot be read.
        .{ .lxss = .{ .names = &.{ "docker-desktop", "rancher-desktop" }, .name_fails = 1 }, .registered = true },
        // A subkey cannot be listed.
        .{ .lxss = .{ .names = &.{"docker-desktop"}, .subkey_fails = 1 }, .registered = true },
        // As many subkeys as it reads: all read, none. One more: not read.
        .{ .lxss = .{ .services = lxss_subkeys_max }, .registered = false },
        .{ .lxss = .{ .services = lxss_subkeys_max + 1 }, .registered = true },
    }) |case| {
        var lxss = case.lxss;
        try testing.expectEqual(case.registered, lxssRecordsDistribution(&lxss));
        // A key it opened is closed.
        try testing.expectEqual(case.lxss.opened == .found, lxss.closed);
    }
}

test "profile discovery is complete when WSL is absent, and incomplete when its list failed" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const Stages = struct {
        fn lookup(a: Allocator, exe: []const u8) !?[]u8 {
            if (std.mem.eql(u8, exe, "wsl.exe")) return try a.dupe(u8, "C:\\Windows\\System32\\wsl.exe");
            if (std.mem.eql(u8, exe, "cmd.exe")) return try a.dupe(u8, "C:\\Windows\\System32\\cmd.exe");
            return null;
        }
        // `wsl --status` exits whatever WSL's state: the stub counts as there.
        fn probe(_: Allocator, _: []const u8) !bool {
            return true;
        }
    };
    for (test_wsl_cases) |case| {
        const output = try testWslOutput(alloc, case);
        defer alloc.free(output);
        const errors = if (case.utf16) try testWslUtf16(alloc, case.errors) else try alloc.dupe(u8, case.errors);
        defer alloc.free(errors);
        test_wsl_run = .{ .exit_code = case.exit_code, .output = output, .errors = errors };
        var complete = true;
        const profiles = try listProfilesWithLookupAndProbeAndWslListAndOrder(alloc, Stages.lookup, Stages.probe, testWslList, null, &complete);
        defer deinitProfiles(alloc, profiles);
        if (complete != case.complete) std.debug.print("case {s}\n", .{case.name});
        try testing.expectEqual(case.complete, complete);
        // The other profiles are there either way, and a distribution only
        // when one was listed.
        var distros: usize = 0;
        for (profiles) |profile| {
            if (profile.kind == .wsl_distro) distros += 1;
        }
        try testing.expectEqual(std.mem.count(u8, case.distros, "\n"), distros);
        try testing.expectEqualStrings("cmd.exe", profiles[profiles.len - 1].key);
    }
}

test "profile discovery keeps the other profiles when the WSL list fails" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const Stages = struct {
        fn lookup(a: Allocator, exe: []const u8) !?[]u8 {
            if (std.mem.eql(u8, exe, "wsl.exe")) return try a.dupe(u8, "C:\\Windows\\System32\\wsl.exe");
            if (std.mem.eql(u8, exe, "cmd.exe")) return try a.dupe(u8, "C:\\Windows\\System32\\cmd.exe");
            return null;
        }
        fn probe(_: Allocator, _: []const u8) !bool {
            return true;
        }
        fn timeout(_: Allocator, _: []const u8) ![][]u8 {
            return error.WslListTimeout;
        }
        fn failed(_: Allocator, _: []const u8) ![][]u8 {
            return error.WslListFailed;
        }
        fn noMemory(_: Allocator, _: []const u8) ![][]u8 {
            return error.OutOfMemory;
        }
    };

    inline for (.{ Stages.timeout, Stages.failed }) |list| {
        var complete = true;
        const profiles = try listProfilesWithLookupAndProbeAndWslListAndOrder(
            alloc,
            Stages.lookup,
            Stages.probe,
            list,
            null,
            &complete,
        );
        defer deinitProfiles(alloc, profiles);
        try testing.expect(!complete);
        try expectProfileKeys(profiles, &.{ "wsl-default", "cmd.exe" });
    }

    // Running out of memory is still an error, not an incomplete list.
    var complete = true;
    try testing.expectError(error.OutOfMemory, listProfilesWithLookupAndProbeAndWslListAndOrder(
        alloc,
        Stages.lookup,
        Stages.probe,
        Stages.noMemory,
        null,
        &complete,
    ));
}

test "ssh profiles append after shells with alias-only argv" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const shell_profiles = try alloc.alloc(Profile, 1);
    shell_profiles[0] = .{
        .kind = .cmd,
        .key = try alloc.dupe(u8, "cmd.exe"),
        .label = try alloc.dupe(u8, "Command Prompt"),
        .command = try directCommand(alloc, &.{"cmd.exe"}),
    };
    const hosts = [_]windows_ssh_hosts.Host{.{ .alias = "production" }};
    const profiles = try appendSshProfiles(
        alloc,
        shell_profiles,
        &hosts,
        "C:\\Windows\\System32\\OpenSSH\\ssh.exe",
    );
    defer deinitProfiles(alloc, profiles);

    try testing.expectEqual(@as(usize, 2), profiles.len);
    try testing.expectEqual(ProfileKind.cmd, profiles[0].kind);
    try testing.expectEqual(ProfileKind.ssh, profiles[1].kind);
    try testing.expectEqualStrings("ssh:production", profiles[1].key);
    try testing.expectEqualStrings("SSH: production", profiles[1].label);
    try testing.expectEqualStrings("Connect to production", profiles[1].palette_title.?);
    try testing.expectEqual(@as(usize, 2), profiles[1].command.direct.len);
    try testing.expectEqualStrings(
        "C:\\Windows\\System32\\OpenSSH\\ssh.exe",
        profiles[1].command.direct[0],
    );
    try testing.expectEqualStrings("production", profiles[1].command.direct[1]);
}

test "ssh executable resolution prefers PATH then System32 fallback" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const from_path = (try resolveSshExecutable(alloc, struct {
        fn lookup(a: Allocator, exe: []const u8) !?[]u8 {
            try testing.expectEqualStrings("ssh.exe", exe);
            return try a.dupe(u8, "C:\\Tools\\OpenSSH\\ssh.exe");
        }
    }.lookup, struct {
        fn access(_: []const u8) !void {
            return error.Unexpected;
        }
    }.access)).?;
    defer alloc.free(from_path);
    try testing.expectEqualStrings("C:\\Tools\\OpenSSH\\ssh.exe", from_path);

    const fallback = (try resolveSshExecutable(alloc, struct {
        fn lookup(_: Allocator, _: []const u8) !?[]u8 {
            return null;
        }
    }.lookup, struct {
        fn access(path: []const u8) !void {
            try testing.expectEqualStrings(
                "C:\\Windows\\System32\\OpenSSH\\ssh.exe",
                path,
            );
        }
    }.access)).?;
    defer alloc.free(fallback);
    try testing.expectEqualStrings("C:\\Windows\\System32\\OpenSSH\\ssh.exe", fallback);

    // A PATH lookup error is not fatal: it falls through to the same fallback.
    const after_lookup_error = (try resolveSshExecutable(alloc, struct {
        fn lookup(_: Allocator, _: []const u8) anyerror!?[]u8 {
            return error.AccessDenied;
        }
    }.lookup, struct {
        fn access(_: []const u8) !void {}
    }.access)).?;
    defer alloc.free(after_lookup_error);
    try testing.expectEqualStrings("C:\\Windows\\System32\\OpenSSH\\ssh.exe", after_lookup_error);

    // Neither present: no SSH entries are produced at all.
    try testing.expectEqual(@as(?[]u8, null), try resolveSshExecutable(alloc, struct {
        fn lookup(_: Allocator, _: []const u8) !?[]u8 {
            return null;
        }
    }.lookup, struct {
        fn access(_: []const u8) !void {
            return error.FileNotFound;
        }
    }.access));
}

test "profileOrderTokenMatches supports Windows profile aliases" {
    const testing = std.testing;

    try testing.expect(profileOrderTokenMatches("pwsh", .{
        .kind = .pwsh,
        .key = "pwsh.exe",
        .label = "PowerShell",
        .command = .{ .direct = &.{"pwsh.exe"} },
    }));
    try testing.expect(profileOrderTokenMatches("git", .{
        .kind = .git_bash,
        .key = "git-bash",
        .label = "Git Bash",
        .command = .{ .direct = &.{"bash.exe"} },
    }));
    try testing.expect(profileOrderTokenMatches("windows-powershell", .{
        .kind = .powershell,
        .key = "powershell.exe",
        .label = "Windows PowerShell",
        .command = .{ .direct = &.{"powershell.exe"} },
    }));
    try testing.expect(profileOrderTokenMatches("Ubuntu", .{
        .kind = .wsl_distro,
        .key = "Ubuntu",
        .label = "WSL: Ubuntu",
        .command = .{ .direct = &.{ "wsl.exe", "-d", "Ubuntu", "~" } },
    }));
    try testing.expect(!profileOrderTokenMatches("cmd", .{
        .kind = .pwsh,
        .key = "pwsh.exe",
        .label = "PowerShell",
        .command = .{ .direct = &.{"pwsh.exe"} },
    }));
}

test "listProfilesWithLookupAndProbeAndWslListAndOrder reorders windows profiles" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const profiles = try listProfilesWithLookupAndProbeAndWslListAndOrder(alloc, struct {
        fn lookup(a: Allocator, exe: []const u8) !?[]u8 {
            if (std.mem.eql(u8, exe, "wsl.exe")) return try a.dupe(u8, "C:\\Windows\\System32\\wsl.exe");
            if (std.mem.eql(u8, exe, "pwsh.exe")) return try a.dupe(u8, "C:\\Program Files\\PowerShell\\7\\pwsh.exe");
            if (std.mem.eql(u8, exe, "powershell.exe")) return try a.dupe(u8, "C:\\Windows\\System32\\WindowsPowerShell\\v1.0\\powershell.exe");
            if (std.mem.eql(u8, exe, "bash.exe")) return try a.dupe(u8, "C:\\Program Files\\Git\\bin\\bash.exe");
            if (std.mem.eql(u8, exe, "cmd.exe")) return try a.dupe(u8, "C:\\Windows\\System32\\cmd.exe");
            return null;
        }
    }.lookup, struct {
        fn probe(_: Allocator, _: []const u8) !bool {
            return true;
        }
    }.probe, struct {
        fn list(alloc_: Allocator, _: []const u8) ![][]u8 {
            var values: std.ArrayList([]u8) = .empty;
            try values.append(alloc_, try alloc_.dupe(u8, "Ubuntu"));
            try values.append(alloc_, try alloc_.dupe(u8, "Debian"));
            return try values.toOwnedSlice(alloc_);
        }
    }.list, "git,pwsh,Ubuntu,cmd", null);
    defer deinitProfiles(alloc, profiles);

    try testing.expectEqual(@as(usize, 7), profiles.len);
    try testing.expectEqual(ProfileKind.git_bash, profiles[0].kind);
    try testing.expectEqual(ProfileKind.pwsh, profiles[1].kind);
    try testing.expectEqualStrings("WSL: Ubuntu", profiles[2].label);
    try testing.expectEqual(ProfileKind.cmd, profiles[3].kind);
    try testing.expectEqual(ProfileKind.wsl_default, profiles[4].kind);
}

test "pathToWsl converts windows drive path" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const result = (try pathToWsl(alloc, "C:\\Users\\aman\\src")).?;
    defer alloc.free(result);

    try testing.expectEqualStrings("/mnt/c/Users/aman/src", result);
}

test "pathToWsl converts wsl unc path" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const result = (try pathToWsl(alloc, "\\\\wsl.localhost\\Ubuntu\\home\\aman\\src")).?;
    defer alloc.free(result);

    try testing.expectEqualStrings("/home/aman/src", result);
}

test "pathToWsl rejects a uri-carried unc path" {
    const testing = std.testing;
    const alloc = testing.allocator;

    try testing.expect(try pathToWsl(alloc, "/\\\\server\\share\\dir") == null);

    const wsl = (try pathToWsl(alloc, "/\\\\wsl.localhost\\Ubuntu\\home\\aman")).?;
    defer alloc.free(wsl);
    try testing.expectEqualStrings("/home/aman", wsl);
}

test "shellPwd drops invalid non-wsl cwd roots" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const result = try shellPwd(alloc, "\\\\", false);
    try testing.expectEqual(@as(?[]const u8, null), result);
}

test "shellPwd preserves normalized wsl pwd for wsl launches" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const result = (try shellPwd(alloc, "\\\\wsl.localhost\\Ubuntu\\home\\aman", true)).?;
    defer alloc.free(result);

    try testing.expectEqualStrings("/home/aman", result);
}

test "security regression windows shell pwd rejects control-bearing paths" {
    const testing = std.testing;
    const alloc = testing.allocator;

    for ([_][]const u8{
        "C:\\evil\x00INJ=1\x0Ab",
        "C:\\evil\x01child",
        "C:\\evil\tchild",
        "C:\\evil\rchild",
        "C:\\evil\nchild",
        "C:\\evil\x1Fchild",
        "C:\\evil\x7Fchild",
    }) |path| {
        try testing.expectEqual(@as(?[]const u8, null), try shellPwd(alloc, path, false));
    }

    const ordinary = (try shellPwd(alloc, "C:\\Users\\aman\\src", false)).?;
    defer alloc.free(ordinary);
    try testing.expectEqualStrings("C:\\Users\\aman\\src", ordinary);
}

test "security regression windows current directory rejects control-bearing paths" {
    const testing = std.testing;
    const alloc = testing.allocator;

    try testing.expectEqual(
        @as(?[]const u8, null),
        try safeCurrentDirectory(alloc, "C:\\evil\x00INJ=1\x0Ab", false, false),
    );
}

test "safeCurrentDirectory keeps inherit semantics for non-wsl shells" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const result = (try safeCurrentDirectoryWithCurrent(alloc, null, false, false, try alloc.dupe(u8, "C:\\Users\\amant"))).?;
    defer alloc.free(result);

    try testing.expectEqualStrings("C:\\Users\\amant", result);
}

test "safeCurrentDirectory keeps an inherited cwd ahead of a home request" {
    const testing = std.testing;
    const alloc = testing.allocator;

    // SSH launches ask for home with an explicit path rather than this flag,
    // so the pre-existing "inherited cwd wins" precedence stays intact.
    const result = (try safeCurrentDirectoryWithCurrent(
        alloc,
        null,
        true,
        false,
        try alloc.dupe(u8, "C:\\work"),
    )).?;
    defer alloc.free(result);

    try testing.expectEqualStrings("C:\\work", result);
}

test "safeCurrentDirectory falls back to home for invalid cwd" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const result = (try safeCurrentDirectory(alloc, "\\\\", false, false)).?;
    defer alloc.free(result);

    try testing.expect(result.len > 2);
    try testing.expect(std.ascii.isAlphabetic(result[0]));
    try testing.expectEqual(@as(u8, ':'), result[1]);
}

test "safeCurrentDirectory falls back to home for inherited invalid cwd" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const result = (try safeCurrentDirectoryWithCurrent(alloc, null, false, false, try alloc.dupe(u8, "\\\\"))).?;
    defer alloc.free(result);

    try testing.expect(result.len > 2);
    try testing.expect(std.ascii.isAlphabetic(result[0]));
    try testing.expectEqual(@as(u8, ':'), result[1]);
}

test "prepareCommand injects translated cwd for wsl direct command" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const command = try directCommand(alloc, &.{"wsl.exe"});
    defer command.deinit(alloc);
    const prepared = try prepareCommandWithLookup(alloc, command, "D:\\work\\noctty", false, false, struct {
        fn lookup(a: Allocator, exe: []const u8) !?[]u8 {
            if (std.mem.eql(u8, exe, "wsl.exe")) return try a.dupe(u8, "C:\\Windows\\System32\\wsl.exe");
            return null;
        }
    }.lookup);
    defer prepared.deinit(alloc);

    try testing.expect(prepared == .direct);
    try testing.expectEqual(@as(usize, 3), prepared.direct.len);
    try testing.expectEqualStrings("C:\\Windows\\System32\\wsl.exe", prepared.direct[0]);
    try testing.expectEqualStrings("--cd", prepared.direct[1]);
    try testing.expectEqualStrings("/mnt/d/work/noctty", prepared.direct[2]);
}

test "prepareCommand replaces default wsl home sentinel with explicit cwd" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const command = try directCommand(alloc, &.{ "wsl.exe", "~" });
    defer command.deinit(alloc);
    const prepared = try prepareCommandWithLookup(alloc, command, "D:\\work\\noctty", false, false, struct {
        fn lookup(a: Allocator, exe: []const u8) !?[]u8 {
            if (std.mem.eql(u8, exe, "wsl.exe")) return try a.dupe(u8, "C:\\Windows\\System32\\wsl.exe");
            return null;
        }
    }.lookup);
    defer prepared.deinit(alloc);

    try testing.expect(prepared == .direct);
    try testing.expectEqual(@as(usize, 3), prepared.direct.len);
    try testing.expectEqualStrings("C:\\Windows\\System32\\wsl.exe", prepared.direct[0]);
    try testing.expectEqualStrings("--cd", prepared.direct[1]);
    try testing.expectEqualStrings("/mnt/d/work/noctty", prepared.direct[2]);
}

test "prepareCommand rewrites wsl home sentinel to explicit --cd" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const command = try directCommand(alloc, &.{ "wsl.exe", "~" });
    defer command.deinit(alloc);
    const prepared = try prepareCommandWithLookup(alloc, command, null, true, false, struct {
        fn lookup(a: Allocator, exe: []const u8) !?[]u8 {
            if (std.mem.eql(u8, exe, "wsl.exe")) return try a.dupe(u8, "C:\\Windows\\System32\\wsl.exe");
            return null;
        }
    }.lookup);
    defer prepared.deinit(alloc);

    try testing.expect(prepared == .direct);
    try testing.expectEqual(@as(usize, 3), prepared.direct.len);
    try testing.expectEqualStrings("C:\\Windows\\System32\\wsl.exe", prepared.direct[0]);
    try testing.expectEqualStrings("--cd", prepared.direct[1]);
    try testing.expectEqualStrings("~", prepared.direct[2]);
}

test "prepareCommand replaces the directory in wsl.exe's options only with one the pane has" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const exe = "C:\\Windows\\System32\\wsl.exe";
    const Row = struct {
        argv: []const []const u8,
        cwd: ?[]const u8 = null,
        home: bool = false,
        want: []const []const u8,
    };
    for ([_]Row{
        .{
            .argv = &.{ "wsl.exe", "--cd", "~", "--", "bash" },
            .cwd = "/home/aman/src",
            .want = &.{ exe, "--cd", "/home/aman/src", "--", "bash" },
        },
        .{
            .argv = &.{ "wsl.exe", "-d", "Ubuntu", "--", "tmux", "new", "-c", "~" },
            .home = true,
            .want = &.{ exe, "--cd", "~", "-d", "Ubuntu", "--", "tmux", "new", "-c", "~" },
        },
        .{
            .argv = &.{ "wsl.exe", "-u", "root", "~", "tool", "--cd", "/x", "~" },
            .cwd = "D:\\work",
            .want = &.{ exe, "--cd", "/mnt/d/work", "-u", "root", "~", "tool", "--cd", "/x", "~" },
        },
        // The line's own directory wins over home, and stays with none.
        .{
            .argv = &.{ "wsl.exe", "-d", "Ubuntu", "--cd", "/srv/app" },
            .home = true,
            .want = &.{ exe, "-d", "Ubuntu", "--cd", "/srv/app" },
        },
        .{
            .argv = &.{ "wsl.exe", "--cd", "~", "-d", "Ubuntu" },
            .want = &.{ exe, "--cd", "~", "-d", "Ubuntu" },
        },
        // A share has no WSL path, so it cannot replace one.
        .{
            .argv = &.{ "wsl.exe", "--cd", "/srv", "--", "bash" },
            .cwd = "\\\\server\\share",
            .want = &.{ exe, "--cd", "/srv", "--", "bash" },
        },
        .{
            .argv = &.{ "wsl.exe", "-d", "Ubuntu", "~" },
            .want = &.{ exe, "-d", "Ubuntu", "~" },
        },
        .{
            .argv = &.{ "wsl.exe", "-d", "Ubuntu", "~", "--cd", "/x" },
            .home = true,
            .want = &.{ exe, "--cd", "~", "-d", "Ubuntu", "~", "--cd", "/x" },
        },
        // A nonleading ~ starts the child command. A leading one names home.
        .{
            .argv = &.{ "wsl.exe", "--cd", "/srv", "~", "-d", "Ubuntu" },
            .want = &.{ exe, "--cd", "/srv", "~", "-d", "Ubuntu" },
        },
        .{
            .argv = &.{ "wsl.exe", "~", "--cd=/srv", "-d", "Ubuntu" },
            .home = true,
            .want = &.{ exe, "--cd", "~", "--cd", "/srv", "-d", "Ubuntu" },
        },
        .{
            .argv = &.{ "wsl.exe", "--cd=/srv", "-d", "Ubuntu" },
            .home = true,
            .want = &.{ exe, "--cd", "/srv", "-d", "Ubuntu" },
        },
    }) |row| {
        const command = try directCommand(alloc, row.argv);
        defer command.deinit(alloc);
        const prepared = try prepareCommandWithLookup(alloc, command, row.cwd, row.home, false, struct {
            fn lookup(a: Allocator, name: []const u8) !?[]u8 {
                if (std.mem.eql(u8, name, "wsl.exe")) return try a.dupe(u8, exe);
                return null;
            }
        }.lookup);
        defer prepared.deinit(alloc);

        try testing.expect(prepared == .direct);
        try testing.expectEqual(row.want.len, prepared.direct.len);
        for (row.want, prepared.direct) |want, arg| try testing.expectEqualStrings(want, arg);
    }
}

test "spawnCwd uses home for wsl-style cwd" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const result = try spawnCwd(alloc, "\\\\wsl.localhost\\Ubuntu\\home\\aman", false);
    defer if (result) |v| alloc.free(v);

    if (builtin.os.tag == .windows) {
        try testing.expect(result != null);
    }
}

test "spawnCwd preserves drive cwd" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const result = try spawnCwd(alloc, "C:\\Users\\aman\\src", false);
    defer if (result) |v| alloc.free(v);

    try testing.expect(result != null);
    try testing.expectEqualStrings("C:\\Users\\aman\\src", result.?);
}

test "spawnCwd uses home when cwd is unset" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const result = try spawnCwd(alloc, null, false);
    defer if (result) |v| alloc.free(v);

    if (builtin.os.tag == .windows) {
        try testing.expect(result != null);
    }
}

test "spawnCwd uses home for non-absolute cwd" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const result = try spawnCwd(alloc, "\\\\", false);
    defer if (result) |v| alloc.free(v);

    if (builtin.os.tag == .windows) {
        try testing.expect(result != null);
    }
}

test "shellIntegrationDiagnostic reports automatic PowerShell support" {
    const testing = std.testing;

    const pwsh = shellIntegrationDiagnostic(.pwsh);
    try testing.expectEqual(ShellIntegrationSupport.automatic, pwsh.support);
    try testing.expectEqualStrings(
        "PowerShell profile with automatic shell integration",
        pwsh.summary,
    );
    try testing.expectEqual(@as(?[]const u8, null), pwsh.next_step);

    const powershell = shellIntegrationDiagnostic(.powershell);
    try testing.expectEqual(ShellIntegrationSupport.automatic, powershell.support);
    try testing.expectEqualStrings(
        "Windows PowerShell profile with automatic shell integration",
        powershell.summary,
    );
}

test "shellIntegrationDiagnostic differentiates WSL Git Bash and cmd support" {
    const testing = std.testing;

    const wsl_default = shellIntegrationDiagnostic(.wsl_default);
    try testing.expectEqual(ShellIntegrationSupport.shell_managed, wsl_default.support);
    try testing.expectEqualStrings(
        "WSL default profile; shell integration depends on the Linux shell",
        wsl_default.summary,
    );
    try testing.expectEqualStrings(
        wsl_shell_integration_next_step,
        wsl_default.next_step.?,
    );

    const wsl = shellIntegrationDiagnostic(.wsl_distro);
    try testing.expectEqual(ShellIntegrationSupport.shell_managed, wsl.support);
    try testing.expectEqualStrings(
        "WSL distro profile; shell integration depends on the Linux shell",
        wsl.summary,
    );
    try testing.expectEqualStrings(wsl_shell_integration_next_step, wsl.next_step.?);

    const git_bash = shellIntegrationDiagnostic(.git_bash);
    try testing.expectEqual(ShellIntegrationSupport.automatic, git_bash.support);
    try testing.expectEqualStrings(
        "Git Bash profile with automatic shell integration",
        git_bash.summary,
    );
    try testing.expectEqual(@as(?[]const u8, null), git_bash.next_step);

    const cmd = shellIntegrationDiagnostic(.cmd);
    try testing.expectEqual(ShellIntegrationSupport.automatic, cmd.support);
    try testing.expectEqualStrings(
        "Command Prompt profile with PROMPT-based shell integration; Clink adds command-start/finish and exit-code marks",
        cmd.summary,
    );
    try testing.expectEqual(@as(?[]const u8, null), cmd.next_step);
}

test "utf8-console decision covers modes and guarded code pages" {
    const testing = std.testing;

    const cases = [_]struct {
        mode: Utf8Console,
        western: bool,
        cjk: bool,
        utf8: bool,
    }{
        .{ .mode = .auto, .western = true, .cjk = false, .utf8 = true },
        .{ .mode = .always, .western = true, .cjk = true, .utf8 = true },
        .{ .mode = .never, .western = false, .cjk = false, .utf8 = false },
    };

    for (cases) |case| {
        try testing.expectEqual(case.western, shouldApplyUtf8Console(case.mode, 1252, 437));
        try testing.expectEqual(case.cjk, shouldApplyUtf8Console(case.mode, 932, 932));
        try testing.expectEqual(case.utf8, shouldApplyUtf8Console(case.mode, 65001, 65001));
    }

    for ([_]u32{ 932, 936, 949, 950, 1361 }) |code_page| {
        try testing.expect(!shouldApplyUtf8Console(.auto, code_page, 437));
        try testing.expect(!shouldApplyUtf8Console(.auto, 1252, code_page));
    }

    for ([_]Utf8Console{ .auto, .always }) |mode| {
        try testing.expect(shouldApplyUtf8Console(mode, 65001, 437));
        try testing.expect(shouldApplyUtf8Console(mode, 1252, 65001));
    }

    try testing.expect(!shouldApplyUtf8Console(.never, 65001, 437));
    try testing.expect(!shouldApplyUtf8Console(.never, 1252, 65001));
}

/// A system directory for the cmd preamble tests: `dir`, or none when null.
fn FakeSystemDirHost(comptime dir: ?[]const u8) type {
    return struct {
        fn systemPath(a: Allocator, relative: []const u8) !?[]u8 {
            const d = dir orelse return null;
            return try std.fs.path.join(a, &.{ d, relative });
        }
    };
}

const TestSystemDir = FakeSystemDirHost("C:\\WINDOWS\\system32");
const test_cmd_preamble = "C:\\WINDOWS\\system32\\chcp.com 65001 >nul";

test "utf8-console cmd preamble leaves payload launches unchanged" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const lookup = struct {
        fn lookup(_: Allocator, _: []const u8) !?[]u8 {
            return null;
        }
    }.lookup;

    const bare = try directCommand(alloc, &.{"cmd.exe"});
    defer bare.deinit(alloc);
    const prepared_bare = try prepareCommandWithHost(alloc, bare, null, false, true, lookup, TestSystemDir);
    defer prepared_bare.deinit(alloc);

    try testing.expectEqual(@as(usize, 3), prepared_bare.direct.len);
    try testing.expectEqualStrings("cmd.exe", prepared_bare.direct[0]);
    try testing.expectEqualStrings("/K", prepared_bare.direct[1]);
    try testing.expectEqualStrings(test_cmd_preamble, prepared_bare.direct[2]);

    const prepared_never = try prepareCommandWithHost(
        alloc,
        bare,
        null,
        false,
        shouldApplyUtf8Console(.never, 1252, 437),
        lookup,
        TestSystemDir,
    );
    defer prepared_never.deinit(alloc);

    try testing.expect(prepared_never == .direct);
    try testing.expectEqual(@as(usize, 1), prepared_never.direct.len);
    try testing.expectEqualStrings("cmd.exe", prepared_never.direct[0]);

    const with_tail = try directCommand(alloc, &.{ "cmd.exe", "/c", "echo ok" });
    defer with_tail.deinit(alloc);
    const prepared_tail = try prepareCommandWithHost(alloc, with_tail, null, false, true, lookup, TestSystemDir);
    defer prepared_tail.deinit(alloc);

    try testing.expectEqual(with_tail.direct.len, prepared_tail.direct.len);
    for (with_tail.direct, prepared_tail.direct) |expected, actual| {
        try testing.expectEqualStrings(expected, actual);
    }

    const shell_bare: Command = .{ .shell = "\"C:\\Windows\\System32\\cmd.exe\"" };
    const prepared_shell_bare = try prepareCommandWithHost(alloc, shell_bare, null, false, true, lookup, TestSystemDir);
    defer prepared_shell_bare.deinit(alloc);

    try testing.expect(prepared_shell_bare == .direct);
    try testing.expectEqual(@as(usize, 3), prepared_shell_bare.direct.len);
    try testing.expectEqualStrings("C:\\Windows\\System32\\cmd.exe", prepared_shell_bare.direct[0]);
    try testing.expectEqualStrings("/K", prepared_shell_bare.direct[1]);
    try testing.expectEqualStrings(test_cmd_preamble, prepared_shell_bare.direct[2]);

    const trampoline: Command = .{ .shell = "cmd.exe /c echo ok" };
    const prepared_trampoline = try prepareCommandWithHost(alloc, trampoline, null, false, true, lookup, TestSystemDir);
    defer prepared_trampoline.deinit(alloc);

    try testing.expect(prepared_trampoline == .shell);
    try testing.expectEqualStrings("cmd.exe /c echo ok", prepared_trampoline.shell);
}

test "classifyCmdArg separates option-only switches from payload switches" {
    const testing = std.testing;

    for ([_][]const u8{
        "/d",      "/Q",      "/a",    "/u",      "/s",
        "/d/q",    "/D/Q/A",  "/e:on", "/E:OFF",  "/f:off",
        "/v:on",   "/t:0A",   "/t:f",  "/d/v:on", "/v:on/q",
        "/t:0a/q", "/s/d",
        // `cmd /?`: "for compatibility reasons, /X is the same as /E:ON,
        // /Y is the same as /E:OFF". Both are valueless.
           "/x",    "/Y",      "/x/q",
        "/d/y",    "/x/v:on",
    }) |arg| {
        try testing.expectEqual(CmdArg.option, classifyCmdArg(arg));
    }

    for ([_][]const u8{
        // Payload switches, separate and fused.
        "/c",       "/K",         "/r",     "/d/q/c", "/v:on/c",
        "/e:on/k",  "/cecho",     "/Kchcp", "/s/c",
        // Not a switch at all: cmd has no `-` prefix.
          "-c",
        "-d",       "script.bat",
        // Malformed or unknown switch runs.
        "/",      "/z",     "/e",
        "/e:maybe", "/t",         "/t:",    "/t:zz",  "/d/",
        "/v:onx",
    }) |arg| {
        try testing.expectEqual(CmdArg.unsupported, classifyCmdArg(arg));
    }
}

test "utf8-console cmd preamble preserves option-only switches" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const lookup = struct {
        fn lookup(_: Allocator, _: []const u8) !?[]u8 {
            return null;
        }
    }.lookup;

    // Separate switches keep their order and gain the preamble.
    const separate = try directCommand(alloc, &.{ "cmd.exe", "/d", "/q" });
    defer separate.deinit(alloc);
    const prepared_separate = try prepareCommandWithHost(alloc, separate, null, false, true, lookup, TestSystemDir);
    defer prepared_separate.deinit(alloc);

    try testing.expectEqual(@as(usize, 5), prepared_separate.direct.len);
    try testing.expectEqualStrings("cmd.exe", prepared_separate.direct[0]);
    try testing.expectEqualStrings("/d", prepared_separate.direct[1]);
    try testing.expectEqualStrings("/q", prepared_separate.direct[2]);
    try testing.expectEqualStrings("/K", prepared_separate.direct[3]);
    try testing.expectEqualStrings(test_cmd_preamble, prepared_separate.direct[4]);

    // Combined switch runs are preserved verbatim.
    const combined = try directCommand(alloc, &.{ "cmd.exe", "/d/q", "/v:on" });
    defer combined.deinit(alloc);
    const prepared_combined = try prepareCommandWithHost(alloc, combined, null, false, true, lookup, TestSystemDir);
    defer prepared_combined.deinit(alloc);

    try testing.expectEqual(@as(usize, 5), prepared_combined.direct.len);
    try testing.expectEqualStrings("/d/q", prepared_combined.direct[1]);
    try testing.expectEqualStrings("/v:on", prepared_combined.direct[2]);
    try testing.expectEqualStrings("/K", prepared_combined.direct[3]);
    try testing.expectEqualStrings(test_cmd_preamble, prepared_combined.direct[4]);

    // A shell-form option-only launch normalizes into direct argv.
    const shell_options: Command = .{ .shell = "\"C:\\Windows\\System32\\cmd.exe\" /d /q" };
    const prepared_shell = try prepareCommandWithHost(alloc, shell_options, null, false, true, lookup, TestSystemDir);
    defer prepared_shell.deinit(alloc);

    try testing.expect(prepared_shell == .direct);
    try testing.expectEqual(@as(usize, 5), prepared_shell.direct.len);
    try testing.expectEqualStrings("C:\\Windows\\System32\\cmd.exe", prepared_shell.direct[0]);
    try testing.expectEqualStrings("/K", prepared_shell.direct[3]);

    // A fused payload switch after options is still left untouched.
    for ([_][]const []const u8{
        &.{ "cmd.exe", "/d", "/q", "/c", "echo ok" },
        &.{ "cmd.exe", "/d/q/c", "echo ok" },
        &.{ "cmd.exe", "/v:on/c", "echo ok" },
        &.{ "cmd.exe", "/k", "echo ok" },
        &.{ "cmd.exe", "/cecho ok" },
    }) |argv| {
        const original = try directCommand(alloc, argv);
        defer original.deinit(alloc);
        const prepared = try prepareCommandWithHost(alloc, original, null, false, true, lookup, TestSystemDir);
        defer prepared.deinit(alloc);

        try testing.expectEqual(original.direct.len, prepared.direct.len);
        for (original.direct, prepared.direct) |expected, actual| {
            try testing.expectEqualStrings(expected, actual);
        }
    }
}

test "held file: the PATH search goes past a candidate another handle holds (re-check item 34)" {
    // Profile discovery's PATH search (`internal_os.path.expand`) keeps std's
    // retry on its worker: for a candidate held without read sharing, 0.17's
    // open waits about four seconds and reports `FileBusy`, which is skipped
    // as `AccessDenied` is.
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "first", .default_dir);
    try tmp.dir.createDir(io, "second", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "first/held-tool.exe", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = "second/held-tool.exe", .data = "x" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(root);
    const first = try std.fs.path.join(alloc, &.{ root, "first" });
    defer alloc.free(first);
    const second = try std.fs.path.join(alloc, &.{ root, "second" });
    defer alloc.free(second);
    const held_path = try std.fs.path.join(alloc, &.{ first, "held-tool.exe" });
    defer alloc.free(held_path);
    const search = try std.fmt.allocPrint(alloc, "{s};{s}", .{ first, second });
    defer alloc.free(search);
    var environ_map: std.process.Environ.Map = .init(alloc);
    defer environ_map.deinit();
    try environ_map.put("PATH", search);

    const held = try win32_sys.HeldFile.hold(held_path, .deny_read);
    defer held.release();
    const start = win32_sys.HeldFile.now();
    const found = (try internal_os.path.expand(io, alloc, &environ_map, "held-tool.exe")).?;
    defer alloc.free(found);
    const ms = win32_sys.HeldFile.msSince(start);
    std.debug.print("held file: PATH search past deny_read: found the next after {d} ms\n", .{ms});
    try std.testing.expect(std.mem.startsWith(u8, found, second));
    try std.testing.expect(ms > win32_sys.HeldFile.std_retry_floor_ms);
}

test "utf8-console cmd preamble names chcp by its path in the system directory" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    const alloc = testing.allocator;

    // The real machine: the preamble's first word is the system directory's
    // chcp.com, never a bare `chcp` that cmd would look for in the pane's
    // folder first.
    const chcp = (try DefaultShellHost.systemPath(alloc, "chcp.com")).?;
    defer alloc.free(chcp);
    try testing.expect(isDriveAbsolutePath(chcp));
    try testing.expect(isLaunchableFile(chcp));

    const bare = try directCommand(alloc, &.{ "cmd.exe", "/D" });
    defer bare.deinit(alloc);
    const prepared = try prepareCommand(alloc, bare, "C:\\", false, true);
    defer prepared.deinit(alloc);
    try testing.expect(prepared == .direct);
    if (!isPlainCmdPath(chcp)) {
        // A system directory that would need quoting gets no preamble.
        try testing.expectEqual(@as(usize, 2), prepared.direct.len);
        return;
    }
    try testing.expectEqual(@as(usize, 4), prepared.direct.len);
    try testing.expectEqualStrings("/K", prepared.direct[2]);
    const expected = try std.fmt.allocPrint(alloc, "{s} 65001 >nul", .{chcp});
    defer alloc.free(expected);
    try testing.expectEqualStrings(expected, prepared.direct[3]);
}

test "utf8-console cmd preamble is left out when the chcp path would need quoting" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const lookup = struct {
        fn lookup(_: Allocator, _: []const u8) !?[]u8 {
            return null;
        }
    }.lookup;

    const bare = try directCommand(alloc, &.{ "cmd.exe", "/d" });
    defer bare.deinit(alloc);

    inline for (.{
        // No system directory at all.
        null,
        // cmd strips the quotes around a `/K` command that holds `>`, so a
        // space would split the path and these would be read as syntax.
        "C:\\Program Files\\system32",
        "C:\\Win\tdows",
        "C:\\a&b",
        "C:\\a|b",
        "C:\\a<b",
        "C:\\a>b",
        "C:\\a^b",
        "C:\\a(b)",
        "C:\\a%PATH%",
        "C:\\a!PATH!",
        "C:\\a\"b",
        "C:\\a;b",
        "C:\\a,b",
        "C:\\a=b",
        "C:\\a@b",
        "C:\\a+b",
        "C:\\a/b",
        "C:/Windows/system32",
        "C:\\a:b",
        // Not a drive path: a share, or a relative folder.
        "\\\\server\\share\\system32",
        "system32",
    }) |dir| {
        const prepared = try prepareCommandWithHost(alloc, bare, null, false, true, lookup, FakeSystemDirHost(dir));
        defer prepared.deinit(alloc);
        try testing.expect(prepared == .direct);
        try testing.expectEqual(bare.direct.len, prepared.direct.len);
        for (bare.direct, prepared.direct) |expected, actual| {
            try testing.expectEqualStrings(expected, actual);
        }
    }

    // Characters cmd reads literally in a word keep the preamble.
    inline for (.{ "D:\\Windows\\system32", "C:\\WIN-10_x.y\\sys~1\\{b}#d$e'f", "C:\\Syst\xc3\xa8me32" }) |dir| {
        const prepared = try prepareCommandWithHost(alloc, bare, null, false, true, lookup, FakeSystemDirHost(dir));
        defer prepared.deinit(alloc);
        try testing.expectEqual(@as(usize, 4), prepared.direct.len);
        try testing.expectEqualStrings("/K", prepared.direct[2]);
        try testing.expectEqualStrings(dir ++ "\\chcp.com 65001 >nul", prepared.direct[3]);
    }
}
