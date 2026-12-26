const std = @import("std");
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const actionpkg = @import("action.zig");
const apprt = @import("../apprt.zig");
const args = @import("args.zig");
const diagnostics = @import("diagnostics.zig");
const homedir = @import("../os/homedir.zig");
const global = @import("../global.zig");
const working_directory = @import("automation_working_directory.zig");

pub const Options = struct {
    /// We store an I/O implementation to make maintenance easier.
    _io: std.Io,

    /// This is set by the CLI parser for deinit.
    _arena: ?ArenaAllocator = null,

    /// If set, open up a new window in a custom instance of noctty.
    class: ?[:0]const u8 = null,

    /// How long to wait for the running instance to respond.
    timeout: u64 = 10_000,

    /// Did the user specify a `--working-directory` argument on the command line?
    _working_directory_seen: bool = false,

    /// All of the arguments after `+new-window`. They will be sent to noctty
    /// for processing.
    _arguments: std.ArrayList([:0]const u8) = .empty,

    /// Enable arg parsing diagnostics so that we don't get an error if
    /// there is a "normal" config setting on the cli.
    _diagnostics: diagnostics.DiagnosticList = .{},

    pub const ParseManuallyHookError = error{ InvalidValue, ActionHelpRequested } ||
        homedir.ExpandError ||
        std.Io.Dir.RealPathFileAllocError ||
        Allocator.Error;

    /// Manual parse hook, collect all of the arguments after `+new-window`.
    pub fn parseManuallyHook(
        self: *Options,
        alloc: Allocator,
        arg: []const u8,
        iter: anytype,
    ) ParseManuallyHookError!bool {
        var e_seen: bool = std.mem.eql(u8, arg, "-e");

        // Include the argument that triggered the manual parse hook.
        if (try self.checkArg(alloc, arg)) |a| try self._arguments.append(alloc, a);

        // Gather up the rest of the arguments to use as the command.
        while (iter.next()) |param| {
            if (e_seen) {
                try self._arguments.append(alloc, try alloc.dupeSentinel(u8, param, 0));
                continue;
            }
            if (std.mem.eql(u8, param, "-e")) {
                e_seen = true;
                try self._arguments.append(alloc, try alloc.dupeSentinel(u8, param, 0));
                continue;
            }
            if (try self.checkArg(alloc, param)) |a| try self._arguments.append(alloc, a);
        }

        return false;
    }

    const CheckArgError = error{ InvalidValue, ActionHelpRequested } ||
        homedir.ExpandError ||
        std.Io.Dir.RealPathFileAllocError ||
        Allocator.Error;

    fn checkArg(self: *Options, alloc: Allocator, arg: []const u8) CheckArgError!?[:0]const u8 {
        // The hook takes every argument, so `args.parse` never sees these.
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) return actionpkg.help_error;

        if (std.mem.cutPrefix(u8, arg, "--class=")) |rest| {
            self.class = try alloc.dupeSentinel(u8, std.mem.trim(u8, rest, &std.ascii.whitespace), 0);
            return null;
        }

        if (std.mem.cutPrefix(u8, arg, "--timeout=")) |rest| {
            self.timeout = std.fmt.parseInt(u64, rest, 10) catch return error.InvalidValue;
            if (self.timeout > 10_000) return error.InvalidValue;
            return null;
        }

        if (std.mem.cutPrefix(u8, arg, "--working-directory=")) |rest| {
            self._working_directory_seen = true;
            const stripped = std.mem.trim(u8, rest, &std.ascii.whitespace);
            if (std.mem.eql(u8, stripped, "home")) return try alloc.dupeSentinel(u8, arg, 0);
            if (std.mem.eql(u8, stripped, "inherit")) return try alloc.dupeSentinel(u8, arg, 0);
            const cwd: std.Io.Dir = .cwd();
            var expandhome_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const expanded = expanded: {
                var environ_map = try global.environMap();
                defer environ_map.deinit();
                break :expanded try homedir.expandHome(global.io(), &environ_map, stripped, &expandhome_buf);
            };
            var realpath_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const realpath = realpath_buf[0..try cwd.realPathFile(self._io, expanded, &realpath_buf)];
            return try alloc.printSentinel("--working-directory={s}", .{realpath}, 0);
        }

        return try alloc.dupeSentinel(u8, arg, 0);
    }

    pub fn deinit(self: *Options) void {
        if (self._arena) |arena| arena.deinit();
        self.* = undefined;
    }

    /// Enables "-h" and "--help" to work.
    pub fn help(self: Options) !void {
        _ = self;
        return actionpkg.help_error;
    }
};

/// The `new-window` will use native platform IPC to open up a new window in a
/// running instance of noctty.
///
/// If the `--class` flag is not set, the `new-window` command will try and
/// connect to a running instance of noctty based on what optimizations the
/// noctty CLI was compiled with. Otherwise the `new-window` command will try
/// and contact a running noctty instance that was configured with the same
/// `class` as was given on the command line.
///
/// All of the arguments after the `+new-window` argument (except for the
/// `--class` flag) are normally sent to the remote noctty instance and parsed
/// as command line flags. These flags override certain settings when creating
/// the first surface in the new window. A running instance accepts
/// `--working-directory`, `--title` and settings for the look of one window,
/// such as `--window-width`, `--font-size` and `--background`. Settings that it
/// applies to all of its windows, such as `--window-theme`, are left out with a
/// warning. Any other setting makes it refuse the whole request, and no window
/// opens.
/// `--launch-layout=<name>` is handled separately: it sends only the validated
/// layout name over a dedicated IPC request and cannot be combined with other
/// arguments.
/// `--command` and `-e` work only if no instance is running and noctty has to
/// start one: a running instance refuses to run a command it is sent. If `-e`
/// is found on the command line all following arguments will become part of the
/// command and no more arguments will be parsed for configuration settings.
///
/// If `--working-directory` is found on the command line and is a relative
/// path (i.e. doesn't start with `/`) it will be resolved to an absolute path
/// relative to the current working directory that the `noctty +new-window`
/// command is run from. `~/` prefixes will also be expanded to the user's home
/// directory.
///
/// For an ordinary new-window request, if `--working-directory` is _not_ found
/// on the command line, the directory that `noctty +new-window` is run from
/// will be passed to noctty, unless it is a network path, which a running
/// instance refuses. Layout requests use their saved pane directories.
///
/// On Win32, `+new-window` uses a native named-pipe IPC channel to forward the
/// collected command-line arguments into an already-running `noctty.exe`
/// instance. If no matching instance is available, noctty falls back to
/// launching a new `noctty.exe` process. If `--class` is provided, that value
/// is used as the instance namespace for both IPC lookup and process fallback.
///
/// Flags:
///
///   * `--class=<class>`: If set, open up a new window in a custom instance of
///     noctty. On Win32 this selects the IPC namespace and is also forwarded
///     to the fallback process launch path.
///
///   * `--timeout=<ms>`: Response timeout in milliseconds, from 0 through
///     10000. The default is 10000.
///
///   * `--command`: The command to be executed in the first surface of the new
///     window. A running instance refuses it.
///
///   * `--working-directory=<directory>`: The working directory to pass to noctty.
///
///   * `--title`: A title that will override the title of the first surface in
///     the new window. The title override may be edited or removed later.
///
///   * `--launch-layout=<name>`: Materialize the saved named layout in a new
///     window instead of creating a default first surface.
///
///   * `-e`: Any arguments after this will be interpreted as a command to
///     execute inside the first surface of the new window instead of the
///     default command. A running instance refuses it.
///
/// Available since: 1.2.0
pub fn run(alloc: Allocator) !u8 {
    var iter = try args.argsIterator(alloc, global.args());
    defer iter.deinit();

    var buffer: [1024]u8 = undefined;
    var stderr_writer = std.Io.File.stderr().writer(global.io(), &buffer);
    const stderr = &stderr_writer.interface;

    const result = runArgs(alloc, &iter, stderr);
    stderr.flush() catch {};
    return result;
}

fn runArgs(
    alloc_gpa: Allocator,
    argsIter: anytype,
    stderr: *std.Io.Writer,
) !u8 {
    return runArgsWithPerform(
        alloc_gpa,
        argsIter,
        stderr,
        performNewWindow,
    );
}

const PerformNewWindowFn = *const fn (
    alloc: Allocator,
    target: apprt.ipc.Target,
    arguments: ?[][:0]const u8,
    timeout_ms: u64,
) anyerror!bool;

fn runArgsWithPerform(
    alloc_gpa: Allocator,
    argsIter: anytype,
    stderr: *std.Io.Writer,
    performNewWindowFn: PerformNewWindowFn,
) !u8 {
    var opts: Options = .{ ._io = global.io() };
    defer opts.deinit();

    args.parse(Options, alloc_gpa, &opts, argsIter) catch |err| switch (err) {
        error.ActionHelpRequested => return err,
        else => {
            try stderr.print("Error parsing args: {}\n", .{err});
            return 1;
        },
    };

    // Print out any diagnostics, unless it's likely that the diagnostic was
    // generated trying to parse a "normal" configuration setting. Exit with an
    // error code if any diagnostics were printed.
    if (!opts._diagnostics.empty()) {
        var exit: bool = false;
        outer: for (opts._diagnostics.items()) |diagnostic| {
            if (diagnostic.location != .cli) continue :outer;
            inner: inline for (@typeInfo(Options).@"struct".field_names) |field| {
                if (field[0] == '_') continue :inner;
                if (std.mem.eql(u8, field, diagnostic.key)) {
                    try stderr.print("config error: {f}\n", .{diagnostic});
                    exit = true;
                }
            }
        }
        if (exit) return 1;
    }

    if (!opts._working_directory_seen and !hasLaunchLayoutArgument(opts._arguments.items)) {
        const cwd: std.Io.Dir = .cwd();
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const wd = buf[0..try cwd.realPathFile(global.io(), ".", &buf)];
        try prependImplicitDirectory(&opts, wd, stderr);
    }

    var arena = ArenaAllocator.init(alloc_gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    if (performNewWindowFn(
        alloc,
        if (opts.class) |class| .{ .class = class } else .detect,
        if (opts._arguments.items.len == 0) null else opts._arguments.items,
        opts.timeout,
    ) catch |err| switch (err) {
        // Refused before anything is sent.
        error.MixedLaunchLayoutArguments, error.InvalidAutomationAction => {
            try stderr.writeAll("--launch-layout takes a valid layout name and no other arguments.\n");
            return 1;
        },
        else => {
            try stderr.print("Sending the IPC or fallback launch failed: {}\n", .{err});
            return 5;
        },
    }) return 0;

    try stderr.print("+new-window could not find or start a matching noctty instance.\n", .{});
    return 5;
}

/// Omit an implicit directory that would make the instance refuse the
/// request. Insert an accepted one before any command introduced by -e.
fn prependImplicitDirectory(opts: *Options, wd: []const u8, stderr: *std.Io.Writer) !void {
    if (!working_directory.allowed(wd)) {
        return stderr.writeAll("Not passing the current directory: it is not on a local drive.\n");
    }
    const alloc = opts._arena.?.allocator();
    try opts._arguments.insert(alloc, 0, try alloc.printSentinel("--working-directory={s}", .{wd}, 0));
}

test "automation-new-window skips an implicit network directory and keeps the command" {
    var opts: Options = .{ ._io = std.testing.io, ._arena = .init(std.testing.allocator) };
    defer opts.deinit();
    try opts._arguments.appendSlice(opts._arena.?.allocator(), &.{ "-e", "example.exe" });
    var stderr: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer stderr.deinit();
    try prependImplicitDirectory(&opts, "\\\\server\\share", &stderr.writer);
    try std.testing.expectEqualStrings("Not passing the current directory: it is not on a local drive.\n", stderr.written());
    try std.testing.expectEqual(@as(usize, 2), opts._arguments.items.len);
    stderr.clearRetainingCapacity();
    try prependImplicitDirectory(&opts, "D:\\work", &stderr.writer);
    try std.testing.expectEqual(@as(usize, 0), stderr.written().len);
    try std.testing.expectEqual(@as(usize, 3), opts._arguments.items.len);
    try std.testing.expectEqualStrings("--working-directory=D:\\work", opts._arguments.items[0]);
    try std.testing.expectEqualStrings("-e", opts._arguments.items[1]);
    try std.testing.expectEqualStrings("example.exe", opts._arguments.items[2]);
}

fn performNewWindow(
    alloc: Allocator,
    target: apprt.ipc.Target,
    arguments: ?[][:0]const u8,
    timeout_ms: u64,
) !bool {
    return try apprt.App.performIpc(
        alloc,
        target,
        .new_window,
        .{ .arguments = arguments },
        timeout_ms,
    );
}

test "automation-new-window cli forwards class timeout and passthrough arguments" {
    const testing = std.testing;

    const Hook = struct {
        var called = false;

        fn perform(
            _: Allocator,
            target: apprt.ipc.Target,
            arguments: ?[][:0]const u8,
            timeout_ms: u64,
        ) !bool {
            called = true;
            const class = switch (target) {
                .class => |value| value,
                .detect => return error.UnexpectedTarget,
            };
            try testing.expectEqualStrings("lane9", class);
            try testing.expectEqual(@as(u64, 42), timeout_ms);
            try testing.expect(arguments != null);
            try testing.expectEqual(@as(usize, 2), arguments.?.len);
            try testing.expect(std.mem.startsWith(u8, arguments.?[0], "--working-directory="));
            try testing.expectEqualStrings("--title=kept", arguments.?[1]);
            return true;
        }
    };
    Hook.called = false;

    var iter = try std.process.Args.IteratorGeneral(.{}).init(
        testing.allocator,
        "--class=lane9 --timeout=42 --working-directory=. --title=kept",
    );
    defer iter.deinit();

    var stderr_buf = std.Io.Writer.Allocating.init(testing.allocator);
    defer stderr_buf.deinit();

    try testing.expectEqual(@as(u8, 0), try runArgsWithPerform(
        testing.allocator,
        &iter,
        &stderr_buf.writer,
        &Hook.perform,
    ));
    try testing.expect(Hook.called);
    try testing.expectEqualStrings("", stderr_buf.written());
}

test "automation-new-window cli asks for help before -e only" {
    const testing = std.testing;

    const Hook = struct {
        var called = false;

        fn perform(_: Allocator, _: apprt.ipc.Target, arguments: ?[][:0]const u8, _: u64) !bool {
            called = true;
            const argv = arguments.?;
            try testing.expectEqualStrings("--help", argv[argv.len - 1]);
            return true;
        }
    };
    Hook.called = false;

    var stderr_buf = std.Io.Writer.Allocating.init(testing.allocator);
    defer stderr_buf.deinit();

    for ([_][]const u8{ "--help", "-h", "--title=kept --help" }) |command_line| {
        var iter = try std.process.Args.IteratorGeneral(.{}).init(testing.allocator, command_line);
        defer iter.deinit();
        try testing.expectError(error.ActionHelpRequested, runArgsWithPerform(
            testing.allocator,
            &iter,
            &stderr_buf.writer,
            &Hook.perform,
        ));
        try testing.expect(!Hook.called);
    }

    var iter = try std.process.Args.IteratorGeneral(.{}).init(testing.allocator, "-e tool --help");
    defer iter.deinit();
    try testing.expectEqual(@as(u8, 0), try runArgsWithPerform(
        testing.allocator,
        &iter,
        &stderr_buf.writer,
        &Hook.perform,
    ));
    try testing.expect(Hook.called);
}

test "automation-new-window cli sends a symbolic working directory alone" {
    const testing = std.testing;

    const Hook = struct {
        fn perform(_: Allocator, _: apprt.ipc.Target, arguments: ?[][:0]const u8, _: u64) !bool {
            try testing.expectEqual(@as(usize, 1), arguments.?.len);
            try testing.expectEqualStrings("--working-directory=home", arguments.?[0]);
            return true;
        }
    };

    var iter = try std.process.Args.IteratorGeneral(.{}).init(testing.allocator, "--working-directory=home");
    defer iter.deinit();

    var stderr_buf = std.Io.Writer.Allocating.init(testing.allocator);
    defer stderr_buf.deinit();

    try testing.expectEqual(@as(u8, 0), try runArgsWithPerform(
        testing.allocator,
        &iter,
        &stderr_buf.writer,
        &Hook.perform,
    ));
}

test "automation-new-window cli rejects invalid timeout before ipc" {
    const testing = std.testing;

    const Hook = struct {
        var called = false;

        fn perform(_: Allocator, _: apprt.ipc.Target, _: ?[][:0]const u8, _: u64) !bool {
            called = true;
            return true;
        }
    };

    for ([_][]const u8{ "--timeout=10001", "--timeout=18446744073709551616" }) |command_line| {
        Hook.called = false;
        var iter = try std.process.Args.IteratorGeneral(.{}).init(testing.allocator, command_line);
        defer iter.deinit();

        var stderr_buf = std.Io.Writer.Allocating.init(testing.allocator);
        defer stderr_buf.deinit();

        try testing.expectEqual(@as(u8, 1), try runArgsWithPerform(
            testing.allocator,
            &iter,
            &stderr_buf.writer,
            &Hook.perform,
        ));
        try testing.expect(!Hook.called);
    }
}

test "automation-new-window cli maps layout usage errors to one and other failures to five" {
    const testing = std.testing;

    const Hook = struct {
        var failure: ?anyerror = null;

        fn perform(_: Allocator, _: apprt.ipc.Target, forwarded: ?[][:0]const u8, timeout_ms: u64) anyerror!bool {
            try testing.expectEqual(@as(u64, 10_000), timeout_ms);
            const ipc = @import("../apprt/win32/ipc_server.zig");
            const layout = try ipc.scanLaunchLayoutIpcArgument(forwarded);
            if (layout == .name) try @import("../apprt/win32_ipc.zig").validateLaunchLayoutName(layout.name);
            if (failure) |err| return err;
            return false;
        }
    };

    for ([_]struct { ?anyerror, u8, []const u8 }{
        .{ null, 5, "--working-directory=." },
        .{ error.IPCFailed, 5, "--launch-layout=Project" },
        .{ null, 1, "--launch-layout=Project --title=other" },
        .{ null, 1, "--launch-layout=" },
    }) |case| {
        Hook.failure = case[0];
        var iter = try std.process.Args.IteratorGeneral(.{}).init(testing.allocator, case[2]);
        defer iter.deinit();

        var stderr_buf = std.Io.Writer.Allocating.init(testing.allocator);
        defer stderr_buf.deinit();

        try testing.expectEqual(case[1], try runArgsWithPerform(
            testing.allocator,
            &iter,
            &stderr_buf.writer,
            &Hook.perform,
        ));
    }
}

fn hasLaunchLayoutArgument(arguments: []const [:0]const u8) bool {
    for (arguments) |arg| {
        if (std.mem.eql(u8, arg, "-e")) break;
        if (std.mem.startsWith(u8, arg, "--launch-layout=")) return true;
    }
    return false;
}

test "new-window layout request does not synthesize working directory" {
    try std.testing.expect(hasLaunchLayoutArgument(&.{"--launch-layout=demo"}));
    try std.testing.expect(hasLaunchLayoutArgument(&.{
        "--working-directory=C:\\tmp",
        "--launch-layout=demo",
    }));
    try std.testing.expect(!hasLaunchLayoutArgument(&.{"--title=demo"}));
    try std.testing.expect(!hasLaunchLayoutArgument(&.{
        "-e",
        "tool.exe",
        "--launch-layout=child-option",
    }));
    try std.testing.expect(hasLaunchLayoutArgument(&.{
        "--launch-layout=demo",
        "-e",
        "tool.exe",
    }));
}
