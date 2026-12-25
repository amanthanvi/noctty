//! Exec implements the logic for starting and stopping a subprocess with a
//! pty as well as spinning up the necessary read thread to read from the
//! pty and forward it to the Termio instance.
const Exec = @This();

const std = @import("std");
const builtin = @import("builtin");
const assert = @import("../quirks.zig").inlineAssert;
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const posix = std.posix;
const global = @import("../global.zig");
const xev = global.xev;
const apprt = @import("../apprt.zig");
const build_config = @import("../build_config.zig");
const configpkg = @import("../config.zig");
const crash = @import("../crash/main.zig");
const fastmem = @import("../fastmem.zig");
const internal_os = @import("../os/main.zig");
const renderer = @import("../renderer.zig");
const thread_role = @import("../sync/thread_role.zig");
const shell_integration = @import("shell_integration.zig");
const terminal = @import("../terminal/main.zig");
const terminfo = @import("../terminfo/main.zig");
const termio = @import("../termio.zig");
const wsl_env = @import("wsl_env.zig");
const Command = @import("../Command.zig");
const windows_shell = configpkg.windows_shell;
const ptypkg = @import("../pty.zig");
const Pty = ptypkg.Pty;
const EnvMap = std.process.Environ.Map;
const PasswdEntry = internal_os.passwd.Entry;
const windows = internal_os.windows;
const windows_ext = internal_os.windows_ext;
const ProcessInfo = @import("../pty.zig").ProcessInfo;
const compat_fd = @import("../lib/compat/fd.zig");

const log = std.log.scoped(.io_exec);
const flatpak_support = false;
const WindowsJobObjectPlan = if (builtin.os.tag == .windows) apprt.win32_job_object.Plan else void;
const darwin = if (builtin.os.tag.isDarwin()) struct {
    fn setThreadName(name: [*:0]const u8) void {
        internal_os.macos.pthread_setname_np(name);
    }
} else struct {
    fn setThreadName(_: [*:0]const u8) void {}
};

/// The termios poll rate in milliseconds.
const TERMIOS_POLL_MS = 200;
const WRITE_BUF_SIZE = 4 * 1024;
// ConPTY hands back large bursts; a 16 KiB batch made the reader the
// bottleneck on high-throughput output. 64 KiB is the product default.
const WINDOWS_READ_BUF_SIZE = 64 * 1024;

fn traceInstant(enabled: bool) ?std.Io.Timestamp {
    if (!enabled) return null;
    return .now(global.io(), .awake);
}

fn traceElapsedNs(started: ?std.Io.Timestamp) u64 {
    const start = started orelse return 0;
    return @intCast(@max(0, start.untilNow(global.io(), .awake).toNanoseconds()));
}

fn pathEntryEquals(a: []const u8, b: []const u8) bool {
    return if (builtin.os.tag == .windows)
        std.ascii.eqlIgnoreCase(a, b)
    else
        std.mem.eql(u8, a, b);
}

fn addGhosttyBinToPath(
    alloc: Allocator,
    env: *EnvMap,
    exe_dir: []const u8,
) !void {
    // Always export the resolved binary directory so shell integrations can
    // recover it even if they later replace PATH entirely.
    try env.put("GHOSTTY_BIN_DIR", exe_dir);

    const path = env.get("PATH") orelse {
        try env.put("PATH", exe_dir);
        return;
    };

    var it = std.mem.tokenizeScalar(u8, path, std.fs.path.delimiter);
    var is_first_entry = true;
    while (it.next()) |entry| {
        if (pathEntryEquals(entry, exe_dir)) {
            if (builtin.os.tag != .windows or is_first_entry) return;
            break;
        }
        is_first_entry = false;
    }

    const updated_path = if (builtin.os.tag == .windows)
        // Windows shells resolve bare `noctty` from PATH/PATHEXT.
        // Put the current install first so an older shim/exe earlier on
        // PATH doesn't shadow our local `noctty.com`.
        try internal_os.prependEnv(alloc, path, exe_dir)
    else
        try internal_os.appendEnv(alloc, path, exe_dir);
    defer alloc.free(updated_path);

    try env.put("PATH", updated_path);
}

/// Export TERM and COLORTERM, and outside Windows TERMINFO, for our terminfo
/// database in `dir`.
///
/// On Windows the readers of our entry are the ncurses tools of Git for
/// Windows: less (git's pager), vim, nano and tput. They find it in the
/// per-user terminfo directory where App.init installs it, and
/// apprt/win32_terminfo.zig explains why TERMINFO cannot point at `dir`
/// safely. An inherited TERMINFO that names `dir`, as older versions of noctty
/// exported it, is dropped. Whether that directory has the entry depends on
/// the child's HOME, which the configured `env` can change, so
/// putWindowsTerm settles TERM after those overrides.
fn putTermEnv(env: *EnvMap, term: []const u8, dir: []const u8) !void {
    try env.put("COLORTERM", "truecolor");
    try env.put("TERM", term);
    if (comptime builtin.os.tag != .windows) {
        try env.put("TERMINFO", dir);
        return;
    }

    if (env.get("TERMINFO")) |inherited| {
        if (samePath(inherited, dir)) _ = env.orderedRemove("TERMINFO");
    }
}

/// Settle TERM on Windows: when `term` names our entry and the child's
/// environment gives no per-user terminfo directory with it (portable mode, a
/// failed install, a configured HOME elsewhere, a home on the network, a home
/// git.exe and the MSYS2 runtime disagree on), fall back to xterm-256color, as
/// with no resources directory. TERM_PROGRAM still says ghostty.
fn putWindowsTerm(
    alloc: Allocator,
    env: *EnvMap,
    term: []const u8,
) !void {
    const ours = for (terminfo.compiled.fileNames(terminfo.ghostty) catch &.{}) |name| {
        if (std.mem.eql(u8, name, term)) break true;
    } else false;
    if (!ours) return;

    const home_terminfo = try apprt.win32_terminfo.homeTerminfoDir(alloc, env);
    defer if (home_terminfo) |path| alloc.free(path);
    const installed = if (home_terminfo) |path|
        apprt.win32_terminfo.hasEntry(alloc, path, term)
    else
        false;
    if (!installed) {
        log.info("no terminfo entry for TERM={s} in the per-user directory, using xterm-256color", .{term});
        try env.put("TERM", "xterm-256color");
    }
}

/// Whether two Windows paths are the same text, ignoring case and treating
/// `/` and `\` alike.
fn samePath(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        const xs = x == '/' or x == '\\';
        const ys = y == '/' or y == '\\';
        if (xs or ys) {
            if (xs != ys) return false;
        } else if (std.ascii.toLower(x) != std.ascii.toLower(y)) return false;
    }
    return true;
}

/// If we build with flatpak support then we have to keep track of
/// a potential execution on the host.
const FlatpakHostCommand = if (!flatpak_support) struct {
    pub const Completion = struct {};
} else internal_os.FlatpakHostCommand;

/// The subprocess state for our exec backend.
subprocess: Subprocess,

/// The original error that was classified as ProcessNotStarted.
process_start_error: ?anyerror = null,

/// Initialize the exec state. This will NOT start it, this only sets
/// up the internal state necessary to start it later.
pub fn init(
    alloc: Allocator,
    cfg: Config,
) !Exec {
    var subprocess = try Subprocess.init(alloc, cfg);
    errdefer subprocess.deinit();

    return .{ .subprocess = subprocess };
}

pub fn deinit(self: *Exec) void {
    self.subprocess.deinit();
}

/// Whether this pane runs WSL, decided from the launch command line as
/// `Subprocess.wsl_launch` says. A WSL started by another program inside the
/// pane (`cmd /c wsl`, `wsl` typed at a prompt), a distribution's own
/// launcher (`ubuntu.exe`), and a session adopted from a default-terminal
/// handoff do not count.
pub fn launchesWsl(self: *const Exec) bool {
    return self.subprocess.wsl_launch;
}

/// The distribution named by `-d`/`--distribution` in this pane's `wsl.exe`
/// launch command, or null when the pane is not WSL or its distribution is
/// implicit (`Subprocess.wsl_distro`).
pub fn wslDistro(self: *const Exec) ?[]const u8 {
    return self.subprocess.wsl_distro;
}

/// Call to initialize the terminal state as necessary for this backend.
/// This is called before any termio begins. This should not be called
/// after termio begins because it may put the internal terminal state
/// into a bad state.
pub fn initTerminal(self: *Exec, term: *terminal.Terminal) !void {
    // Every Windows pty is a pseudo console, which keeps its own screen
    // buffer without scrollback and sends nothing after a resize. A resize
    // that pulled our scrollback back into the active area would leave the
    // two disagreeing about which line is on which row, and the absolute
    // cursor moves console programs draw with would land on the wrong rows.
    if (comptime builtin.os.tag == .windows) term.flags.resize_pull_scrollback = false;

    // If we have an initial pwd requested by the subprocess, then we
    // set that on the terminal now. This allows rapidly initializing
    // new surfaces to use the proper pwd.
    if (self.subprocess.initial_pwd) |pwd| term.setPwd(pwd) catch |err| {
        log.warn("error setting initial pwd err={}", .{err});
    };

    // Setup our initial grid/screen size from the terminal. This
    // A normally spawned pty does not exist yet, but an adopted handoff pty is
    // already open and its signal pipe can disappear before this first resize.
    try self.resize(.{
        .columns = term.cols,
        .rows = term.rows,
    }, .{
        .width = term.width_px,
        .height = term.height_px,
    });
}

pub fn threadEnter(
    self: *Exec,
    alloc: Allocator,
    io: *termio.Termio,
    td: *termio.Termio.ThreadData,
) !void {
    // Start our subprocess
    self.process_start_error = null;
    const pty_fds = self.subprocess.start(alloc) catch |err| {
        const StartError = @TypeOf(err) || error{ OpenptyFailed, ExecFailedInChild };
        switch (@as(StartError, @errorCast(err))) {
            // We're in the child. Nothing more we can do but abnormal exit.
            // The Command will output some additional information.
            error.ExecFailedInChild => std.process.exit(1),

            // Keep the tailored pty exhaustion message in Thread.
            error.OpenptyFailed => return error.OpenptyFailed,

            // Only errors from the subprocess start boundary use the
            // confirmed no-child wording in Thread.
            else => {
                self.process_start_error = err;
                log.warn("failed to start subprocess err={}", .{err});

                // On Windows the launch can fail *after* CreateProcessW has
                // already produced a child (job object attach, exit-code
                // probe, initial thread resume). Unwind attempts to terminate
                // that child, and in the exit-code-probe case it had already
                // exited on its own — either way we do not own it by the time
                // we get here, but "no child process was created" would be a
                // false statement, so those failures get their own report.
                if (self.subprocess.windows_process_created) {
                    return error.ProcessStartedThenFailed;
                }

                return error.ProcessNotStarted;
            },
        }
    };
    errdefer self.subprocess.stop();

    // Watcher to detect subprocess exit
    const is_adopted = if (comptime builtin.os.tag == .windows)
        self.subprocess.adopted_client_process != null
    else
        false;
    var process: ?xev.Process = if (is_adopted)
        null
    else if (self.subprocess.process) |v| switch (v) {
        .fork_exec => |cmd| try xev.Process.init(cmd.pid orelse return error.ProcessNoPid),

        // If we're executing via Flatpak then we can't do
        // traditional process watching (its implemented
        // as a special case in os/flatpak.zig) since the
        // command is on the host.
        .flatpak => null,
    } else return error.ProcessNotStarted;
    errdefer if (process) |*p| p.deinit();

    // Track our process start time for abnormal exits
    const process_start: std.Io.Timestamp = .now(global.io(), .awake);

    // Create our pipe that we'll use to kill our read thread.
    // pipe[0] is the read end, pipe[1] is the write end.
    const pipe = try internal_os.pipe();
    // Win32 handles, closed with CloseHandle: 0.17's posix.system.close is
    // the C runtime's, which takes no HANDLE (conpty-io-boundary 4.3).
    errdefer _ = windows.exp.kernel32.CloseHandle(pipe[0]);
    errdefer _ = windows.exp.kernel32.CloseHandle(pipe[1]);

    // Setup our stream so that we can write.
    var stream = xev.Stream.initFd(pty_fds.write);
    errdefer stream.deinit();

    // Start our timer to read termios state changes. This is used
    // to detect things such as when password input is being done
    // so we can render the terminal in a different way.
    var termios_timer = try xev.Timer.init();
    errdefer termios_timer.deinit();

    // Start our read thread
    const read_thread = if (comptime builtin.os.tag == .windows)
        try std.Thread.spawn(
            internal_os.surfaceThreadSpawnConfig(),
            ReadThread.threadMainWindows,
            .{ pty_fds.read, io, pipe[0], self.subprocess.adopted_client_process, process_start },
        )
    else
        try std.Thread.spawn(
            internal_os.surfaceThreadSpawnConfig(),
            ReadThread.threadMainPosix,
            .{ pty_fds.read, io, pipe[0] },
        );
    read_thread.setName(global.io(), "io-reader") catch {};
    io.surface_mailbox.surface.noteBenchmarkIoReaderSpawned();

    const command: ?*Command = if (self.subprocess.process) |*subprocess| switch (subprocess.*) {
        .fork_exec => |*cmd| cmd,
        .flatpak => null,
    } else null;

    // Setup our threadata backend state to be our own
    td.backend = .{ .exec = .{
        .start = process_start,
        .write_stream = stream,
        .process = process,
        .command = command,
        .read_thread = read_thread,
        .read_thread_pipe = pipe[1],
        .read_thread_fd = pty_fds.read,
        .stopping = &io.stopping,
        .termios_timer = termios_timer,
        .write_pool = .empty,
    } };

    // Start our process watcher. If we have an xev.Process use it.
    if (process) |*p| p.wait(
        td.loop,
        &td.backend.exec.process_wait_c,
        termio.Termio.ThreadData,
        td,
        processExit,
    ) else if (!is_adopted and comptime flatpak_support) flatpak: {
        switch (self.subprocess.process orelse break :flatpak) {
            // If we're in flatpak and we have a flatpak command
            // then we can run the special flatpak logic for watching.
            .flatpak => |*c| c.waitXev(
                td.loop,
                &td.backend.exec.flatpak_wait_c,
                termio.Termio.ThreadData,
                td,
                flatpakExit,
            ),

            .fork_exec => {},
        }
    }

    // Start our termios timer. We don't support this on Windows.
    // Fundamentally, we could support this on Windows so we're just
    // waiting for someone to implement it.
    if (comptime builtin.target.os.tag != .windows) {
        termios_timer.run(
            td.loop,
            &td.backend.exec.termios_timer_c,
            TERMIOS_POLL_MS,
            termio.Termio.ThreadData,
            td,
            termiosTimer,
        );
    }
}

pub fn threadExit(self: *Exec, td: *termio.Termio.ThreadData) void {
    assert(td.backend == .exec);
    const exec = &td.backend.exec;

    if (exec.exited) self.subprocess.externalExit();
    self.subprocess.stop();

    // Stop our read thread. `Surface.deinit` has normally set the flag
    // already, before it stopped this thread; an IO thread that ends on its
    // own has not.
    exec.stopping.store(true, .release);
    if (comptime builtin.target.os.tag == .windows) {
        // The quit byte goes through WriteFile, never the C runtime's write
        // on a HANDLE (conpty-io-boundary 4.3). The Windows reader stops on
        // `stopping` and the repeated cancel below, not on this byte.
        var written: windows.DWORD = 0;
        if (windows_ext.WriteFile(exec.read_thread_pipe, "x", 1, &written, null) == 0) {
            switch (windows.GetLastError()) {
                // Our read thread closed its end already, which is what we
                // were trying to achieve.
                .BROKEN_PIPE, .NO_DATA => {},
                else => |err| log.warn("error writing to read thread quit pipe err={}", .{err}),
            }
        }
    } else switch (posix.errno(posix.system.write(exec.read_thread_pipe, "x", 1))) {
        .SUCCESS => {},

        // EPIPE means that our read thread is closed already, which is
        // completely fine since that is what we were trying to achieve.
        .PIPE => {},

        else => |e| log.warn(
            "error writing to read thread quit pipe err=E{s}",
            .{@tagName(e)},
        ),
    }

    if (comptime builtin.os.tag == .windows) {
        ReadThread.cancelReadUntilExit(exec.read_thread_fd, exec.read_thread);
    }

    exec.read_thread.join();
}

/// Called on the IO thread with the hosting window's visibility, including
/// minimize/restore. Only adopted sessions use handoff signals.
pub fn ptyVisibility(self: *Exec, visible: bool) !void {
    if (comptime builtin.os.tag != .windows) return;
    const pty = if (self.subprocess.pty) |*value| value else return;
    if (self.subprocess.adopted_client_process != null) {
        try pty.setAdoptedVisibility(visible);
    } else {
        try pty.showPseudoConsole(visible);
    }
}

/// Called on the IO thread when the terminal's tab moved to another window.
/// An adopted session gets no signal it may not know
/// (`Pty.reparentPseudoConsole` is a no-op for it).
pub fn ptyOwner(self: *Exec, owner: usize) !void {
    if (comptime builtin.os.tag != .windows) return;
    const pty = if (self.subprocess.pty) |*value| value else return;
    if (owner == 0) return;
    try pty.reparentPseudoConsole(@ptrFromInt(owner));
}

/// Called on the IO thread after the terminal cleared its screen locally.
pub fn ptyClear(self: *Exec, keep_cursor_row: bool) bool {
    if (comptime builtin.os.tag != .windows) return false;
    const pty = if (self.subprocess.pty) |*value| value else return false;
    if (!pty.hasSynchronizedClear()) return false;
    pty.clearPseudoConsole(keep_cursor_row) catch |err| {
        log.warn("pty clear signal failed err={}", .{err});
        return false;
    };
    return true;
}

pub fn focusGained(
    self: *Exec,
    td: *termio.Termio.ThreadData,
    focused: bool,
) !void {
    _ = self;

    // Windows has no termios, so there is nothing to poll.
    if (comptime builtin.target.os.tag == .windows) return;

    assert(td.backend == .exec);
    const execdata = &td.backend.exec;

    if (!focused) {
        // Flag the timer to end on the next iteration. This is
        // a lot cheaper than doing full timer cancellation.
        execdata.termios_timer_running = false;
    } else {
        // Always set this to true. There is a race condition if we lose
        // focus and regain focus before the termios timer ticks where
        // if we don't set this unconditionally the timer will end on
        // the next iteration.
        execdata.termios_timer_running = true;

        // If we're focused, we want to start our termios timer. We
        // only do this if it isn't already running. We use the termios
        // callback because that'll trigger an immediate state check AND
        // start the timer.
        if (execdata.termios_timer_c.state() != .active) {
            _ = termiosTimer(td, undefined, undefined, {});
        }
    }
}

/// A test's stand-in for the pty resize. Set, `resize` calls it in place of
/// the subprocess's before reading any field, so a partial Termio with
/// `.backend = .{ .exec = undefined }` can count its pty resizes. Only
/// "Termio.resize resizes the pty once, and the terminal when the pty
/// refuses" in Termio.zig sets it; other builds have no hook.
pub var test_resize_hook: if (builtin.is_test) ?*const fn () error{ResizeRefused}!void else void =
    if (builtin.is_test) null else {};

pub fn resize(
    self: *Exec,
    grid_size: renderer.GridSize,
    screen_size: renderer.ScreenSize,
) !void {
    if (comptime builtin.is_test) {
        if (test_resize_hook) |hook| return hook();
    }
    return try self.subprocess.resize(grid_size, screen_size);
}

fn processExitCommon(td: *termio.Termio.ThreadData, exit_code: u32) void {
    assert(td.backend == .exec);
    const execdata = &td.backend.exec;
    execdata.exited = true;
    if (execdata.command) |cmd| cmd.closeWindowsJobObject();

    // Determine how long the process was running for.
    const runtime_ms: u64 = @max(
        0,
        execdata.start.untilNow(global.io(), .awake).toMilliseconds(),
    );
    log.debug("child process exited status={} runtime={}ms", .{ exit_code, runtime_ms });

    // We always notify the surface immediately that the child has
    // exited and some metadata about the exit, unless the surface is
    // closing: its app thread is then waiting for this thread.
    _ = td.surface_mailbox.push(.{
        .child_exited = .{
            .exit_code = exit_code,
            .runtime_ms = runtime_ms,
        },
    }, .{ .forever_unless = execdata.stopping });
}

fn processExit(
    td_: ?*termio.Termio.ThreadData,
    _: *xev.Loop,
    _: *xev.Completion,
    r: xev.Process.WaitError!u32,
) xev.CallbackAction {
    const exit_code = r catch unreachable;
    processExitCommon(td_.?, exit_code);
    return .disarm;
}

fn flatpakExit(
    td_: ?*termio.Termio.ThreadData,
    _: *xev.Loop,
    _: *FlatpakHostCommand.Completion,
    r: FlatpakHostCommand.WaitError!u8,
) void {
    const exit_code = r catch unreachable;
    processExitCommon(td_.?, exit_code);
}

fn termiosTimer(
    td_: ?*termio.Termio.ThreadData,
    _: *xev.Loop,
    _: *xev.Completion,
    r: xev.Timer.RunError!void,
) xev.CallbackAction {
    // log.debug("termios timer fired", .{});

    if (comptime builtin.os.tag == .windows) {
        _ = r catch {};
        return .disarm;
    }

    _ = r catch |err| switch (err) {
        // This is sent when our timer is canceled. That's fine.
        error.Canceled => return .disarm,

        else => {
            log.warn("error in termios timer callback err={}", .{err});
            @panic("crash in termios timer callback");
        },
    };

    const td = td_.?;
    assert(td.backend == .exec);
    const exec = &td.backend.exec;

    // This is kind of hacky but we rebuild a Pty struct to get the
    // termios data.
    const mode: ptypkg.Mode = (Pty{
        .master = exec.read_thread_fd,
        .slave = undefined,
    }).getMode() catch |err| err: {
        log.warn("error getting termios mode err={}", .{err});

        // If we have an error we return the default mode values
        // which are the likely values.
        break :err .{};
    };

    // If the mode changed, then we process it.
    if (!std.meta.eql(mode, exec.termios_mode)) mode_change: {
        log.debug("termios change mode={}", .{mode});
        exec.termios_mode = mode;

        // We assume we're in some sort of password input if we're
        // in canonical mode and not echoing. This is a heuristic.
        const password_input = mode.canonical and !mode.echo;

        // If our password input state changed on the terminal then
        // we notify the surface.
        {
            td.renderer_state.mutex.lockUncancelable();
            defer td.renderer_state.mutex.unlock();
            const t = td.renderer_state.terminal;
            if (t.flags.password_input == password_input) {
                break :mode_change;
            }
        }

        // We have to notify the surface that we're in password input.
        // We must block on this because the balanced true/false state
        // of this is critical to apprt behavior.
        _ = td.surface_mailbox.push(.{
            .password_input = password_input,
        }, .{ .forever = {} });
    }

    // Repeat the timer
    if (exec.termios_timer_running) {
        exec.termios_timer.run(
            td.loop,
            &exec.termios_timer_c,
            TERMIOS_POLL_MS,
            termio.Termio.ThreadData,
            td,
            termiosTimer,
        );
    }

    return .disarm;
}

pub fn queueWrite(
    self: *Exec,
    alloc: Allocator,
    td: *termio.Termio.ThreadData,
    data: []const u8,
    linefeed: bool,
) !void {
    _ = self;
    const exec = &td.backend.exec;

    // If our process is exited then we don't send any more writes.
    if (exec.exited) return;

    // We go through and chunk the data if necessary to fit into
    // our cached buffers that we can queue to the stream. Every chunk
    // checks out its own request+buffer and `ttyWrite` returns exactly
    // that one, so a chunk can never be handed out again while it is
    // still queued (see `ThreadData.Write`).
    var i: usize = 0;
    while (i < data.len) {
        const w = try exec.write_pool.create(alloc);
        w.td = exec;
        const buf = &w.buf;
        const slice = slice: {
            // The maximum end index is either the end of our data or
            // the end of our buffer, whichever is smaller.
            const max = @min(data.len, i + buf.len);

            // Fast
            if (!linefeed) {
                fastmem.copy(u8, buf, data[i..max]);
                const len = max - i;
                i = max;
                break :slice buf[0..len];
            }

            // Slow, have to replace \r with \r\n
            var buf_i: usize = 0;
            while (i < data.len and buf_i < buf.len - 1) {
                const ch = data[i];
                i += 1;

                if (ch != '\r') {
                    buf[buf_i] = ch;
                    buf_i += 1;
                    continue;
                }

                // CRLF
                buf[buf_i] = '\r';
                buf[buf_i + 1] = '\n';
                buf_i += 2;
            }

            break :slice buf[0..buf_i];
        };

        //for (slice) |b| log.warn("write: {x}", .{b});

        exec.write_stream.queueWrite(
            td.loop,
            &exec.write_queue,
            &w.req,
            .{ .slice = slice },
            ThreadData.Write,
            w,
            ttyWrite,
        );
    }
}

fn ttyWrite(
    w_: ?*ThreadData.Write,
    _: *xev.Loop,
    _: *xev.Completion,
    _: xev.Stream,
    _: xev.WriteBuffer,
    r: xev.WriteError!usize,
) xev.CallbackAction {
    // xev has already popped this request off the write queue and does
    // not touch it again after a `.disarm`, so it can go back now.
    const w = w_.?;
    w.td.write_pool.destroy(w);

    const d = r catch |err| {
        log.err("write error: {}", .{err});
        return .disarm;
    };
    _ = d;
    //log.info("WROTE: {d}", .{d});

    return .disarm;
}

/// The thread local data for the exec implementation.
pub const ThreadData = struct {
    /// One queued pty write: the xev request and the bytes it writes.
    /// Both must stay pointer-stable until the write completes, so they
    /// are checked out together per chunk and returned by pointer.
    ///
    /// This replaced a ring of requests and a ring of buffers that were
    /// handed out by index and returned by count. Growing that ring while
    /// its oldest in-flight slot was not slot 0 made it later hand out a
    /// slot that was still queued, which rewrote a pending request and
    /// cut the write queue: whole 4 KiB chunks of a large paste or OSC 52
    /// reply were dropped, including the reply's terminator, and later
    /// input was spliced in its place. That is how an OSC 52 paste ended up
    /// typed into Neovim as base64 (#261). Upstream Ghostty replaced the
    /// same pool with `std.heap.MemoryPool` in e0ef934f7.
    pub const Write = struct {
        /// Back-pointer so the completion callback can return this
        /// write to the pool it came from.
        td: *ThreadData,

        /// The libxev write request.
        req: xev.WriteRequest,

        /// The bytes being written.
        buf: [WRITE_BUF_SIZE]u8,
    };

    /// Process start time and boolean of whether its already exited.
    start: std.Io.Timestamp,
    exited: bool = false,

    /// The data stream is the main IO for the pty.
    write_stream: xev.Stream,

    /// The process watcher
    process: ?xev.Process,

    /// Command backing the process watcher, if this is a local child.
    command: ?*Command = null,

    /// Pool of pty write states. Every `create` must be matched by a
    /// `destroy` of the same pointer once its write completes.
    write_pool: std.heap.MemoryPool(Write),

    /// The write queue for the data stream.
    write_queue: xev.WriteQueue = .{},

    /// This is used for both waiting for the process to exit and then
    /// subsequently to wait for the data_stream to close.
    process_wait_c: xev.Completion = .{},

    // The completion specific to Flatpak process waiting. If
    // we aren't compiling with Flatpak support this is zero-sized.
    flatpak_wait_c: FlatpakHostCommand.Completion = .{},

    /// Reader thread state
    read_thread: std.Thread,
    read_thread_pipe: posix.fd_t,
    read_thread_fd: posix.fd_t,
    stopping: *std.atomic.Value(bool),

    /// The timer to detect termios state changes.
    termios_timer: xev.Timer,
    termios_timer_c: xev.Completion = .{},
    termios_timer_running: bool = true,

    /// The last known termios mode. Used for change detection
    /// to prevent unnecessary locking of expensive mutexes.
    termios_mode: ptypkg.Mode = .{},

    pub fn deinit(self: *ThreadData, alloc: Allocator) void {
        _ = windows.exp.kernel32.CloseHandle(self.read_thread_pipe);

        // Clear our write pool. We know we aren't ever going to do
        // any more IO since we stop our data stream below so we can just
        // drop this.
        self.write_pool.deinit(alloc);

        // Stop our process watcher
        if (self.process) |*p| p.deinit();

        // Stop our write stream
        self.write_stream.deinit();

        // Stop our termios timer
        self.termios_timer.deinit();
    }
};

pub const Config = struct {
    command: ?configpkg.Command = null,
    /// Windows: the command line `command` was split from (a user profile's),
    /// passed to CreateProcess unchanged when the argv finally run is exactly
    /// its split. See `windows_shell.verbatimCommandLine`.
    command_line: ?[]const u8 = null,
    /// The environment for the subprocess. init takes ownership of this
    /// whether or not it succeeds, so the caller must not free it after
    /// calling init.
    env: EnvMap,
    env_override: configpkg.RepeatableStringMap = .{},
    inject_pwd: bool = true,
    shell_integration: configpkg.Config.ShellIntegration = .detect,
    shell_integration_features: configpkg.Config.ShellIntegrationFeatures = .{},
    utf8_console: configpkg.Utf8Console = .auto,
    /// How to create the pty: ConPTY's text measurement and hosting window.
    pty_options: ptypkg.OpenOptions = .{},
    cursor_blink: ?bool = null,
    working_directory: ?[]const u8 = null,
    working_directory_home: bool = false,
    resources_dir: ?[]const u8,
    term: []const u8,

    rt_pre_exec_info: Command.RtPreExecInfo,
    rt_post_fork_info: Command.RtPostForkInfo,
    windows_job_object_plan: WindowsJobObjectPlan = if (builtin.os.tag == .windows) .{ .mode = .never } else {},
    adopted_session: if (builtin.os.tag == .windows) ?ptypkg.AdoptedSession else void = if (builtin.os.tag == .windows) null else {},
};

const Subprocess = struct {
    const c = @import("posix_c");

    arena: std.heap.ArenaAllocator,
    cwd: ?[:0]const u8,
    /// The directory the shell starts in, which the terminal has until the
    /// shell reports one. `cwd`, except for a `wsl.exe` told to start
    /// elsewhere; null when only Linux knows where that is.
    initial_pwd: ?[:0]const u8,
    env: ?EnvMap,
    args: []const [:0]const u8,
    windows_cmd_shell: bool,
    /// The line `start` hands CreateProcess as written, when it still
    /// describes `args`; null quotes `args` as usual.
    command_line: ?[]const u8 = null,
    grid_size: renderer.GridSize,
    screen_size: renderer.ScreenSize,
    pty_options: ptypkg.OpenOptions = .{},
    pty: ?Pty = null,
    process: ?Process = null,
    adopted_client_process: if (builtin.os.tag == .windows) ?windows.HANDLE else void = if (builtin.os.tag == .windows) null else {},

    /// Whether a failed `start` got far enough that Windows actually created
    /// a child process. See `Command.windows_process_created`. Always false
    /// on other platforms, where `start` failing means no child exists.
    windows_process_created: bool = false,

    /// A WSL launch whose `TERM` `start` still has to list in `WSLENV`, once
    /// the distribution has said it knows the entry. See `wsl_env`.
    wsl_probe: ?wsl_env.Probe = null,

    /// Whether this launch starts WSL: `wsl.exe` (`wsl_env.launchArgv`) or
    /// WSL's `bash.exe` launcher (`wsl_env.launchesBashLauncher`). Either
    /// lists the terminal's identity in `WSLENV`, and a POSIX path such a
    /// pane prints is a Linux path. Set by `init` and never changed, so the
    /// surface may read it on its own thread (`Exec.launchesWsl`).
    wsl_launch: bool = false,

    /// The distribution name given via `-d` or `--distribution` when this
    /// launch starts `wsl.exe`, or null when the pane is not WSL, uses the
    /// default distribution or `bash.exe`, or its command line cannot be
    /// statically identified (for example a `cmd /C` pipeline or `%DISTRO%`).
    /// Slice lives in `arena`; set by `init` and never changed, so the
    /// surface may read it on its own thread (`Exec.wslDistro`).
    wsl_distro: ?[]const u8 = null,

    rt_pre_exec_info: Command.RtPreExecInfo,
    rt_post_fork_info: Command.RtPostForkInfo,
    windows_job_object_plan: WindowsJobObjectPlan,

    /// Union that represents the running process type.
    const Process = union(enum) {
        /// Standard POSIX fork/exec
        fork_exec: Command,

        /// Flatpak DBus command
        flatpak: FlatpakHostCommand,
    };

    /// Initialize the subprocess. This will NOT start it, this only sets
    /// up the internal state necessary to start it later.
    pub fn init(gpa: Allocator, cfg: Config) !Subprocess {
        // We have a lot of maybe-allocations that all share the same lifetime
        // so use an arena so we don't end up in an accounting nightmare.
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const alloc = arena.allocator();

        if (comptime builtin.os.tag == .windows) if (cfg.adopted_session) |session| {
            return .{
                .arena = arena,
                .env = cfg.env,
                .cwd = null,
                .initial_pwd = null,
                .args = &.{},
                // An adopted session never spawns anything, so there is no
                // command line to wrap in `cmd.exe /C`.
                .windows_cmd_shell = false,
                .grid_size = .{},
                .screen_size = .{ .width = 1, .height = 1 },
                .pty = session.pty,
                .adopted_client_process = session.client_process,
                .rt_pre_exec_info = cfg.rt_pre_exec_info,
                .rt_post_fork_info = cfg.rt_post_fork_info,
                // Adopted sessions never create or join a noctty job object.
                .windows_job_object_plan = .{ .mode = .never },
            };
        };

        // Get our env. If a default env isn't provided by the caller
        // then we get it ourselves.
        var env = cfg.env;
        // The env is ours from the call on, also when we fail: the puts
        // below can grow it, which leaves the caller's copy stale.
        errdefer env.deinit();

        // If we have a resources dir then set our env var
        if (cfg.resources_dir) |dir| {
            log.info("found Ghostty resources dir: {s}", .{dir});
            try env.put("GHOSTTY_RESOURCES_DIR", dir);
        }

        // Set our TERM var. This is a bit complicated because we want to use
        // the ghostty TERM value but we want to only do that if we have
        // ghostty in the TERMINFO database.
        //
        // For now, we just look up a bundled dir but in the future we should
        // also load the terminfo database and look for it.
        if (cfg.resources_dir) |base| {
            // Assume that the resources directory is adjacent to the terminfo
            // database
            var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const dir = try std.mem.print(&buf, "{s}/terminfo", .{
                std.fs.path.dirname(base) orelse unreachable,
            });
            try putTermEnv(&env, cfg.term, dir);
        } else {
            if (comptime builtin.target.os.tag.isDarwin()) {
                log.warn("ghostty terminfo not found, using xterm-256color", .{});
                log.warn("the terminfo SHOULD exist on macos, please ensure", .{});
                log.warn("you're using a valid app bundle.", .{});
            }

            try env.put("TERM", "xterm-256color");
            try env.put("COLORTERM", "truecolor");
        }

        // Add our binary to the path if we can find it.
        ghostty_path: {
            // Skip this for flatpak since host cannot reach them
            if ((comptime flatpak_support) and
                internal_os.isFlatpak())
            {
                break :ghostty_path;
            }

            var exe_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const exe_bin_path = exe_buf[0 .. std.process.executablePath(
                global.io(),
                &exe_buf,
            ) catch |err| {
                log.warn("failed to get ghostty exe path err={}", .{err});
                break :ghostty_path;
            }];
            const exe_dir = std.fs.path.dirname(exe_bin_path) orelse break :ghostty_path;
            log.debug(
                "{s} ghostty bin on path dir={s}",
                .{ if (builtin.os.tag == .windows) "prepending" else "appending", exe_dir },
            );
            try addGhosttyBinToPath(alloc, &env, exe_dir);
        }

        // On macOS, export additional data directories from our
        // application bundle.
        if (comptime builtin.target.os.tag.isDarwin()) darwin: {
            const resources_dir = cfg.resources_dir orelse break :darwin;

            var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;

            const xdg_data_dir_key = "XDG_DATA_DIRS";
            if (std.mem.print(&buf, "{s}/..", .{resources_dir})) |data_dir| {
                try env.put(
                    xdg_data_dir_key,
                    try appendEnv(
                        alloc,
                        env.get(xdg_data_dir_key) orelse "/usr/local/share:/usr/share",
                        data_dir,
                    ),
                );
            } else |err| {
                log.warn("error building {s}; err={}", .{ xdg_data_dir_key, err });
            }

            const manpath_key = "MANPATH";
            if (std.mem.print(&buf, "{s}/../man", .{resources_dir})) |man_dir| {
                // Always append with colon in front, as it mean that if
                // `MANPATH` is empty, then it should be treated as an extra
                // path instead of overriding all paths set by OS.
                try env.put(
                    manpath_key,
                    try appendEnvAlways(
                        alloc,
                        env.get(manpath_key) orelse "",
                        man_dir,
                    ),
                );
            } else |err| {
                log.warn("error building {s}; man pages may not be available; err={}", .{ manpath_key, err });
            }
        }

        // Set environment variables used by some programs (such as neovim) to detect
        // which terminal emulator and version they're running under.
        try env.put("TERM_PROGRAM", "ghostty");
        try env.put("TERM_PROGRAM_VERSION", build_config.version_string);

        // VTE_VERSION is set by gnome-terminal and other VTE-based terminals.
        // We don't want our child processes to think we're running under VTE.
        // This is not apprt-specific, so we do it here.
        _ = env.orderedRemove("VTE_VERSION");

        const utf8_console = if (builtin.os.tag == .windows)
            windows_shell.shouldApplyUtf8ConsoleForCurrentSystem(cfg.utf8_console)
        else
            false;

        // Integration can turn a config string into direct argv. Its bare
        // executable lookup must see the PATH/PATHEXT the child will receive.
        // Keep all other user overrides last, including integration variables.
        if (builtin.os.tag == .windows) {
            var it = cfg.env_override.iterator();
            while (it.next()) |entry| {
                const key = entry.key_ptr.*;
                if (std.ascii.eqlIgnoreCase(key, "PATH") or std.ascii.eqlIgnoreCase(key, "PATHEXT"))
                    try env.put(key, entry.value_ptr.*);
            }
        }

        // Setup our shell integration, if we can.
        const shell_command: configpkg.Command = shell: {
            const configured_shell_command: configpkg.Command =
                cfg.command orelse switch (builtin.os.tag) {
                    .windows => try windows_shell.defaultCommand(alloc),
                    else => .{ .shell = "sh" },
                };
            const default_shell_command = if (builtin.os.tag == .windows)
                try windows_shell.executableCommand(alloc, configured_shell_command)
            else
                configured_shell_command;

            // Always set up shell features (GHOSTTY_SHELL_FEATURES). These are
            // used by both automatic and manual shell integrations.
            try shell_integration.setupFeatures(
                &env,
                cfg.shell_integration_features,
                cfg.cursor_blink orelse true,
            );

            const force: ?shell_integration.Shell = switch (cfg.shell_integration) {
                .none => {
                    // This is a source of confusion for users despite being
                    // opt-in since it results in some Ghostty features not
                    // working. We always want to log it.
                    log.info("shell integration disabled by configuration", .{});
                    break :shell default_shell_command;
                },

                .detect => null,
                .bash => .bash,
                .elvish => .elvish,
                .fish => .fish,
                .nushell => .nushell,
                .zsh => .zsh,
            };

            const dir = cfg.resources_dir orelse {
                log.warn("no resources dir set, shell integration disabled", .{});
                break :shell default_shell_command;
            };

            const integration = try shell_integration.setup(
                alloc,
                dir,
                default_shell_command,
                &env,
                force,
                utf8_console,
            ) orelse {
                log.info("automatic shell integration not injected", .{});
                break :shell default_shell_command;
            };

            log.info(
                "shell integration automatically injected shell={}",
                .{integration.shell},
            );

            break :shell integration.command;
        };

        const launch_command: configpkg.Command = if (builtin.os.tag == .windows)
            try windows_shell.prepareCommand(
                alloc,
                shell_command,
                cfg.working_directory,
                cfg.working_directory_home,
                utf8_console,
            )
        else
            shell_command;

        // Add the environment variables that override any others.
        var term_overridden = false;
        {
            var it = cfg.env_override.iterator();
            while (it.next()) |entry| {
                try env.put(entry.key_ptr.*, entry.value_ptr.*);
                if (std.ascii.eqlIgnoreCase(entry.key_ptr.*, "TERM")) term_overridden = true;
            }
        }

        // A configured TERM is the user's; otherwise check our entry under
        // the HOME the child actually gets.
        if (comptime builtin.os.tag == .windows) {
            if (cfg.resources_dir != null and !term_overridden) {
                try putWindowsTerm(alloc, &env, cfg.term);
            }
        }

        // Build our args list
        const exec_command = execCommand(
            alloc,
            launch_command,
            internal_os.passwd,
        ) catch |err| switch (err) {
            // If we fail to allocate space for the command we want to
            // execute, we'd still like to try to run something so
            // Ghostty can launch (and maybe the user can debug this further).
            // Realistically, if you're getting OOM, I think other stuff is
            // about to crash, but we can try.
            error.OutOfMemory => oom: {
                log.warn("failed to allocate space for command args, falling back to basic shell", .{});

                // The comptime here is important to ensure the full slice
                // is put into the binary data and not the stack.
                break :oom ExecCommand{
                    .args = comptime switch (builtin.os.tag) {
                        .windows => &.{"cmd.exe"},
                        else => &.{"/bin/sh"},
                    },
                    .windows_cmd_shell = false,
                };
            },

            // This logs on its own, this is a bad error.
            error.SystemError => return err,
        };

        // Only the final cmd /C wrapper needs this guard. Apply it after
        // integration, launch preparation and user environment overrides.
        try windows_shell.configureShellSearch(&env, exec_command.windows_cmd_shell);

        // A user profile's line, kept only while it still splits to the argv
        // this launch runs: integration, the WSL rewrite, the cmd preamble and
        // `initial-command` all change that argv.
        const command_line: ?[]const u8 = if (comptime builtin.os.tag == .windows)
            if (try windows_shell.verbatimCommandLine(
                alloc,
                cfg.command_line,
                exec_command.args,
                exec_command.windows_cmd_shell,
            )) |line| try alloc.dupe(u8, line) else null
        else
            null;

        // We separate the terminal-visible PWD from the Windows host cwd.
        // For WSL launches, the shell may start in `~` or another WSL path
        // via `wsl.exe --cd ...`, while CreateProcess still needs a valid
        // Windows-local working directory.
        const shell_dir: ?[:0]u8 = if (builtin.os.tag == .windows) pwd: {
            const resolved = try windows_shell.shellPwd(
                alloc,
                cfg.working_directory,
                windows_shell.isWslCommand(launch_command),
            );
            if (resolved) |value| break :pwd try alloc.dupeSentinel(u8, value, 0);
            break :pwd null;
        } else if (cfg.working_directory) |cwd|
            try alloc.dupeSentinel(u8, cwd, 0)
        else
            null;
        const shell_pwd = if (builtin.os.tag == .windows and !cfg.inject_pwd) null else shell_dir;
        const cwd: ?[:0]u8 = if (builtin.os.tag == .windows) cwd: {
            const resolved = try windows_shell.safeCurrentDirectory(
                alloc,
                cfg.working_directory,
                cfg.working_directory_home,
                windows_shell.isWslCommand(launch_command),
            );
            if (resolved) |value| break :cwd try alloc.dupeSentinel(u8, value, 0);
            break :cwd null;
        } else shell_pwd;

        // The line's `--cd` is the pane's own directory when it has one, else
        // the Linux home or one the line names itself.
        const initial_pwd = if (builtin.os.tag == .windows and windows_shell.wslNamesDirectory(launch_command))
            shell_dir
        else
            cwd;

        if (builtin.os.tag == .windows) {
            log.info("windows launch host_cwd={f} shell_pwd={f} is_wsl={}", .{
                internal_os.redact.optionalBytes(cwd),
                internal_os.redact.optionalBytes(shell_pwd),
                windows_shell.isWslCommand(launch_command),
            });
        }

        // Propagate the current working directory (CWD) to the shell, enabling
        // the shell to display the current directory name rather than the
        // resolved path for symbolic links. This is important and based
        // on the same behavior in Konsole and Kitty (see the linked issues):
        // https://bugs.kde.org/show_bug.cgi?id=242114
        // https://github.com/kovidgoyal/kitty/issues/1595
        // https://github.com/ghostty-org/ghostty/discussions/7769
        if (shell_pwd) |pwd| try env.put("PWD", pwd);

        // wsl.exe passes a Linux process only what WSLENV lists, so the
        // terminal's identity has to be listed there, for WSL's bash.exe
        // launcher too. Do it after every override, to merge the user's own
        // WSLENV instead of replacing it. TERM waits for `start`, which can
        // ask the distribution of a wsl.exe launch.
        const wsl_argv: ?[]const [:0]const u8 = if (comptime builtin.os.tag == .windows)
            try wsl_env.launchArgv(alloc, exec_command.args, exec_command.windows_cmd_shell)
        else
            null;
        const wsl_launch = if (comptime builtin.os.tag == .windows)
            wsl_argv != null or
                try wsl_env.launchesBashLauncher(alloc, exec_command.args, exec_command.windows_cmd_shell, &env)
        else
            false;
        if (wsl_launch) try wsl_env.forwardIdentity(&env, term_overridden);
        const wsl_distro: ?[]const u8 = if (wsl_argv) |argv| distro: {
            if (exec_command.windows_cmd_shell and !wsl_env.canProbeShell(exec_command.args[2])) break :distro null;
            break :distro wsl_env.explicitDistribution(argv);
        } else null;
        const wsl_probe: ?wsl_env.Probe = if (comptime builtin.os.tag == .windows) wsl: {
            const argv = wsl_argv orelse break :wsl null;
            if (term_overridden or std.mem.eql(u8, cfg.term, "xterm-256color")) break :wsl null;
            const can_probe = if (exec_command.windows_cmd_shell)
                wsl_env.canProbeShell(exec_command.args[2]) and wsl_env.cmdAutoRunAbsent()
            else
                wsl_env.canProbeDirect(argv[0]);
            if (!can_probe) break :wsl null;
            break :wsl .{ .argv = argv, .term = try alloc.dupe(u8, cfg.term), .cwd = cwd };
        } else null;

        return .{
            .arena = arena,
            .env = env,
            .cwd = cwd,
            .initial_pwd = initial_pwd,
            .args = exec_command.args,
            .windows_cmd_shell = exec_command.windows_cmd_shell,
            .command_line = command_line,
            .pty_options = cfg.pty_options,

            .rt_pre_exec_info = cfg.rt_pre_exec_info,
            .rt_post_fork_info = cfg.rt_post_fork_info,
            .windows_job_object_plan = cfg.windows_job_object_plan,
            .wsl_probe = wsl_probe,
            .wsl_launch = wsl_launch,
            .wsl_distro = wsl_distro,

            // Should be initialized with initTerminal call.
            .grid_size = .{},
            .screen_size = .{ .width = 1, .height = 1 },
        };
    }

    /// Clean up the subprocess. This will stop the subprocess if it is started.
    pub fn deinit(self: *Subprocess) void {
        self.stop();
        if (self.pty) |*pty| pty.deinit();
        if (comptime builtin.os.tag == .windows) if (self.adopted_client_process) |handle| {
            _ = windows_ext.CloseHandle(handle);
            self.adopted_client_process = null;
        };
        if (self.env) |*env| env.deinit();
        self.arena.deinit();
        self.* = undefined;
    }

    /// Start the subprocess. If the subprocess is already started this
    /// will crash.
    pub fn start(self: *Subprocess, alloc: Allocator) !struct {
        read: Pty.Fd,
        write: Pty.Fd,
    } {
        if (comptime builtin.os.tag == .windows) if (self.adopted_client_process != null) {
            const pty = if (self.pty) |*value| value else return error.ProcessNotStarted;
            std.debug.assert(pty.isAdopted());
            return .{ .read = pty.out_pipe, .write = pty.in_pipe };
        };

        assert(self.pty == null and self.process == null);

        // The distribution decides whether it can take our TERM. Ask it here,
        // off the UI thread, which `init` runs on.
        if (comptime builtin.os.tag == .windows) if (self.wsl_probe) |probe| {
            self.wsl_probe = null;
            if (self.env) |*env| try wsl_env.forwardProbedTerm(alloc, env, probe);
        };

        // This function is funny because on POSIX systems it can
        // fail in the forked process. This is flipped to true if
        // we're in an error state in the forked process (child
        // process).
        var in_child: bool = false;

        // Create our pty
        var pty = try Pty.open(.{
            .ws_row = @intCast(self.grid_size.rows),
            .ws_col = @intCast(self.grid_size.columns),
            .ws_xpixel = @intCast(self.screen_size.width),
            .ws_ypixel = @intCast(self.screen_size.height),
        }, self.pty_options);
        self.pty = pty;
        errdefer if (!in_child) {
            if (comptime builtin.target.os.tag != .windows) {
                _ = posix.system.close(pty.slave);
            }

            pty.deinit();
            self.pty = null;
        };

        // Cleanup we only run in our parent when we successfully start
        // the process.
        defer if (!in_child and self.process != null) {
            if (comptime builtin.target.os.tag != .windows) {
                // Once our subcommand is started we can close the slave
                // side. This prevents the slave fd from being leaked to
                // future children.
                _ = posix.system.close(pty.slave);
            }

            // Successful start we can clear out some memory.
            if (self.env) |*env| {
                env.deinit();
                self.env = null;
            }
        };

        log.debug("starting command command={f}", .{internal_os.redact.argv(self.args)});

        // If we can't access the cwd, then don't set any cwd and inherit.
        // This is important because our cwd can be set by the shell (OSC 7)
        // and we don't want to break new windows.
        const cwd: ?[:0]const u8 = if (self.cwd) |proposed| cwd: {
            if (comptime builtin.os.tag == .windows) {
                if (windows_shell.isWslArgv(self.args) and windows_shell.isWslPath(proposed)) {
                    break :cwd null;
                }
            }

            if ((comptime flatpak_support) and internal_os.isFlatpak()) {
                // Flatpak sandboxing prevents access to certain reserved paths
                // regardless of configured permissions. Perform a test spawn
                // to get around this problem
                //
                // https://docs.flatpak.org/en/latest/sandbox-permissions.html#reserved-paths
                log.info("flatpak detected, will use host command to verify cwd access", .{});
                const dev_null = try std.Io.Dir.cwd().openFile(
                    global.io(),
                    "/dev/null",
                    .{ .mode = .read_write },
                );
                defer dev_null.close(global.io());
                var cmd: internal_os.FlatpakHostCommand = .{
                    .argv = &[_][]const u8{
                        "/bin/sh",
                        "-c",
                        ":",
                    },
                    .cwd = proposed,
                    .stdin = dev_null.handle,
                    .stdout = dev_null.handle,
                    .stderr = dev_null.handle,
                };
                _ = cmd.spawn(alloc) catch |err| {
                    log.warn("cannot spawn command at cwd, ignoring: {}", .{err});
                    break :cwd null;
                };
                _ = try cmd.wait();

                break :cwd proposed;
            }

            if (std.Io.Dir.cwd().access(global.io(), proposed, .{})) {
                break :cwd proposed;
            } else |err| {
                log.warn("cannot access cwd, ignoring: {}", .{err});
                break :cwd null;
            }
        } else null;

        // In flatpak, we use the HostCommand to execute our shell.
        if (comptime flatpak_support) if (internal_os.isFlatpak()) {
            // Flatpak command must have a stable pointer.
            self.process = .{ .flatpak = .{
                .argv = self.args,
                .cwd = cwd,
                .env = if (self.env) |*env| env else null,
                .stdin = pty.slave,
                .stdout = pty.slave,
                .stderr = pty.slave,
            } };
            var cmd = &self.process.?.flatpak;
            const pid = try cmd.spawn(alloc);
            errdefer killCommandFlatpak(cmd);

            log.info("started subcommand on host via flatpak API path={s} pid={}", .{
                self.args[0],
                pid,
            });

            return .{
                .read = pty.master,
                .write = pty.master,
            };
        };

        // Build our subcommand
        var cmd: Command = .{
            .path = self.args[0],
            .args = self.args,
            .windows_cmd_shell = self.windows_cmd_shell,
            .windows_command_line = self.command_line,
            .env = if (self.env) |*env| env else null,
            .cwd = cwd,
            .stdin = if (builtin.os.tag == .windows) null else .{ .handle = pty.slave },
            .stdout = if (builtin.os.tag == .windows) null else .{ .handle = pty.slave },
            .stderr = if (builtin.os.tag == .windows) null else .{ .handle = pty.slave },
            .pseudo_console = if (builtin.os.tag == .windows) pty.pseudoConsole().? else {},
            .os_pre_exec = switch (comptime builtin.os.tag) {
                .windows => null,
                else => f: {
                    const f = struct {
                        fn callback(cmd: *Command) ?u8 {
                            const sp = cmd.getData(Subprocess) orelse unreachable;
                            sp.childPreExec() catch |err| log.err(
                                "error initializing child: {}",
                                .{err},
                            );
                            return null;
                        }
                    };
                    break :f f.callback;
                },
            },
            .rt_pre_exec = if (comptime @hasDecl(apprt.runtime, "pre_exec")) apprt.runtime.pre_exec.preExec else null,
            .rt_pre_exec_info = self.rt_pre_exec_info,
            .rt_post_fork = if (comptime @hasDecl(apprt.runtime, "post_fork")) apprt.runtime.post_fork.postFork else null,
            .rt_post_fork_info = self.rt_post_fork_info,
            .windows_job_object_plan = self.windows_job_object_plan,
            .data = self,
        };

        cmd.start(alloc) catch |err| {
            // `cmd` is a stack local that is about to go away, so lift the
            // "did Windows create a child?" answer onto the Subprocess before
            // unwinding. Without this the caller cannot distinguish a launch
            // that never happened from one that failed during setup after
            // the child was created (cleanup only attempts to stop it).
            if (comptime builtin.os.tag == .windows) {
                self.windows_process_created = cmd.windows_process_created;
            }

            // We have to do this because start on Windows can't
            // ever return ExecFailedInChild
            const StartError = error{ExecFailedInChild} || @TypeOf(err);
            switch (@as(StartError, err)) {
                // If we fail in our child we need to flag it so our
                // errdefers don't run.
                error.ExecFailedInChild => {
                    in_child = true;
                    return err;
                },

                else => return err,
            }
        };
        errdefer killCommand(&cmd) catch |err| {
            log.warn("error killing command during cleanup err={}", .{err});
        };
        log.info("started subcommand path={s} pid={?}", .{ self.args[0], cmd.pid });

        self.process = .{ .fork_exec = cmd };
        return switch (builtin.target.os.tag) {
            .windows => .{
                .read = pty.out_pipe,
                .write = pty.in_pipe,
            },

            else => .{
                .read = pty.master,
                .write = pty.master,
            },
        };
    }

    /// This should be called after fork but before exec in the child process.
    /// To repeat: this function RUNS IN THE FORKED CHILD PROCESS before
    /// exec is called; it does NOT run in the main Ghostty process.
    fn childPreExec(self: *Subprocess) !void {
        // Setup our pty
        try self.pty.?.childPreExec();
    }

    /// Called to notify that we exited externally so we can unset our
    /// running state.
    pub fn externalExit(self: *Subprocess) void {
        if (comptime builtin.os.tag == .windows) if (self.adopted_client_process != null) return;
        switch (self.process orelse return) {
            .fork_exec => |*cmd| {
                cmd.closeWindowsJobObject();
                cmd.closeWindowsProcess();
            },
            .flatpak => {},
        }
        self.process = null;
    }

    /// Stop the subprocess. This is safe to call anytime. This will wait
    /// for the subprocess to register that it has been signalled, but not
    /// for it to terminate, so it will not block; on Windows it waits up to
    /// `kill_wait_ms` for the terminated child to exit.
    /// This does not close the pty.
    pub fn stop(self: *Subprocess) void {
        if (comptime builtin.os.tag == .windows) if (self.adopted_client_process != null) {
            // The client and OpenConsole server are adopted, never children.
            // Closing the signal pipe requests shutdown without terminating
            // either process.
            if (self.pty) |*pty| pty.closeAdoptedSignal();
            return;
        };

        switch (self.process orelse return) {
            .fork_exec => |*cmd| {
                // Note: this will also wait for the command to exit, so
                // DO NOT call cmd.wait
                killCommand(cmd) catch |err|
                    log.err("error sending SIGHUP to command, may hang: {}", .{err});
                cmd.closeWindowsProcess();
            },

            .flatpak => |*cmd| if (comptime flatpak_support) {
                killCommandFlatpak(cmd) catch |err|
                    log.err("error sending SIGHUP to command, may hang: {}", .{err});
                _ = cmd.wait() catch |err|
                    log.err("error waiting for command to exit: {}", .{err});
            },
        }

        self.process = null;
    }

    /// Resize the pty subprocess. This is safe to call anytime.
    pub fn resize(
        self: *Subprocess,
        grid_size: renderer.GridSize,
        screen_size: renderer.ScreenSize,
    ) !void {
        self.grid_size = grid_size;
        self.screen_size = screen_size;

        if (self.pty) |*pty| {
            // It is theoretically possible for the grid or screen size to
            // exceed u16, although the terminal in that case isn't very
            // usable. This should be protected upstream but we still clamp
            // in case there is a bad caller which has happened before.
            try pty.setSize(.{
                .ws_row = std.math.cast(u16, grid_size.rows) orelse std.math.maxInt(u16),
                .ws_col = std.math.cast(u16, grid_size.columns) orelse std.math.maxInt(u16),
                .ws_xpixel = std.math.cast(u16, screen_size.width) orelse std.math.maxInt(u16),
                .ws_ypixel = std.math.cast(u16, screen_size.height) orelse std.math.maxInt(u16),
            });
        }
    }

    /// Kill the underlying subprocess: SIGHUP to its process group, or on
    /// Windows TerminateProcess on the child. This also waits for the command
    /// to exit, on Windows for at most `kill_wait_ms`.
    fn killCommand(command: *Command) !void {
        defer command.closeWindowsJobObject();
        if (command.pid) |pid| {
            switch (builtin.target.os.tag) {
                .windows => {
                    if (windows.exp.kernel32.TerminateProcess(pid, 0) == windows.FALSE) {
                        return windows.unexpectedError(windows.GetLastError());
                    }

                    // Termination completes asynchronously. Wait for it, but
                    // not forever: a close blocks the app thread until this
                    // returns, and a process stuck in its kernel teardown
                    // would hold it for good.
                    switch (windows_ext.kernel32.WaitForSingleObject(pid, kill_wait_ms)) {
                        windows_ext.WAIT_OBJECT_0 => {},
                        windows_ext.WAIT_TIMEOUT => log.warn("child process still exiting after {d} ms", .{kill_wait_ms}),
                        else => return windows.unexpectedError(windows_ext.kernel32.GetLastError()),
                    }
                },

                else => try killPid(pid),
            }
        }
    }

    fn killPid(pid: c.pid_t) !void {
        const pgid = getpgid(pid) orelse return;

        // It is possible to send a killpg between the time that
        // our child process calls setsid but before or simultaneous
        // to calling execve. In this case, the direct child dies
        // but grandchildren survive. To work around this, we loop
        // and repeatedly kill the process group until all
        // descendents are well and truly dead. We will not rest
        // until the entire family tree is obliterated.
        while (true) {
            switch (posix.errno(c.killpg(pgid, c.SIGHUP))) {
                .SUCCESS => log.debug("process group killed pgid={}", .{pgid}),
                else => |err| killpg: {
                    if ((comptime builtin.target.os.tag.isDarwin()) and
                        err == .PERM)
                    {
                        log.debug("killpg failed with EPERM, expected on Darwin and ignoring", .{});
                        break :killpg;
                    }

                    log.warn("error killing process group pgid={} err={}", .{ pgid, err });
                    return error.KillFailed;
                },
            }

            // See Command.zig wait for why we specify WNOHANG.
            // The gist is that it lets us detect when children
            // are still alive without blocking so that we can
            // kill them again.
            const res_pid = while (true) {
                const rc = posix.system.waitpid(pid, null, std.c.W.NOHANG);
                if (posix.errno(rc) == .INTR) continue;
                break rc;
            };
            log.debug("waitpid result={}", .{res_pid});
            if (res_pid != 0) break;
            try std.Io.sleep(global.io(), .fromMilliseconds(10), .awake);
        }
    }

    fn getpgid(pid: c.pid_t) ?c.pid_t {
        // Get our process group ID. Before the child pid calls setsid
        // the pgid will be ours because we forked it. Its possible that
        // we may be calling this before setsid if we are killing a surface
        // VERY quickly after starting it.
        const my_pgid = c.getpgid(0);

        // We loop while pgid == my_pgid. The expectation if we have a valid
        // pid is that setsid will eventually be called because it is the
        // FIRST thing the child process does and as far as I can tell,
        // setsid cannot fail. I'm sure that's not true, but I'd rather
        // have a bug reported than defensively program against it now.
        while (true) {
            const pgid = c.getpgid(pid);
            if (pgid == my_pgid) {
                log.warn("pgid is our own, retrying", .{});
                std.Io.sleep(global.io(), .fromMilliseconds(10), .awake) catch {};
                continue;
            }

            // Don't know why it would be zero but its not a valid pid
            if (pgid == 0) return null;

            // If the pid doesn't exist then... we're done!
            if (pgid == c.ESRCH) return null;

            // If we have an error we're done.
            if (pgid < 0) {
                log.warn("error getting pgid for kill", .{});
                return null;
            }

            return pgid;
        }
    }

    /// How long `killCommand` waits for a terminated Windows child to exit.
    const kill_wait_ms = 2000;

    /// Kill the underlying process started via Flatpak host command.
    /// This sends a signal via the Flatpak API.
    fn killCommandFlatpak(command: *FlatpakHostCommand) !void {
        try command.signal(c.SIGHUP, true);
    }

    /// Get information about the process(es) running within the subprocess.
    /// Returns `null` if there was an error getting the information or the
    /// information is not available on a particular platform.
    pub fn getProcessInfo(self: *Subprocess, comptime info: ProcessInfo) ?ProcessInfo.Type(info) {
        const pty = &(self.pty orelse return null);
        return pty.getProcessInfo(info);
    }
};

/// The read thread works with a companion gather thread to form a two-stage
/// pipeline that moves pty output into the terminal:
///
///   io-gather:  read()/poll() the pty into one of a few rotating
///               buffers, batching bulk output.
///   io-reader:  hand each filled buffer to processOutput (terminal
///               lock, VT parse, state update, render scheduling).
///
/// This used to be a single serial loop (and still is on Windows):
///
///   while (true) { blocking_read(); exit_if_eof(); process(); }
///
/// I found on macOS that the kernel tty output queue caps every read
/// on the master at 1 KB no matter how large the read buffer is. This means
/// that producers (e.g. `cat`) stall with the above architecture because
/// there are windows in the `process()` part where we aren't draining
/// the kernel pty fd.
///
/// Instead, having a separate thread gather and drain the kernel pty
/// into a rotating set of preallocated buffers minimizes this stall
/// period to effectively zero: while the io-reader thread parses
/// one batch, the gather thread is draining the kernel queue. There is
/// still stalling (our VT parse is a bottleneck now), but we don't stall
/// between them.
///
/// Interactive latency is preserved: a batch is delivered on the
/// first EAGAIN unless the stream is saturated (>= 1 KiB gathered
/// means the writer filled the kernel queue), in which case we bridge
/// the producer's microsecond refill gaps with a short poll, bounded
/// by a small total budget per batch that is well under a display
/// frame. This means that small outputs that are more typical continue
/// to be interactive.
///
/// We use basic poll/read syscalls here because we are only
/// monitoring two fds and this is still much faster and lower
/// overhead than any async mechanism.
pub const ReadThread = struct {
    /// The number of buffers rotated between the gather and parse
    /// stages. The gather stage can run at most this many batches
    /// ahead of the parse stage before it blocks, which (via the
    /// kernel pty queue) is also what preserves flow control to the
    /// child. Empirically chosen through measurements on an M4 Max.
    /// Less than 4 there are minor slowdowns, above 4 there are no
    /// improvements.
    const buffer_count = 4;

    /// The capacity of each gather buffer. One batch is also the unit
    /// of work the parse stage does per terminal lock acquisition, so
    /// this bounds both gather latency and lock hold time.
    const buffer_capacity = 64 * 1024;

    /// How many gathered bytes mark a stream as saturated. The macOS
    /// kernel tty output queue hands the master at most about 1 KiB
    /// per read, so gathering a full 1 KiB means the writer filled
    /// the queue (a bulk stream worth briefly waiting on), while
    /// anything smaller is an interactive trickle that must be
    /// delivered with no added latency.
    const bridge_threshold = 1024;

    /// How many times an EAGAIN on a saturated stream is retried
    /// with an immediate read before we're willing to sleep in poll.
    /// Basically, a spin retry.
    ///
    /// The writer refills the drained kernel queue within a few
    /// microseconds, while a sleep and wakeup through poll costs
    /// several more. If the gather stage sleeps on every refill gap,
    /// the whole pipeline degenerates to lockstep with the writer at
    /// about 1 KiB per wakeup. A short burst of nonblocking reads
    /// bridges nearly all refill gaps without sleeping. Measured, 8
    /// to 16 retries catches over 90% of the gaps and nearly doubles
    /// the saturated drain rate, and larger values helped little.
    /// The cost is bounded to at most this many extra ~0.5us read
    /// syscalls per gap, and we only spin on streams that already
    /// gathered a full kernel queue, so an idle or interactive
    /// terminal never spins.
    const bridge_spin_max = 16;

    /// How long one bridge poll waits for the writer's next refill
    /// once the spin retries above have failed. If the stream is
    /// quiet for this long the burst is over and we deliver what we
    /// have.
    const bridge_poll_timeout_ms = 1;

    /// The longest one batch may spend bridging refill gaps before it
    /// is delivered regardless. This bounds output latency for
    /// streams that produce just enough to keep bridging. Three
    /// milliseconds is well under one display frame, so batching is
    /// invisible on screen.
    const gather_budget_ns = 3 * std.time.ns_per_ms;

    /// The state shared between the gather and parse stages. This is
    /// a fixed ring of buffers plus the metadata to rotate ownership
    /// between the two threads. A buffer is owned by exactly one
    /// stage at a time, so buffer contents need no locking. Only the
    /// ring metadata is guarded by the mutex.
    const Pipeline = struct {
        mutex: std.Io.Mutex = .init,

        /// Signaled when a batch is published or the gather stage is
        /// done. Waited on by the parse stage.
        batch_ready: std.Io.Condition = .init,

        /// Signaled when a batch has been consumed. Waited on by the
        /// gather stage when all buffers are in flight (backpressure).
        slot_free: std.Io.Condition = .init,

        /// The number of valid bytes in each buffer. Set at publish
        /// time by the gather stage, read by the parse stage.
        lens: [buffer_count]usize = @splat(0),

        /// Ring state: head is the next slot the gather stage fills,
        /// tail is the next slot the parse stage consumes, count is
        /// the number of published, unconsumed batches.
        head: usize = 0,
        tail: usize = 0,
        count: usize = 0,

        /// Set by the gather stage (under the mutex) while it sleeps
        /// in a bridge poll. The parse stage only writes to the idle
        /// pipe when this is set, so an interactive terminal never
        /// pays the pipe syscalls.
        bridging: bool = false,

        /// A self-pipe the parse stage uses to interrupt the gather
        /// stage's bridge poll the moment it runs out of batches.
        /// Bridging a refill gap is only free while the parse stage
        /// is busy; once it goes idle, every additional microsecond
        /// spent bridging is added straight to output latency. The
        /// write end is used by the parse stage, the read end is
        /// polled by the gather stage. -1 when unavailable, in which
        /// case bridge polls are bounded by their timeout only.
        idle_read_fd: posix.fd_t = -1,
        idle_write_fd: posix.fd_t = -1,

        /// Set by the gather stage when the stream is over (quit
        /// signal, EOF, or pty error). The parse stage drains any
        /// remaining batches and then exits.
        done: bool = false,

        /// The buffer storage itself.
        bufs: [buffer_count][buffer_capacity]u8 = undefined,
    };

    /// How the reader calls `Termio.processOutput`: inlined, except in Debug,
    /// where a real call keeps the renderer-state lock it takes recorded as
    /// processOutput's own. Zig 0.15.2 named the caller for a site inlined
    /// into it (PLAN.md §2.7 RQ11, §19.1); 0.17.1 names the inline frame
    /// itself. The Debug call is kept, by the 1B.9 ruling: the Debug suite's
    /// role pairs were measured with it, and inlining it is a change of its
    /// own.
    const process_output_modifier: std.builtin.CallModifier =
        if (builtin.mode == .debug) .auto else .always_inline;

    fn threadMainPosix(fd: posix.fd_t, io: *termio.Termio, quit: posix.fd_t) void {
        // Always close our end of the pipe when we exit.
        defer _ = posix.system.close(quit);

        // Right now, on Darwin, `std.Thread.setName` can only name the current
        // thread, and we have no way to get the current thread from within it,
        // so instead we use this code to name the thread instead.
        if (builtin.os.tag.isDarwin()) {
            darwin.setThreadName("io-reader");
            setQosClass();
        }

        // Setup our crash metadata
        crash.sentry.thread_state = .{
            .type = .io,
            .surface = io.surface_mailbox.surface,
        };
        defer crash.sentry.thread_state = null;

        // Set the fd to non-blocking so the gather stage can drain it
        // in a tight loop and fall back to poll for readiness. The
        // pipeline can't run with a blocking fd (a blocking read
        // would hang the gather stage on a quiet pty), but this also
        // can't realistically fail on a valid pty master.
        if (!setNonblock(fd)) {
            log.err("read thread exiting, pty fd must be non-blocking", .{});
            return;
        }

        // Shared pipeline
        var pipeline: Pipeline = .{};

        // The idle self-pipe (see the Pipeline field docs). If we
        // can't create it we still run correctly, bridge polls are
        // just bounded by their timeout instead of being interrupted
        // when the parse stage goes idle.
        if (compat_fd.pipe2(.{
            .CLOEXEC = true,
            .NONBLOCK = true,
        })) |fds| {
            pipeline.idle_read_fd = fds[0];
            pipeline.idle_write_fd = fds[1];
        } else |err| {
            log.warn("read thread failed to create idle pipe err={}", .{err});
        }
        defer if (pipeline.idle_read_fd >= 0) {
            compat_fd.close(pipeline.idle_read_fd);
            compat_fd.close(pipeline.idle_write_fd);
        };

        const gather_thread = std.Thread.spawn(
            .{},
            gatherMainPosix,
            .{ fd, quit, &pipeline },
        ) catch |err| {
            // If we can't spawn a thread the process is already
            // doomed (every surface spawns several), so don't try
            // to limp along.
            log.err("read thread exiting, failed to spawn gather thread err={}", .{err});
            return;
        };
        defer gather_thread.join();
        if (comptime !builtin.target.os.tag.isDarwin()) {
            gather_thread.setName(global.io(), "io-gather") catch {};
        }

        // This thread is the parse stage. We consume batches in ring
        // order until the gather stage reports the stream is over and
        // the ring is drained.
        while (true) {
            const batch: []const u8 = batch: {
                pipeline.mutex.lockUncancelable(global.io());
                defer pipeline.mutex.unlock(global.io());
                while (pipeline.count == 0) {
                    if (pipeline.done) return;
                    pipeline.batch_ready.waitUncancelable(global.io(), &pipeline.mutex);
                }
                const slot = pipeline.tail;
                break :batch pipeline.bufs[slot][0..pipeline.lens[slot]];
            };

            // The batch buffer is owned by this stage until we advance
            // the tail below, so it is safe to read outside the lock.
            io.processOutput(batch);

            {
                pipeline.mutex.lockUncancelable(global.io());
                pipeline.tail = (pipeline.tail + 1) % buffer_count;
                pipeline.count -= 1;
                const wake = pipeline.count == 0 and
                    pipeline.bridging and
                    pipeline.idle_write_fd >= 0;
                pipeline.mutex.unlock(global.io());
                pipeline.slot_free.signal(global.io());

                // We ran out of batches while the gather stage is
                // bridging a refill gap: interrupt its poll so it
                // delivers what it has instead of sleeping out the
                // timeout while we sit idle.
                if (wake) {
                    _ = posix.system.write(pipeline.idle_write_fd, "i", 1);
                }
            }

            // Batch boundary: hand the renderer state mutex off if
            // the renderer is waiting. See renderer.State.lockDemand.
            io.renderer_state.yieldToDemand(global.io());
        }
    }

    /// The gather stage. This drains the pty into rotating buffers,
    /// bridging the kernel queue's refill gaps for saturated streams,
    /// and publishes each batch to the parse stage. This thread owns
    /// all fd monitoring, including the quit fd.
    fn gatherMainPosix(fd: posix.fd_t, quit: posix.fd_t, pipeline: *Pipeline) void {
        if (builtin.target.os.tag.isDarwin()) {
            internal_os.macos.pthread_setname_np(&"io-gather".*);
            setQosClass();
        }

        // However we exit, tell the parse stage the stream is over so
        // it drains the ring and joins us.
        defer {
            pipeline.mutex.lockUncancelable(global.io());
            pipeline.done = true;
            pipeline.mutex.unlock(global.io());
            pipeline.batch_ready.signal(global.io());
        }

        // The fds we poll: data on the pty, our quit notification,
        // and the parse stage's idle wake. The idle fd only
        // participates in bridge polls (the parse stage only writes
        // while we're bridging), so the outer poll slices it off.
        var pollfds: [3]posix.pollfd = .{
            .{ .fd = fd, .events = posix.POLL.IN, .revents = undefined },
            .{ .fd = quit, .events = posix.POLL.IN, .revents = undefined },
            .{ .fd = pipeline.idle_read_fd, .events = posix.POLL.IN, .revents = undefined },
        };

        while (true) {
            // Claim the next free buffer. This blocks only when the
            // parse stage is a full ring behind, which is exactly when
            // we should stop reading and let the kernel queue exert
            // backpressure on the child.
            const buf: *[buffer_capacity]u8 = buf: {
                pipeline.mutex.lockUncancelable(global.io());
                defer pipeline.mutex.unlock(global.io());
                while (pipeline.count == buffer_count) {
                    pipeline.slot_free.waitUncancelable(global.io(), &pipeline.mutex);
                }
                break :buf &pipeline.bufs[pipeline.head];
            };

            var total: usize = 0;
            var bridge_start: ?std.Io.Timestamp = null;
            var spins: usize = 0;
            var fatal = false;

            // Fill the buffer from the pty. For a saturated stream the
            // kernel queue momentarily runs dry while the writer
            // refills it in parallel, so we bridge those gaps with
            // spin retries and a short poll instead of delivering a
            // tiny batch.
            gather: while (total < buffer_capacity) {
                const n = posix.read(
                    fd,
                    buf[total..],
                ) catch |err| switch (err) {
                    error.WouldBlock => {
                        // Anything below the threshold is interactive.
                        if (total < bridge_threshold) break :gather;

                        // The stream is saturated, so we bridge the
                        // gap. First retry the read directly a bounded
                        // number of times, since the refill usually
                        // lands within microseconds.
                        if (spins < bridge_spin_max) {
                            spins += 1;
                            continue :gather;
                        }

                        // Still dry, so we want to sleep in poll for
                        // the next refill, within our latency budget.
                        const now = std.Io.Timestamp.now(global.io(), .awake);
                        if (bridge_start) |start| {
                            if (start.durationTo(now).toNanoseconds() >= gather_budget_ns)
                                break :gather;
                        } else bridge_start = now;

                        // Bridging a refill gap is only free while the
                        // parse stage is busy, since the wait hides
                        // behind parse time. Once the parser is idle,
                        // every microsecond we hold this batch is
                        // added straight to output latency, and for a
                        // request/response producer (a burst ending
                        // in a query, e.g. frame + cursor position
                        // report) the writer is blocked on a reply to
                        // data sitting in this buffer, so a poll here
                        // would always sleep its full timeout. Deliver
                        // now if the parser is idle, and otherwise arm
                        // the idle wake so it can interrupt our poll
                        // the moment that changes.
                        {
                            pipeline.mutex.lockUncancelable(global.io());
                            defer pipeline.mutex.unlock(global.io());
                            if (pipeline.count == 0) break :gather;
                            pipeline.bridging = true;
                        }

                        const r = posix.poll(
                            &pollfds,
                            bridge_poll_timeout_ms,
                        ) catch |poll_err| {
                            clearBridging(pipeline);
                            log.warn("bridge poll failed err={}", .{poll_err});
                            break :gather;
                        };
                        clearBridging(pipeline);

                        // Quiet for a full timeout means the burst
                        // ended.
                        if (r == 0) break :gather;

                        // On a quit signal we deliver what we have
                        // and stop.
                        if (pollfds[1].revents & posix.POLL.IN != 0) {
                            log.info("read thread got quit signal", .{});
                            fatal = true;
                            break :gather;
                        }

                        // The parse stage went idle: drain the wake
                        // and deliver what we have. The pty may have
                        // data as well, but the next batch can pick
                        // that up; an idle parser means delivery must
                        // not wait.
                        if (pollfds[2].revents & posix.POLL.IN != 0) {
                            var trash: [16]u8 = undefined;
                            while (true) {
                                const drained = posix.read(
                                    pipeline.idle_read_fd,
                                    &trash,
                                ) catch break;
                                if (drained < trash.len) break;
                            }
                            break :gather;
                        }

                        // HUP without IN means no more data is
                        // coming. Deliver and let the outer poll
                        // decide what to do.
                        if (pollfds[0].revents & posix.POLL.IN == 0)
                            break :gather;

                        continue :gather;
                    },

                    // The pty is closed. We're probably gracefully
                    // shutting down.
                    error.NotOpenForReading,
                    error.InputOutput,
                    => {
                        log.info("io gather exiting", .{});
                        fatal = true;
                        break :gather;
                    },

                    else => {
                        log.err("io gather error err={}", .{err});
                        unreachable;
                    },
                };

                // This happens on macOS instead of WouldBlock when the
                // child process dies. Deliver what we have and let the
                // outer poll detect HUP.
                if (n == 0) break :gather;

                total += n;

                // Each refill gap gets a fresh spin budget.
                spins = 0;
            }

            // Publish the batch (if any) to the parse stage and rotate
            // to the next buffer.
            if (total > 0) {
                pipeline.mutex.lockUncancelable(global.io());
                pipeline.lens[pipeline.head] = total;
                pipeline.head = (pipeline.head + 1) % buffer_count;
                pipeline.count += 1;
                pipeline.mutex.unlock(global.io());
                pipeline.batch_ready.signal(global.io());
            }

            if (fatal) return;

            // A full buffer means the stream is still hot, so go
            // claim the next buffer without an intervening poll.
            if (total == buffer_capacity) continue;

            // Wait for data. The idle fd is sliced off: the parse
            // stage only writes to it while we're bridging.
            _ = posix.poll(pollfds[0..2], -1) catch |err| {
                log.warn("poll failed on read thread, exiting early err={}", .{err});
                return;
            };

            // If our quit fd is set, we're done.
            if (pollfds[1].revents & posix.POLL.IN != 0) {
                log.info("read thread got quit signal", .{});
                return;
            }

            // If our pty fd is closed, then we're also done with our
            // read thread.
            if (pollfds[0].revents & posix.POLL.HUP != 0) {
                log.info("pty fd closed, read thread exiting", .{});
                return;
            }
        }
    }

    /// Clears the bridging flag armed before a bridge poll, closing
    /// the window in which the parse stage writes idle wakes.
    fn clearBridging(pipeline: *Pipeline) void {
        pipeline.mutex.lockUncancelable(global.io());
        defer pipeline.mutex.unlock(global.io());
        pipeline.bridging = false;
    }

    /// Sets the QoS class of the calling thread for the read pipeline
    /// (macOS only). Both pipeline threads feed content the user is
    /// actively watching, and at default QoS the scheduler may place
    /// them on efficiency cores with wakeup latencies that are large
    /// compared to the ~10us cadence of the pty producer/consumer
    /// dance. Measured on an M4 Max, this results in a 15% throughput
    /// difference (on the change, not 15% total).
    fn setQosClass() void {
        internal_os.macos.setQosClass(.user_initiated) catch |err| {
            log.warn("error setting QoS class err={}", .{err});
        };
    }

    /// Sets the fd to non-blocking mode. Returns false on failure.
    fn setNonblock(fd: posix.fd_t) bool {
        const flags = posix.system.fcntl(fd, posix.F.GETFL);
        if (flags == -1) {
            log.warn("read thread failed to get flags err=E{s}", .{@tagName(posix.errno(-1))});
            return false;
        }

        switch (posix.errno(posix.system.fcntl(
            fd,
            posix.F.SETFL,
            flags | @as(u32, @bitCast(posix.O{ .NONBLOCK = true })),
        ))) {
            .SUCCESS => {},
            else => |e| {
                log.warn("read thread failed to set flags err=E{s}", .{@tagName(e)});
                return false;
            },
        }
        return true;
    }

    fn threadMainWindows(
        fd: posix.fd_t,
        io: *termio.Termio,
        quit: posix.fd_t,
        adopted_client_process: ?windows.HANDLE,
        process_start: std.Io.Timestamp,
    ) void {
        // The pty reader's role, for the renderer-state mutex it takes in
        // processOutput (PLAN.md §2.7 RQ5).
        const role = thread_role.enter(.reader);
        defer role.exit();

        // Always close our end of the pipe when we exit. This reader stops
        // on `io.stopping` instead; only the POSIX reader polls the pipe.
        defer _ = windows.exp.kernel32.CloseHandle(quit);

        // Setup our crash metadata
        crash.sentry.thread_state = .{
            .type = .io,
            .surface = io.surface_mailbox.surface,
        };
        defer crash.sentry.thread_state = null;

        var buf: [WINDOWS_READ_BUF_SIZE]u8 = undefined;
        const trace = io.outputTraceEnabled();
        const output: WindowsOutput = .{ .io = io, .trace = trace };
        switch (readUntilStopped(fd, &buf, &io.stopping, trace, output)) {
            .stopped => log.info("read thread got quit signal", .{}),

            // Output EOF is authoritative for adopted sessions:
            // descendants may keep running after the root client.
            .eof => if (adopted_client_process) |process| {
                notifyAdoptedExit(io, process, process_start);
            },
        }
    }

    /// Hands the Windows reader's output to termio.
    const WindowsOutput = struct {
        io: *termio.Termio,
        trace: bool,

        fn output(self: WindowsOutput, data: []const u8, read_ns: u64) void {
            self.io.noteWindowsPtyRead(data.len, WINDOWS_READ_BUF_SIZE, read_ns);
            const process_started = traceInstant(self.trace);
            @call(process_output_modifier, termio.Termio.processOutput, .{ self.io, data });
            self.io.noteWindowsProcessOutput(traceElapsedNs(process_started));
            // Between chunks, with the renderer-state mutex released. Keep
            // the wait outside the processOutput timing sample.
            self.io.renderer_state.yieldToDemand(global.io());
        }
    };

    const ReadEnd = enum { stopped, eof };

    /// Read `fd` and hand each chunk to `sink.output(chunk, read_ns)` until
    /// `stop` is set, the output ends or a read fails.
    ///
    /// The read is a synchronous ReadFile that only output, EOF or a cancel
    /// ends. On a pseudo console noctty created, EOF does not come while we
    /// wait: this process holds the pipe's write end until the pty closes,
    /// after the reader is joined. A cancel reaches only a read that is
    /// already pending, so `stop` is checked before every read. A reader
    /// that was between reads when `cancelReadUntilExit` started then exits
    /// at the next check, and so does one that output keeps busy.
    fn readUntilStopped(
        fd: windows.HANDLE,
        buf: []u8,
        stop: *const std.atomic.Value(bool),
        trace: bool,
        sink: anytype,
    ) ReadEnd {
        while (!stop.load(.acquire)) {
            var n: windows.DWORD = 0;
            const read_started = traceInstant(trace);
            if (windows_ext.kernel32.ReadFile(fd, buf.ptr, @intCast(buf.len), &n, null) == windows.FALSE) {
                switch (windows_ext.kernel32.GetLastError()) {
                    // `cancelReadUntilExit`; `stop` decides.
                    .OPERATION_ABORTED => continue,
                    .BROKEN_PIPE => return .eof,
                    // A read can fail for other reasons, such as the kernel
                    // running short of memory. That ends this pane's output.
                    else => |err| {
                        log.err("io reader error err={}", .{err});
                        return .eof;
                    },
                }
            }
            if (n == 0) return .eof;
            sink.output(buf[0..n], traceElapsedNs(read_started));
        }
        return .stopped;
    }

    /// Cancel the Windows reader's read until its thread has exited. The
    /// reader's stop flag must already be set.
    ///
    /// One cancel is not enough: it finds nothing to cancel when the reader
    /// has just checked the flag but is not yet blocked in ReadFile, the
    /// read that follows then never ends, and the join hangs the IO thread
    /// and the UI thread joining it. Windows Terminal retries for the same
    /// reason (microsoft/terminal#14544).
    fn cancelReadUntilExit(fd: windows.HANDLE, reader: std.Thread) void {
        var warned = false;
        while (true) {
            if (windows_ext.kernel32.CancelIoEx(fd, null) == windows.FALSE) switch (windows_ext.kernel32.GetLastError()) {
                .NOT_FOUND => {},
                else => |err| if (!warned) {
                    warned = true;
                    log.warn("error interrupting read thread err={}", .{err});
                },
            };
            switch (windows_ext.kernel32.WaitForSingleObject(reader.getHandle(), cancel_retry_ms)) {
                windows_ext.WAIT_TIMEOUT => {},
                else => return,
            }
        }
    }

    const cancel_retry_ms = 10;

    fn notifyAdoptedExit(
        io: *termio.Termio,
        client_process: windows.HANDLE,
        process_start: std.Io.Timestamp,
    ) void {
        var exit_code: windows.DWORD = 0;
        if (windows_ext.kernel32.GetExitCodeProcess(client_process, &exit_code) == windows.FALSE) {
            log.warn("adopted client exit-code query failed err={}", .{windows_ext.kernel32.GetLastError()});
            exit_code = 1;
        } else if (exit_code == windows_ext.STILL_ACTIVE) {
            // EOF still ends the session. A root process that deliberately
            // closed its output before exiting has no final code to report.
            log.warn("adopted client still active after output EOF; reporting success", .{});
            exit_code = 0;
        }

        const runtime_ms: u64 = @intCast(@max(
            0,
            process_start.untilNow(global.io(), .awake).toMilliseconds(),
        ));
        _ = io.surface_mailbox.push(.{
            .child_exited = .{
                .exit_code = exit_code,
                .runtime_ms = runtime_ms,
            },
        }, .{ .forever_unless = &io.stopping });
    }
};

/// An anonymous pipe whose write end stays open, as a pseudo console's output
/// pipe does until the pty closes: a read on it ends only on output, a cancel,
/// or the write end closing.
const TestPipe = struct {
    read: windows.HANDLE,
    write: ?windows.HANDLE,

    fn init() !TestPipe {
        var read: windows.HANDLE = undefined;
        var write: windows.HANDLE = undefined;
        if (windows.exp.kernel32.CreatePipe(&read, &write, null, 0) == windows.FALSE) {
            return windows.unexpectedError(windows_ext.kernel32.GetLastError());
        }
        return .{ .read = read, .write = write };
    }

    fn put(self: *TestPipe, data: []const u8) !void {
        var written: windows.DWORD = 0;
        if (windows_ext.kernel32.WriteFile(self.write.?, data.ptr, @intCast(data.len), &written, null) == 0) {
            return windows.unexpectedError(windows_ext.kernel32.GetLastError());
        }
    }

    /// End any read in progress with EOF. Unblocks a test whose reader the
    /// code under test failed to stop.
    fn closeWrite(self: *TestPipe) void {
        if (self.write) |handle| _ = windows_ext.CloseHandle(handle);
        self.write = null;
    }

    fn deinit(self: *TestPipe) void {
        self.closeWrite();
        _ = windows_ext.CloseHandle(self.read);
    }
};

/// Runs `cancelReadUntilExit` and reports when it returned.
const TestStopper = struct {
    done: std.Io.Event = .unset,

    fn run(self: *TestStopper, fd: windows.HANDLE, reader: std.Thread) void {
        ReadThread.cancelReadUntilExit(fd, reader);
        self.done.set(std.testing.io);
    }
};

fn testWait(event: *std.Io.Event, ms: i64) !void {
    return event.waitTimeout(std.testing.io, .{ .duration = .{
        .raw = .fromMilliseconds(ms),
        .clock = .awake,
    } });
}

test "Windows pty reader busy with output when stopped exits at its next read" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;

    var pipe = try TestPipe.init();
    defer pipe.deinit();

    // Holds the reader in its first chunk, outside ReadFile, where the cancel
    // that used to be the only stop signal finds nothing to cancel.
    const Sink = struct {
        entered: std.Io.Event = .unset,
        release: std.Io.Event = .unset,
        chunks: std.atomic.Value(u32) = .init(0),

        fn output(self: *@This(), _: []const u8, _: u64) void {
            if (self.chunks.fetchAdd(1, .acq_rel) == 0) {
                self.entered.set(std.testing.io);
                self.release.waitUncancelable(std.testing.io);
            }
        }

        fn read(
            fd: windows.HANDLE,
            stop: *const std.atomic.Value(bool),
            sink: *@This(),
            end: *ReadThread.ReadEnd,
        ) void {
            var buf: [16]u8 = undefined;
            end.* = ReadThread.readUntilStopped(fd, &buf, stop, false, sink);
        }
    };

    var stop: std.atomic.Value(bool) = .init(false);
    var sink: Sink = .{};
    var end: ReadThread.ReadEnd = .eof;
    try pipe.put("first");
    const reader = try std.Thread.spawn(.{}, Sink.read, .{ pipe.read, &stop, &sink, &end });
    testWait(&sink.entered, 5000) catch {
        pipe.closeWrite();
        sink.release.set(std.testing.io);
        reader.join();
        return error.ReaderNeverRead;
    };

    // Stop while the reader is busy and more output is already waiting, as
    // from a descendant of the killed shell that keeps writing.
    try pipe.put("second");
    stop.store(true, .release);
    var stopper: TestStopper = .{};
    const stopping = try std.Thread.spawn(.{}, TestStopper.run, .{ &stopper, pipe.read, reader });
    try std.Io.sleep(std.testing.io, .fromMilliseconds(100), .awake);
    sink.release.set(std.testing.io);

    testWait(&stopper.done, 5000) catch {
        pipe.closeWrite();
        stopping.join();
        reader.join();
        return error.ReaderNotStopped;
    };
    stopping.join();
    reader.join();
    try std.testing.expectEqual(ReadThread.ReadEnd.stopped, end);
    try std.testing.expectEqual(@as(u32, 1), sink.chunks.load(.acquire));
}

test "Windows pty reader cancel is retried for a read that starts after the first cancel" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;

    var pipe = try TestPipe.init();
    defer pipe.deinit();

    // A reader that checked its stop flag just before it was set: it reaches
    // ReadFile only after the first cancel found no read to cancel. One
    // cancel left this read, and the joins behind it, blocked for good.
    const LateReader = struct {
        go: std.Io.Event = .unset,
        err: std.os.windows.Win32Error = .SUCCESS,

        fn run(self: *@This(), fd: windows.HANDLE) void {
            self.go.waitUncancelable(std.testing.io);
            var buf: [16]u8 = undefined;
            var n: windows.DWORD = 0;
            if (windows_ext.kernel32.ReadFile(fd, &buf, buf.len, &n, null) == windows.FALSE) {
                self.err = windows_ext.kernel32.GetLastError();
            }
        }
    };

    var late: LateReader = .{};
    const reader = try std.Thread.spawn(.{}, LateReader.run, .{ &late, pipe.read });
    var stopper: TestStopper = .{};
    const stopping = try std.Thread.spawn(.{}, TestStopper.run, .{ &stopper, pipe.read, reader });
    try std.Io.sleep(std.testing.io, .fromMilliseconds(100), .awake);
    late.go.set(std.testing.io);

    testWait(&stopper.done, 5000) catch {
        pipe.closeWrite();
        stopping.join();
        reader.join();
        return error.ReaderNotStopped;
    };
    stopping.join();
    reader.join();
    try std.testing.expectEqual(std.os.windows.Win32Error.OPERATION_ABORTED, late.err);
}

test "child exit report gives up on a full app mailbox once the surface is closing" {
    const alloc = std.testing.allocator;
    var rt_app: apprt.App = undefined;
    rt_app.ui_thread_id = 0;
    const AppMailbox = @TypeOf(@as(apprt.surface.Mailbox, undefined).app);
    const app_queue = try AppMailbox.Queue.create(alloc);
    defer app_queue.destroy(alloc);
    while (app_queue.push(std.testing.io, .{ .quit = {} }, .{ .instant = {} }) != 0) {}

    // The app thread set this before joining the IO thread, so it drains
    // nothing until that thread exits.
    var stopping: std.atomic.Value(bool) = .init(true);
    // `Mailbox.push` reads the surface's id; the stand-in has only that.
    const stand_in = try alloc.create(std.meta.Child(@FieldType(apprt.surface.Mailbox, "surface")));
    defer alloc.destroy(stand_in);
    stand_in.id = 1;
    var td: termio.Termio.ThreadData = .{
        .alloc = alloc,
        .loop = undefined,
        .renderer_state = undefined,
        .surface_mailbox = .{
            .surface = stand_in,
            .app = .{ .rt_app = &rt_app, .mailbox = app_queue },
        },
        .backend = .{ .exec = .{
            .start = .now(std.testing.io, .awake),
            .write_stream = undefined,
            .process = null,
            .read_thread = undefined,
            .read_thread_pipe = undefined,
            .read_thread_fd = undefined,
            .stopping = &stopping,
            .termios_timer = undefined,
            .write_pool = undefined,
        } },
        .mailbox = undefined,
    };

    const Exit = struct {
        done: std.Io.Event = .unset,

        fn run(self: *@This(), data: *termio.Termio.ThreadData) void {
            processExitCommon(data, 0);
            self.done.set(std.testing.io);
        }
    };
    var exit: Exit = .{};
    const thread = try std.Thread.spawn(.{}, Exit.run, .{ &exit, &td });
    testWait(&exit.done, 5000) catch {
        // Make room so the waiting report can finish, then fail.
        _ = app_queue.pop(std.testing.io);
        thread.join();
        return error.ChildExitReportWaitedOnClosingSurface;
    };
    thread.join();
    try std.testing.expect(td.backend.exec.exited);
}

test "handoff adopted execution reuses pipes without spawn job or terminate" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;

    const duplicate = struct {
        fn handle(source: windows.HANDLE) !windows.HANDLE {
            var result: windows.HANDLE = undefined;
            const current = std.os.windows.GetCurrentProcess();
            if (windows_ext.kernel32.DuplicateHandle(
                current,
                source,
                current,
                &result,
                0,
                windows_ext.FALSE,
                std.os.windows.DUPLICATE_SAME_ACCESS,
            ) == 0) return windows.unexpectedError(windows_ext.kernel32.GetLastError());
            return result;
        }
    }.handle;

    var signal_read: windows.HANDLE = undefined;
    var signal_write: windows.HANDLE = undefined;
    try std.testing.expect(windows.exp.kernel32.CreatePipe(&signal_read, &signal_write, null, 0) != windows.FALSE);
    defer _ = windows_ext.CloseHandle(signal_read);

    const current = std.os.windows.GetCurrentProcess();
    const server_process = try duplicate(current);
    const reference = try duplicate(current);
    const client_process = try duplicate(current);
    var session = ptypkg.AdoptedSession{
        .pty = try Pty.openAdopted(.{}, signal_write, server_process, reference),
        .client_process = client_process,
    };
    var session_owned = true;
    defer if (session_owned) {
        session.pty.deinit();
        _ = windows_ext.CloseHandle(session.client_process);
    };

    var env = EnvMap.init(std.testing.allocator);
    var env_owned = true;
    defer if (env_owned) env.deinit();
    var subprocess = try Subprocess.init(std.testing.allocator, .{
        .env = env,
        .resources_dir = null,
        .term = "xterm-256color",
        .rt_pre_exec_info = undefined,
        .rt_post_fork_info = undefined,
        .adopted_session = session,
    });
    session_owned = false;
    env_owned = false;
    defer subprocess.deinit();

    const fds = try subprocess.start(std.testing.allocator);
    try std.testing.expect(fds.read != windows.INVALID_HANDLE_VALUE);
    try std.testing.expect(fds.write != windows.INVALID_HANDLE_VALUE);
    try std.testing.expect(subprocess.process == null);
    try std.testing.expect(!subprocess.windows_job_object_plan.wantsJobObject());

    subprocess.stop();
    var byte: [1]u8 = undefined;
    var read: windows.DWORD = 0;
    try std.testing.expect(windows_ext.kernel32.ReadFile(signal_read, &byte, byte.len, &read, null) == windows.FALSE);
    try std.testing.expectEqual(std.os.windows.Win32Error.BROKEN_PIPE, windows_ext.kernel32.GetLastError());
    var exit_code: windows.DWORD = 0;
    try std.testing.expect(windows_ext.kernel32.GetExitCodeProcess(subprocess.adopted_client_process.?, &exit_code) != windows.FALSE);
    try std.testing.expectEqual(windows_ext.STILL_ACTIVE, exit_code);
    try std.testing.expectError(error.ResizeFailed, subprocess.resize(
        .{ .columns = 80, .rows = 24 },
        .{ .width = 640, .height = 480 },
    ));
}

test "Subprocess.init frees the env it takes when it fails" {
    const testing = std.testing;

    const Run = struct {
        fn initWithEnv(alloc: Allocator) !void {
            var env: EnvMap = .init(alloc);
            {
                errdefer env.deinit();
                try env.put("HOME", "C:\\Users\\noctty");
                try env.put("SHELL", "cmd.exe");
            }

            // The env is not freed here once init has it: the failing
            // allocator reports it as a leak unless init freed it. A direct
            // command skips profile discovery, and xterm-256color and no
            // resources dir skip the terminfo and WSL probes.
            var subprocess = try Subprocess.init(alloc, .{
                .command = .{ .direct = &.{"cmd.exe"} },
                .env = env,
                .resources_dir = null,
                .term = "xterm-256color",
                .rt_pre_exec_info = undefined,
                .rt_post_fork_info = undefined,
            });
            subprocess.deinit();
        }
    };

    // Fail each allocation in turn, while building the env and inside init,
    // as std.testing.checkAllAllocationFailures does. That function cannot
    // be used directly: init deliberately falls back to a basic shell when
    // building the command fails, so some runs succeed despite the failure.
    // Every run must still free all it allocated.
    const count = count: {
        var failing: testing.FailingAllocator = .init(testing.allocator, .{});
        try Run.initWithEnv(failing.allocator());
        break :count failing.alloc_index;
    };
    for (0..count) |fail_index| {
        var failing: testing.FailingAllocator = .init(testing.allocator, .{
            .fail_index = fail_index,
        });
        Run.initWithEnv(failing.allocator()) catch |err| switch (err) {
            error.OutOfMemory => {},
            else => return err,
        };
        try testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

/// Builds the argv array for the process we should exec for the
/// configured command. This isn't as straightforward as it seems since
/// we deal with shell-wrapping, macOS login shells, etc.
///
/// The passwdpkg comptime argument is expected to have a single function
/// `get(Allocator)` that returns a passwd entry. This is used by macOS
/// to determine the username and home directory for the login shell.
/// It is unused on other platforms.
///
/// Memory ownership:
///
/// The allocator should be an arena, since the returned value may or
/// may not be allocated and args may or may not be allocated (or copied).
/// Pointers in the return value may point to pointers in the command
/// struct.
const ExecCommand = struct {
    args: []const [:0]const u8,
    windows_cmd_shell: bool = false,
};

fn execCommand(
    alloc: Allocator,
    command: configpkg.Command,
    comptime passwdpkg: type,
) (Allocator.Error || error{SystemError})!ExecCommand {
    // If we're on macOS, we have to use `login(1)` to get all of
    // the proper environment variables set, a login shell, and proper
    // hushlogin behavior.
    if (comptime builtin.target.os.tag.isDarwin()) darwin: {
        const passwd = passwdpkg.get(alloc) catch |err| {
            log.warn("failed to read passwd, not using a login shell err={}", .{err});
            break :darwin;
        };

        const username = passwd.name orelse {
            log.warn("failed to get username, not using a login shell", .{});
            break :darwin;
        };

        const hush = if (passwd.home) |home| hush: {
            var dir = std.Io.Dir.openDirAbsolute(global.io(), home, .{}) catch |err| {
                log.warn(
                    "failed to open home dir, not checking for hushlogin err={}",
                    .{err},
                );
                break :hush false;
            };
            defer dir.close(global.io());

            break :hush if (dir.access(global.io(), ".hushlogin", .{})) true else |_| false;
        } else false;

        // If we made it this far we're going to start building
        // the actual command.
        var args: std.ArrayList([:0]const u8) = try .initCapacity(
            alloc,

            // This capacity is chosen based on what we'd need to
            // execute a shell command (very common). We can/will
            // grow if necessary for a longer command (uncommon).
            9,
        );
        defer args.deinit(alloc);

        // The reason for executing login this way is unclear. This
        // comment will attempt to explain but prepare for a truly
        // unhinged reality.
        //
        // The first major issue is that on macOS, a lot of users
        // put shell configurations in ~/.bash_profile instead of
        // ~/.bashrc (or equivalent for another shell). This file is only
        // loaded for a login shell so macOS users expect all their terminals
        // to be login shells. No other platform behaves this way and its
        // totally braindead but somehow the entire dev community on
        // macOS has cargo culted their way to this reality so we have to
        // do it...
        //
        // To get a login shell, you COULD just prepend argv0 with a `-`
        // but that doesn't fully work because `getlogin()` C API will
        // return the wrong value, SHELL won't be set, and various
        // other login behaviors that macOS users expect.
        //
        // The proper way is to use `login(1)`. But login(1) forces
        // the working directory to change to the home directory,
        // which we may not want. If we specify "-l" then we can avoid
        // this behavior but now the shell isn't a login shell.
        //
        // There is another issue: `login(1)` on macOS 14.3 and earlier
        // checked for ".hushlogin" in the working directory. This means
        // that if we specify "-l" then we won't get hushlogin honored
        // if its in the home directory (which is standard). To get
        // around this, we check for hushlogin ourselves and if present
        // specify the "-q" flag to login(1).
        //
        // So to get all the behaviors we want, we specify "-l" but
        // execute "bash" (which is built-in to macOS). We then use
        // the bash builtin "exec" to replace the process with a login
        // shell ("-l" on exec) with the command we really want.
        //
        // We use "bash" instead of other shells that ship with macOS
        // because as of macOS Sonoma, we found with a microbenchmark
        // that bash can `exec` into the desired command ~2x faster
        // than zsh.
        //
        // To figure out a lot of this logic I read the login.c
        // source code in the OSS distribution Apple provides for
        // macOS.
        //
        // Awesome.
        try args.append(alloc, "/usr/bin/login");
        if (hush) try args.append(alloc, "-q");
        try args.append(alloc, "-flp");
        try args.append(alloc, username);

        switch (command) {
            // Direct args can be passed directly to login, since
            // login uses execvp we don't need to worry about PATH
            // searching.
            .direct => |v| try args.appendSlice(alloc, v),

            .shell => |v| {
                // Use "exec" to replace the bash process with
                // our intended command so we don't have a parent
                // process hanging around.
                const cmd = try alloc.printSentinel(
                    "exec -l {s}",
                    .{v},
                    0,
                );

                // We execute bash with "--noprofile --norc" so that it doesn't
                // load startup files so that (1) our shell integration doesn't
                // break and (2) user configuration doesn't mess this process
                // up.
                try args.append(alloc, "/bin/bash");
                try args.append(alloc, "--noprofile");
                try args.append(alloc, "--norc");
                try args.append(alloc, "-c");
                try args.append(alloc, cmd);
            },
        }

        return .{ .args = try args.toOwnedSlice(alloc) };
    }

    return switch (command) {
        // We need to clone the command since there's no guarantee the config remains valid.
        .direct => .{ .args = (try command.clone(alloc)).direct },

        .shell => |v| shell: {
            var args: std.ArrayList([:0]const u8) = try .initCapacity(alloc, 4);
            defer args.deinit(alloc);

            if (comptime builtin.os.tag == .windows) {
                // We run our shell wrapped in `cmd.exe` so that we don't have
                // to parse the command line ourselves if it has arguments.

                // Note we don't free any of the memory below since it is
                // allocated in the arena.
                const windir = global.environ().getAlloc(
                    alloc,
                    "WINDIR",
                ) catch |err| {
                    log.warn("failed to get WINDIR, cannot run shell command err={}", .{err});
                    return error.SystemError;
                };
                const cmd = try std.fs.path.joinZ(alloc, &[_][]const u8{
                    windir,
                    "System32",
                    "cmd.exe",
                });

                try args.append(alloc, cmd);
                try args.append(alloc, "/C");
            } else {
                // We run our shell wrapped in `/bin/sh` so that we don't have
                // to parse the command line ourselves if it has arguments.
                // Additionally, some environments (NixOS, I found) use /bin/sh
                // to setup some environment variables that are important to
                // have set.
                try args.append(alloc, "/bin/sh");
                if ((comptime flatpak_support) and internal_os.isFlatpak()) {
                    try args.append(alloc, "-l");
                }
                try args.append(alloc, "-c");
            }

            try args.append(alloc, v);
            break :shell .{
                .args = try args.toOwnedSlice(alloc),
                .windows_cmd_shell = builtin.os.tag == .windows,
            };
        },
    };
}

/// Append a value to an environment variable such as PATH.
/// The returned value is always allocated so it must be freed.
fn appendEnv(
    alloc: Allocator,
    current: []const u8,
    value: []const u8,
) Allocator.Error![]u8 {
    // If there is no prior value, we return it as-is
    if (current.len == 0) return try alloc.dupe(u8, value);

    // Otherwise we must prefix.
    return try appendEnvAlways(alloc, current, value);
}

/// Always append value to environment, even when it is empty.
/// This is useful because some env vars (like MANPATH) want there
/// to be an empty prefix to preserve existing values.
///
/// The returned value is always allocated so it must be freed.
fn appendEnvAlways(
    alloc: Allocator,
    current: []const u8,
    value: []const u8,
) Allocator.Error![]u8 {
    return try alloc.print("{s}{c}{s}", .{
        current,
        std.fs.path.delimiter,
        value,
    });
}

/// Get information about the process(es) running within the backend. Returns
/// `null` if there was an error getting the information or the information is
/// not available on a particular platform.
pub fn getProcessInfo(self: *Exec, comptime info: ProcessInfo) ?ProcessInfo.Type(info) {
    return self.subprocess.getProcessInfo(info);
}

test "execCommand windows-cmd-shell-command-line builds raw trampoline" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;

    var arena = ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try execCommand(
        arena.allocator(),
        .{ .shell = "cmd.exe /c \"echo a && echo b\"" },
        internal_os.passwd,
    );

    try std.testing.expect(result.windows_cmd_shell);
    try std.testing.expectEqual(@as(usize, 3), result.args.len);
    try std.testing.expectEqualStrings("cmd.exe", std.fs.path.basename(result.args[0]));
    try std.testing.expectEqualStrings("/C", result.args[1]);
    try std.testing.expectEqualStrings("cmd.exe /c \"echo a && echo b\"", result.args[2]);
}

test "execCommand windows-direct-command-line keeps argv" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;

    var arena = ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try execCommand(
        arena.allocator(),
        .{ .direct = &.{
            "C:\\Program Files\\Noctty Tools\\probe.exe",
            "--message",
            "hello world",
        } },
        internal_os.passwd,
    );

    try std.testing.expect(!result.windows_cmd_shell);
    try std.testing.expectEqual(@as(usize, 3), result.args.len);
    try std.testing.expectEqualStrings("C:\\Program Files\\Noctty Tools\\probe.exe", result.args[0]);
    try std.testing.expectEqualStrings("--message", result.args[1]);
    try std.testing.expectEqualStrings("hello world", result.args[2]);
}

test "execCommand darwin: shell command" {
    if (comptime !builtin.target.os.tag.isDarwin()) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const result = try execCommand(alloc, .{ .shell = "foo bar baz" }, struct {
        fn get(_: Allocator) !PasswdEntry {
            return .{
                .name = "testuser",
            };
        }
    });

    try testing.expectEqual(8, result.args.len);
    try testing.expectEqualStrings(result.args[0], "/usr/bin/login");
    try testing.expectEqualStrings(result.args[1], "-flp");
    try testing.expectEqualStrings(result.args[2], "testuser");
    try testing.expectEqualStrings(result.args[3], "/bin/bash");
    try testing.expectEqualStrings(result.args[4], "--noprofile");
    try testing.expectEqualStrings(result.args[5], "--norc");
    try testing.expectEqualStrings(result.args[6], "-c");
    try testing.expectEqualStrings(result.args[7], "exec -l foo bar baz");
}

test "execCommand darwin: direct command" {
    if (comptime !builtin.target.os.tag.isDarwin()) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const result = try execCommand(alloc, .{ .direct = &.{
        "foo",
        "bar baz",
    } }, struct {
        fn get(_: Allocator) !PasswdEntry {
            return .{
                .name = "testuser",
            };
        }
    });

    try testing.expectEqual(5, result.args.len);
    try testing.expectEqualStrings(result.args[0], "/usr/bin/login");
    try testing.expectEqualStrings(result.args[1], "-flp");
    try testing.expectEqualStrings(result.args[2], "testuser");
    try testing.expectEqualStrings(result.args[3], "foo");
    try testing.expectEqualStrings(result.args[4], "bar baz");
}

test "execCommand: shell command, empty passwd" {
    if (comptime builtin.target.os.tag == .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const result = try execCommand(
        alloc,
        .{ .shell = "foo bar baz" },
        struct {
            fn get(_: Allocator) !PasswdEntry {
                // Empty passwd entry means we can't construct a macOS
                // login command and falls back to POSIX behavior.
                return .{};
            }
        },
    );

    try testing.expectEqual(3, result.args.len);
    try testing.expectEqualStrings(result.args[0], "/bin/sh");
    try testing.expectEqualStrings(result.args[1], "-c");
    try testing.expectEqualStrings(result.args[2], "foo bar baz");
}

test "execCommand: shell command, error passwd" {
    if (comptime builtin.target.os.tag == .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const result = try execCommand(
        alloc,
        .{ .shell = "foo bar baz" },
        struct {
            fn get(_: Allocator) !PasswdEntry {
                // Failed passwd entry means we can't construct a macOS
                // login command and falls back to POSIX behavior.
                return error.Fail;
            }
        },
    );

    try testing.expectEqual(3, result.args.len);
    try testing.expectEqualStrings(result.args[0], "/bin/sh");
    try testing.expectEqualStrings(result.args[1], "-c");
    try testing.expectEqualStrings(result.args[2], "foo bar baz");
}

test "execCommand: direct command, error passwd" {
    if (comptime builtin.target.os.tag == .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const result = try execCommand(alloc, .{
        .direct = &.{
            "foo",
            "bar baz",
        },
    }, struct {
        fn get(_: Allocator) !PasswdEntry {
            // Failed passwd entry means we can't construct a macOS
            // login command and falls back to POSIX behavior.
            return error.Fail;
        }
    });

    try testing.expectEqual(2, result.args.len);
    try testing.expectEqualStrings(result.args[0], "foo");
    try testing.expectEqualStrings(result.args[1], "bar baz");
}

test "execCommand: direct command, config freed" {
    if (comptime builtin.target.os.tag == .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var command_arena = ArenaAllocator.init(testing.allocator);
    const command_alloc = command_arena.allocator();
    const command = try (configpkg.Command{
        .direct = &.{
            "foo",
            "bar baz",
        },
    }).clone(command_alloc);

    const result = try execCommand(alloc, command, struct {
        fn get(_: Allocator) !PasswdEntry {
            // Failed passwd entry means we can't construct a macOS
            // login command and falls back to POSIX behavior.
            return error.Fail;
        }
    });

    command_arena.deinit();

    try testing.expectEqual(2, result.args.len);
    try testing.expectEqualStrings(result.args[0], "foo");
    try testing.expectEqualStrings(result.args[1], "bar baz");
}

test "addGhosttyBinToPath prepends on windows" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var env: EnvMap = .init(testing.allocator);
    defer env.deinit();

    try env.put("PATH", "C:\\Users\\amant\\scoop\\shims;C:\\Windows\\System32");

    try addGhosttyBinToPath(testing.allocator, &env, "C:\\Program Files\\noctty");

    try testing.expectEqualStrings("C:\\Program Files\\noctty", env.get("GHOSTTY_BIN_DIR").?);
    try testing.expectEqualStrings(
        "C:\\Program Files\\noctty;C:\\Users\\amant\\scoop\\shims;C:\\Windows\\System32",
        env.get("PATH").?,
    );
}

test "addGhosttyBinToPath avoids duplicate windows entry" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var env: EnvMap = .init(testing.allocator);
    defer env.deinit();

    try env.put("PATH", "C:\\Program Files\\Noctty;C:\\Windows\\System32");

    try addGhosttyBinToPath(testing.allocator, &env, "c:\\program files\\noctty");

    try testing.expectEqualStrings("c:\\program files\\noctty", env.get("GHOSTTY_BIN_DIR").?);
    try testing.expectEqualStrings(
        "C:\\Program Files\\Noctty;C:\\Windows\\System32",
        env.get("PATH").?,
    );
}

test "addGhosttyBinToPath prepends existing windows entry when not first" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var env: EnvMap = .init(testing.allocator);
    defer env.deinit();

    try env.put(
        "PATH",
        "C:\\Users\\amant\\scoop\\shims;C:\\Program Files\\Noctty;C:\\Windows\\System32",
    );

    try addGhosttyBinToPath(testing.allocator, &env, "c:\\program files\\noctty");

    try testing.expectEqualStrings("c:\\program files\\noctty", env.get("GHOSTTY_BIN_DIR").?);
    try testing.expectEqualStrings(
        "c:\\program files\\noctty;C:\\Users\\amant\\scoop\\shims;C:\\Program Files\\Noctty;C:\\Windows\\System32",
        env.get("PATH").?,
    );
}

test "putTermEnv on Windows exports TERM and no TERMINFO" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var env: EnvMap = .init(testing.allocator);
    defer env.deinit();
    try putTermEnv(&env, "xterm-ghostty", "C:\\noctty/share/terminfo");
    try testing.expectEqualStrings("xterm-ghostty", env.get("TERM").?);
    try testing.expectEqualStrings("truecolor", env.get("COLORTERM").?);
    try testing.expectEqual(null, env.get("TERMINFO"));
}

test "putTermEnv on Windows drops a TERMINFO an older noctty exported" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var env: EnvMap = .init(testing.allocator);
    defer env.deinit();

    for ([_][]const u8{
        "C:\\noctty/share/terminfo",
        "c:\\Noctty\\share\\terminfo",
        "C:/noctty/share/terminfo",
    }) |inherited| {
        try env.put("TERMINFO", inherited);
        try putTermEnv(&env, "xterm-256color", "C:\\noctty/share/terminfo");
        try testing.expectEqual(null, env.get("TERMINFO"));
    }

    // One the user set is theirs.
    try env.put("TERMINFO", "C:\\Users\\me\\terminfo");
    try putTermEnv(&env, "xterm-256color", "C:\\noctty/share/terminfo");
    try testing.expectEqualStrings("C:\\Users\\me\\terminfo", env.get("TERMINFO").?);
}

test "putWindowsTerm keeps TERM when the child's HOME has the entry" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try terminfo.compiled.encode(testing.allocator, terminfo.ghostty, &out.writer);
    try tmp.dir.createDirPath(std.testing.io, ".terminfo/78");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".terminfo/78/xterm-ghostty", .data = out.written() });
    const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", testing.allocator);
    defer testing.allocator.free(home);

    var env: EnvMap = .init(testing.allocator);
    defer env.deinit();
    try env.put("HOME", home);
    try env.put("TERM", "xterm-ghostty");
    try putWindowsTerm(testing.allocator, &env, "xterm-ghostty");
    try testing.expectEqualStrings("xterm-ghostty", env.get("TERM").?);

    // The same HOME without the entry, as in portable mode.
    try tmp.dir.deleteTree(std.testing.io, ".terminfo");
    try putWindowsTerm(testing.allocator, &env, "xterm-ghostty");
    try testing.expectEqualStrings("xterm-256color", env.get("TERM").?);
}

test "putWindowsTerm falls back without a usable HOME and leaves other TERMs alone" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var env: EnvMap = .init(testing.allocator);
    defer env.deinit();

    try env.put("HOME", "/c/Users/me");
    try env.put("TERM", "ghostty");
    try putWindowsTerm(testing.allocator, &env, "ghostty");
    try testing.expectEqualStrings("xterm-256color", env.get("TERM").?);

    // A TERM that is not ours is the user's choice; we have no entry to check.
    try env.put("TERM", "xterm-kitty");
    try putWindowsTerm(testing.allocator, &env, "xterm-kitty");
    try testing.expectEqualStrings("xterm-kitty", env.get("TERM").?);
}

test "inject-pwd controls only the automatic PWD in the child environment" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(cwd);

    const Case = struct {
        text: []const u8,
        inherited: ?[]const u8 = null,
        expected: ?[]const u8,
    };
    for ([_]Case{
        .{ .text = "", .expected = cwd },
        .{ .text = "inject-pwd = false", .expected = null },
        .{ .text = "inject-pwd = false", .inherited = "parent", .expected = "parent" },
        .{ .text = "inject-pwd = false\nenv = PWD=custom", .expected = "custom" },
    }) |case| {
        var config = try configpkg.Config.default(testing.allocator);
        defer config.deinit();
        var reader = std.Io.Reader.fixed(case.text);
        try config.loadReader(testing.allocator, &reader, "C:\\test\\config");
        try testing.expect(config._diagnostics.empty());

        var env = EnvMap.init(testing.allocator);
        if (case.inherited) |value| try env.put("PWD", value);
        var subprocess = try Subprocess.init(testing.allocator, .{
            .command = .{ .direct = &.{ "cmd.exe", "/D" } },
            .env = env,
            .env_override = config.env,
            .inject_pwd = config.@"inject-pwd",
            .working_directory = cwd,
            .resources_dir = null,
            .term = "xterm-256color",
            .rt_pre_exec_info = undefined,
            .rt_post_fork_info = undefined,
        });
        defer subprocess.deinit();
        try testing.expect(std.mem.eql(u8, cwd, subprocess.cwd orelse return error.MissingCwd));
        const actual = subprocess.env.?.get("PWD");
        if (case.expected) |expected| {
            try testing.expect(std.mem.eql(u8, expected, actual orelse return error.MissingPwd));
        } else try testing.expect(actual == null);
    }
}

test "PKG48 final launch form scopes the cwd search guard after environment overrides" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const commands = [_]configpkg.Command{
        .{ .shell = "pkg48probe arg || echo fallback" },
        .{ .direct = &.{ "C:\\pkg48\\probe.exe", "arg" } },
    };
    for (commands) |command| {
        const env = EnvMap.init(testing.allocator);
        var overrides: configpkg.RepeatableStringMap = .{};
        try overrides.parseCLI(alloc, "PATH=C:\\Tools!;%literal%");
        var subprocess = try Subprocess.init(testing.allocator, .{
            .command = command,
            .env = env,
            .env_override = overrides,
            .resources_dir = null,
            .utf8_console = .never,
            .term = "xterm-256color",
            .rt_pre_exec_info = undefined,
            .rt_post_fork_info = undefined,
        });
        defer subprocess.deinit();
        try testing.expectEqual(command == .shell, subprocess.windows_cmd_shell);
        if (command == .shell) {
            try testing.expectEqualStrings("1", subprocess.env.?.get("NoDefaultCurrentDirectoryInExePath").?);
            try testing.expectEqualStrings(command.shell, subprocess.args[subprocess.args.len - 1]);
        } else try testing.expect(subprocess.env.?.get("NoDefaultCurrentDirectoryInExePath") == null);
        try testing.expectEqualStrings("C:\\Tools!;%literal%", subprocess.env.?.get("PATH").?);
    }
}

test "Subprocess keeps a user profile's command line only for the argv it describes" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const line = "cmd.exe /k \"\"C:\\Tools Dir\\init.cmd\" \"some arg\"\" & echo \"a&b\"";
    const argv = try windows_shell.splitWindowsCommandLine(alloc, line);
    const Case = struct { command: configpkg.Command, kept: bool };
    for ([_]Case{
        // The profile's own argv: CreateProcess gets the line as written.
        .{ .command = .{ .direct = argv }, .kept = true },
        // `initial-command` (or anything else) runs another argv.
        .{ .command = .{ .direct = &.{ "cmd.exe", "/k", "other" } }, .kept = false },
        // A shell-form command runs through the cmd /C trampoline.
        .{ .command = .{ .shell = "cmd.exe /k echo x" }, .kept = false },
    }) |case| {
        var subprocess = try Subprocess.init(testing.allocator, .{
            .command = case.command,
            .command_line = line,
            .env = EnvMap.init(testing.allocator),
            .resources_dir = null,
            .utf8_console = .never,
            .term = "xterm-256color",
            .rt_pre_exec_info = undefined,
            .rt_post_fork_info = undefined,
        });
        defer subprocess.deinit();
        if (case.kept) {
            try testing.expectEqualStrings(line, subprocess.command_line.?);
        } else {
            try testing.expect(subprocess.command_line == null);
        }
    }
}

test "a WSL launch lists the terminal's identity in WSLENV" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const wsl_command: configpkg.Command = .{ .direct = &.{
        "C:\\Windows\\System32\\wsl.exe", "-d", "Ubuntu",
    } };

    // The WSLENV the configuration sets wins over the inherited one and is
    // extended, not replaced; TERM waits for the distribution's answer.
    {
        var env = EnvMap.init(testing.allocator);
        try env.put("WSLENV", "inherited/p");
        var overrides: configpkg.RepeatableStringMap = .{};
        try overrides.parseCLI(arena.allocator(), "WSLENV=GOPATH/l");
        try overrides.parseCLI(arena.allocator(), "PATH=C:\\ext02-child-path");
        try overrides.parseCLI(arena.allocator(), "PATHEXT=.EXE;.CMD");
        var subprocess = try Subprocess.init(testing.allocator, .{
            .command = wsl_command,
            .env = env,
            .env_override = overrides,
            .resources_dir = null,
            .term = "xterm-ghostty",
            .rt_pre_exec_info = undefined,
            .rt_post_fork_info = undefined,
        });
        defer subprocess.deinit();
        try testing.expectEqualStrings(
            "GOPATH/l:COLORTERM/u:TERM_PROGRAM/u:TERM_PROGRAM_VERSION/u",
            subprocess.env.?.get("WSLENV").?,
        );
        try testing.expectEqualStrings("xterm-ghostty", subprocess.wsl_probe.?.term);
        try testing.expectEqualStrings("C:\\ext02-child-path", subprocess.env.?.get("PATH").?);
        try testing.expectEqualStrings(".EXE;.CMD", subprocess.env.?.get("PATHEXT").?);
    }

    // A TERM the configuration sets is the user's: listed, never probed.
    {
        const env = EnvMap.init(testing.allocator);
        var overrides: configpkg.RepeatableStringMap = .{};
        try overrides.parseCLI(arena.allocator(), "TERM=xterm-kitty");
        var subprocess = try Subprocess.init(testing.allocator, .{
            .command = wsl_command,
            .env = env,
            .env_override = overrides,
            .resources_dir = null,
            .term = "xterm-256color",
            .rt_pre_exec_info = undefined,
            .rt_post_fork_info = undefined,
        });
        defer subprocess.deinit();
        try testing.expectEqualStrings(
            "COLORTERM/u:TERM_PROGRAM/u:TERM_PROGRAM_VERSION/u:TERM/u",
            subprocess.env.?.get("WSLENV").?,
        );
        try testing.expectEqual(null, subprocess.wsl_probe);
    }

    // `command = wsl.exe -d Ubuntu`, which runs through `cmd.exe /C`, is one.
    {
        const env = EnvMap.init(testing.allocator);
        var subprocess = try Subprocess.init(testing.allocator, .{
            .command = .{ .shell = "wsl.exe -d Ubuntu" },
            .env = env,
            .resources_dir = null,
            .term = "xterm-ghostty",
            .rt_pre_exec_info = undefined,
            .rt_post_fork_info = undefined,
        });
        defer subprocess.deinit();
        try testing.expectEqualStrings(
            "COLORTERM/u:TERM_PROGRAM/u:TERM_PROGRAM_VERSION/u",
            subprocess.env.?.get("WSLENV").?,
        );
        if (wsl_env.cmdAutoRunAbsent()) {
            const probe = subprocess.wsl_probe.?;
            try testing.expectEqual(@as(usize, 3), probe.argv.len);
            try testing.expectEqualStrings("Ubuntu", probe.argv[2]);
        } else {
            try testing.expectEqual(null, subprocess.wsl_probe);
        }
    }

    // WSL's bash.exe launcher passes WSLENV as wsl.exe does, so its pane
    // gets the identity too. It names no distribution, so nothing asks one
    // for TERM: that stays wsl.exe's unless the configuration sets it.
    {
        const system_root = try std.testing.environ.getAlloc(arena.allocator(), "SystemRoot");
        const bash = try std.fs.path.joinZ(arena.allocator(), &.{ system_root, "System32", "bash.exe" });
        var overrides: configpkg.RepeatableStringMap = .{};
        try overrides.parseCLI(arena.allocator(), "WSLENV=GOPATH/l");
        var subprocess = try Subprocess.init(testing.allocator, .{
            .command = .{ .direct = &.{bash} },
            .env = EnvMap.init(testing.allocator),
            .env_override = overrides,
            .resources_dir = null,
            .term = "xterm-ghostty",
            .rt_pre_exec_info = undefined,
            .rt_post_fork_info = undefined,
        });
        defer subprocess.deinit();
        try testing.expect(subprocess.wsl_launch);
        try testing.expectEqualStrings(
            "GOPATH/l:COLORTERM/u:TERM_PROGRAM/u:TERM_PROGRAM_VERSION/u",
            subprocess.env.?.get("WSLENV").?,
        );
        try testing.expectEqual(null, subprocess.wsl_probe);

        // A TERM the configuration sets is listed, as for wsl.exe.
        var term_set: configpkg.RepeatableStringMap = .{};
        try term_set.parseCLI(arena.allocator(), "TERM=xterm-kitty");
        var with_term = try Subprocess.init(testing.allocator, .{
            .command = .{ .direct = &.{bash} },
            .env = EnvMap.init(testing.allocator),
            .env_override = term_set,
            .resources_dir = null,
            .term = "xterm-ghostty",
            .rt_pre_exec_info = undefined,
            .rt_post_fork_info = undefined,
        });
        defer with_term.deinit();
        try testing.expectEqualStrings(
            "COLORTERM/u:TERM_PROGRAM/u:TERM_PROGRAM_VERSION/u:TERM/u",
            with_term.env.?.get("WSLENV").?,
        );
        try testing.expectEqualStrings("xterm-kitty", with_term.env.?.get("TERM").?);
        try testing.expectEqual(null, with_term.wsl_probe);
    }

    // Another program is not a WSL launch.
    {
        const env = EnvMap.init(testing.allocator);
        var subprocess = try Subprocess.init(testing.allocator, .{
            .command = .{ .direct = &.{"C:\\Windows\\System32\\cmd.exe"} },
            .env = env,
            .resources_dir = null,
            .term = "xterm-256color",
            .rt_pre_exec_info = undefined,
            .rt_post_fork_info = undefined,
        });
        defer subprocess.deinit();
        try testing.expectEqual(null, subprocess.env.?.get("WSLENV"));
        try testing.expectEqual(null, subprocess.wsl_probe);
    }

    // One distribution's answer must not become TERM for another command
    // in the same cmd.exe environment. Identity names can still be listed.
    for ([_][:0]const u8{
        "wsl.exe -d Ubuntu -e true & wsl.exe -d kali-linux",
        "wsl.exe -d %DISTRO%",
    }) |line| {
        var subprocess = try Subprocess.init(testing.allocator, .{
            .command = .{ .shell = line },
            .env = EnvMap.init(testing.allocator),
            .resources_dir = null,
            .term = "xterm-ghostty",
            .rt_pre_exec_info = undefined,
            .rt_post_fork_info = undefined,
        });
        defer subprocess.deinit();
        try testing.expectEqual(null, subprocess.wsl_probe);
        try testing.expectEqualStrings(
            "COLORTERM/u:TERM_PROGRAM/u:TERM_PROGRAM_VERSION/u",
            subprocess.env.?.get("WSLENV").?,
        );
    }
}

test "a pane knows it runs WSL from its launch command, probe or not" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    // A TERM set through `env` is never probed, but the pane is still WSL.
    var term_set: configpkg.RepeatableStringMap = .{};
    try term_set.parseCLI(arena.allocator(), "TERM=xterm-kitty");

    for ([_]struct { command: configpkg.Command, env: configpkg.RepeatableStringMap = .{}, wsl: bool }{
        .{ .command = .{ .direct = &.{ "C:\\Windows\\System32\\wsl.exe", "-d", "Ubuntu" } }, .wsl = true },
        .{ .command = .{ .direct = &.{"wsl"} }, .wsl = true },
        .{ .command = .{ .direct = &.{"wsl.exe"} }, .env = term_set, .wsl = true },
        .{ .command = .{ .shell = "wsl.exe -d Ubuntu" }, .wsl = true },
        .{ .command = .{ .direct = &.{"C:\\Windows\\System32\\cmd.exe"} }, .wsl = false },
        .{ .command = .{ .direct = &.{ "C:\\msys64\\usr\\bin\\fish.exe", "-l" } }, .wsl = false },
        .{ .command = .{ .shell = "C:\\msys64\\usr\\bin\\fish.exe -l" }, .wsl = false },
        .{ .command = .{ .direct = &.{"C:\\Program Files\\Git\\bin\\bash.exe"} }, .wsl = false },
    }) |case| {
        var exec = try Exec.init(testing.allocator, .{
            .command = case.command,
            .env = EnvMap.init(testing.allocator),
            .env_override = case.env,
            .resources_dir = null,
            .term = "xterm-ghostty",
            .rt_pre_exec_info = undefined,
            .rt_post_fork_info = undefined,
        });
        defer exec.deinit();
        try testing.expectEqual(case.wsl, exec.launchesWsl());
    }
}

test "a WSL pane starts with the directory its shell starts in, or none" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    const own: configpkg.Command = .{ .direct = &.{ "wsl.exe", "-d", "Ubuntu", "--cd", "/srv" } };
    const plain: configpkg.Command = .{ .direct = &.{ "wsl.exe", "-d", "Ubuntu" } };

    const Want = union(enum) { none, launch_folder, dir: []const u8 };
    for ([_]struct {
        command: configpkg.Command,
        dir: ?[]const u8 = null,
        home: bool = false,
        inject_pwd: bool = true,
        want: Want,
    }{
        // The Linux home, or the directory the line names.
        .{ .command = plain, .home = true, .want = .none },
        .{ .command = own, .home = true, .want = .none },
        .{ .command = own, .want = .none },
        // A directory the pane was given, `PWD` injected or not.
        .{ .command = own, .dir = "C:\\src", .want = .{ .dir = "C:\\src" } },
        .{ .command = plain, .dir = "/srv/app", .want = .{ .dir = "/srv/app" } },
        .{ .command = plain, .dir = "/srv/app", .inject_pwd = false, .want = .{ .dir = "/srv/app" } },
        // Nothing moves these out of the folder they are launched from.
        .{ .command = plain, .want = .launch_folder },
        .{ .command = .{ .direct = &.{"cmd.exe"} }, .home = true, .want = .launch_folder },
    }) |case| {
        var subprocess = try Subprocess.init(testing.allocator, .{
            .command = case.command,
            .env = EnvMap.init(testing.allocator),
            .working_directory = case.dir,
            .working_directory_home = case.home,
            .inject_pwd = case.inject_pwd,
            .resources_dir = null,
            .term = "xterm-256color",
            .rt_pre_exec_info = undefined,
            .rt_post_fork_info = undefined,
        });
        defer subprocess.deinit();
        const folder = subprocess.cwd orelse return error.MissingCwd;
        const want: ?[]const u8 = switch (case.want) {
            .none => null,
            .launch_folder => folder,
            .dir => |dir| dir,
        };
        if (want) |dir| {
            try testing.expectEqualStrings(dir, subprocess.initial_pwd orelse return error.MissingPwd);
        } else try testing.expect(subprocess.initial_pwd == null);
    }
}

test "a pane that starts WSL's bash.exe launcher runs WSL (#520 review)" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // A bare `bash` is the first one on the child's PATH, as for shell
    // integration: WSL's alias lives in a WindowsApps folder, Git's does not.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "WindowsApps");
    try tmp.dir.createDirPath(std.testing.io, "Git\\bin");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "WindowsApps\\bash.exe", .data = "" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "Git\\bin\\bash.exe", .data = "" });
    const apps = try tmp.dir.realPathFileAlloc(std.testing.io, "WindowsApps", a);
    const git = try tmp.dir.realPathFileAlloc(std.testing.io, "Git\\bin", a);

    const system_root = try std.testing.environ.getAlloc(a, "SystemRoot");
    const system_bash = try std.fs.path.joinZ(a, &.{ system_root, "System32", "bash.exe" });
    const system_argv = [_][:0]const u8{system_bash};
    const alias_argv = [_][:0]const u8{"C:\\Users\\me\\AppData\\Local\\Microsoft\\WindowsApps\\bash.exe"};
    const system_line = try std.fmt.allocPrintSentinel(a, "\"{s}\" -l", .{system_bash}, 0);

    for ([_]struct { command: configpkg.Command, path: ?[]const u8 = null, wsl: bool }{
        .{ .command = .{ .direct = &system_argv }, .wsl = true },
        .{ .command = .{ .shell = system_line }, .wsl = true },
        .{ .command = .{ .direct = &alias_argv }, .wsl = true },
        .{ .command = .{ .direct = &.{"bash"} }, .path = apps, .wsl = true },
        .{ .command = .{ .direct = &.{"bash.exe"} }, .path = apps, .wsl = true },
        .{ .command = .{ .shell = "bash -l" }, .path = apps, .wsl = true },
        .{ .command = .{ .direct = &.{"bash"} }, .path = git, .wsl = false },
        .{ .command = .{ .shell = "bash -l" }, .path = git, .wsl = false },
        .{ .command = .{ .direct = &.{"bash"} }, .wsl = false },
        // Not recognized, as docs/windows.md says: WSL started by another
        // program, and a distribution's own launcher.
        .{ .command = .{ .shell = "cmd /c wsl" }, .wsl = false },
        .{ .command = .{ .direct = &.{"C:\\Users\\me\\AppData\\Local\\Microsoft\\WindowsApps\\ubuntu.exe"} }, .wsl = false },
    }, 0..) |case, index| {
        var env = EnvMap.init(testing.allocator);
        if (case.path) |path| try env.put("PATH", path);
        var exec = try Exec.init(testing.allocator, .{
            .command = case.command,
            .env = env,
            .resources_dir = null,
            .term = "xterm-ghostty",
            .rt_pre_exec_info = undefined,
            .rt_post_fork_info = undefined,
        });
        defer exec.deinit();
        testing.expectEqual(case.wsl, exec.launchesWsl()) catch |err| {
            std.debug.print("case {d}\n", .{index});
            return err;
        };
        // And it lists the terminal's identity for WSL exactly then.
        testing.expectEqual(case.wsl, exec.subprocess.env.?.get("WSLENV") != null) catch |err| {
            std.debug.print("case {d} WSLENV\n", .{index});
            return err;
        };
    }
}

test "wsl-drop-paste: Exec records explicit WSL distribution from direct and shell launches" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const system_root = try std.testing.environ.getAlloc(a, "SystemRoot");
    const system_bash = try std.fs.path.joinZ(a, &.{ system_root, "System32", "bash.exe" });
    const system_bash_argv = [_][:0]const u8{system_bash};

    const cases = [_]struct {
        command: configpkg.Command,
        wsl: bool,
        distro: ?[]const u8,
    }{
        .{ .command = .{ .direct = &.{ "C:\\Windows\\System32\\wsl.exe", "-d", "Ubuntu" } }, .wsl = true, .distro = "Ubuntu" },
        .{ .command = .{ .direct = &.{ "wsl.exe", "--distribution", "Debian", "--cd", "~" } }, .wsl = true, .distro = "Debian" },
        .{ .command = .{ .shell = "wsl.exe -d \"My Distro\"" }, .wsl = true, .distro = "My Distro" },
        .{ .command = .{ .direct = &.{"wsl.exe"} }, .wsl = true, .distro = null },
        .{ .command = .{ .shell = "wsl.exe -d %DISTRO%" }, .wsl = true, .distro = null },
        .{ .command = .{ .shell = "wsl.exe -d Ubuntu & wsl.exe -d Debian" }, .wsl = true, .distro = null },
        .{ .command = .{ .direct = &system_bash_argv }, .wsl = true, .distro = null },
        .{ .command = .{ .direct = &.{"C:\\Windows\\System32\\cmd.exe"} }, .wsl = false, .distro = null },
        .{ .command = .{ .direct = &.{"C:\\Program Files\\Git\\bin\\bash.exe"} }, .wsl = false, .distro = null },
    };

    for (cases) |case| {
        var exec = try Exec.init(testing.allocator, .{
            .command = case.command,
            .env = EnvMap.init(testing.allocator),
            .resources_dir = null,
            .term = "xterm-ghostty",
            .rt_pre_exec_info = undefined,
            .rt_post_fork_info = undefined,
        });
        defer exec.deinit();
        try testing.expectEqual(case.wsl, exec.launchesWsl());
        if (case.distro) |want| {
            try testing.expectEqualStrings(want, exec.wslDistro() orelse return error.TestUnexpectedResult);
        } else {
            try testing.expectEqual(@as(?[]const u8, null), exec.wslDistro());
        }
    }
}

test "samePath" {
    const testing = std.testing;
    try testing.expect(samePath("C:\\noctty/share/terminfo", "c:/NOCTTY\\share\\terminfo"));
    try testing.expect(!samePath("C:\\noctty/share/terminfo", "C:\\noctty/share/terminfo2"));
    try testing.expect(!samePath("C:\\noctty/share/terminfo", "C:\\noctty-share/terminfo"));
}

test "Windows PTY read batches amortize high-volume output" {
    try std.testing.expectEqual(@as(usize, 64 * 1024), WINDOWS_READ_BUF_SIZE);
}

test "Windows pty writes stay whole and in order when large writes overlap" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    const alloc = testing.allocator;
    const k32 = windows_ext.kernel32;

    // The same shape as the ConPTY input pipe in `pty.zig`: an overlapped,
    // outbound server end with 4 KiB of buffering that xev writes to, and
    // a synchronous client end, which stands in for OpenConsole.
    var name_buf: [128]u8 = undefined;
    const name = try std.fmt.bufPrint(
        &name_buf,
        "\\\\.\\pipe\\LOCAL\\noctty-exec-write-order-{d}-{d}",
        .{ windows.GetCurrentProcessId(), std.Io.Timestamp.now(std.testing.io, .real).toNanoseconds() },
    );
    var name_w_buf: [128]u16 = undefined;
    const name_w_len = try std.unicode.utf8ToUtf16Le(&name_w_buf, name);
    name_w_buf[name_w_len] = 0;
    const name_w = name_w_buf[0..name_w_len :0];

    const server = windows.exp.kernel32.CreateNamedPipeW(
        name_w.ptr,
        windows.PIPE_ACCESS_OUTBOUND |
            windows.FILE_FLAG_FIRST_PIPE_INSTANCE |
            windows.FILE_FLAG_OVERLAPPED,
        windows.PIPE_TYPE_BYTE,
        1,
        4096,
        4096,
        0,
        null,
    );
    if (server == windows.INVALID_HANDLE_VALUE) {
        return windows.unexpectedError(k32.GetLastError());
    }
    defer _ = windows_ext.CloseHandle(server);

    const client = windows.exp.kernel32.CreateFileW(
        name_w.ptr,
        windows.GENERIC_READ,
        0,
        null,
        windows.OPEN_EXISTING,
        windows.FILE_ATTRIBUTE_NORMAL,
        null,
    );
    if (client == windows.INVALID_HANDLE_VALUE) {
        return windows.unexpectedError(k32.GetLastError());
    }
    defer _ = windows_ext.CloseHandle(client);

    var loop = try xev.Loop.init(.{});
    defer loop.deinit();

    // `queueWrite` only touches the loop and the exec write state.
    var td: termio.Termio.ThreadData = .{
        .alloc = alloc,
        .loop = &loop,
        .renderer_state = undefined,
        .surface_mailbox = undefined,
        .backend = .{ .exec = .{
            .start = undefined,
            .write_stream = xev.Stream.initFd(server),
            .process = null,
            .read_thread = undefined,
            .read_thread_pipe = undefined,
            .read_thread_fd = undefined,
            .stopping = undefined,
            .termios_timer = undefined,
            .write_pool = .empty,
        } },
        .mailbox = undefined,
    };
    defer td.backend.exec.write_pool.deinit(alloc);

    // Two large writes of distinct bytes, each far more chunks than the
    // old 32-slot preallocation.
    const chunks = 40;
    const big_a = try alloc.alloc(u8, chunks * WRITE_BUF_SIZE);
    defer alloc.free(big_a);
    const big_b = try alloc.alloc(u8, chunks * WRITE_BUF_SIZE);
    defer alloc.free(big_b);
    var prng = std.Random.DefaultPrng.init(261);
    prng.random().bytes(big_a);
    prng.random().bytes(big_b);

    const small = "abcde";
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(alloc);
    try expected.appendSlice(alloc, small);
    try expected.appendSlice(alloc, big_a);
    try expected.appendSlice(alloc, big_b);

    const received = try alloc.alloc(u8, expected.items.len);
    defer alloc.free(received);

    // Reads the client end while running the loop. xev's `.no_wait`
    // never polls the completion port, and `.once` blocks until something
    // completes, so every wait is bounded by a short timer: a write that
    // was dropped from the queue then fails the test instead of hanging it.
    const Reader = struct {
        loop: *xev.Loop,
        pipe: windows.HANDLE,
        out: []u8,
        len: usize = 0,
        timer: xev.Timer,
        timer_c: xev.Completion = .{},
        timer_armed: bool = false,

        fn timerFired(
            self_: ?*@This(),
            _: *xev.Loop,
            _: *xev.Completion,
            r: xev.Timer.RunError!void,
        ) xev.CallbackAction {
            _ = r catch {};
            self_.?.timer_armed = false;
            return .disarm;
        }

        fn waitOnce(self: *@This()) !void {
            if (!self.timer_armed) {
                self.timer_armed = true;
                self.timer.run(self.loop, &self.timer_c, 5, @This(), self, timerFired);
            }
            try self.loop.run(.once);
        }

        /// Read until `target` bytes have arrived in total.
        fn readTo(self: *@This(), target: usize) !void {
            var idle: usize = 0;
            while (self.len < target) {
                var available: windows.DWORD = 0;
                if (windows.exp.kernel32.PeekNamedPipe(self.pipe, null, 0, null, &available, null) == windows.FALSE) {
                    return windows.unexpectedError(k32.GetLastError());
                }
                if (available > 0) {
                    idle = 0;
                    const want: windows.DWORD = @intCast(@min(available, target - self.len));
                    var got: windows.DWORD = 0;
                    if (k32.ReadFile(self.pipe, self.out[self.len..].ptr, want, &got, null) == windows.FALSE) {
                        return windows.unexpectedError(k32.GetLastError());
                    }
                    self.len += got;
                    continue;
                }

                // The pipe is empty, so any write in flight can complete.
                idle += 1;
                if (idle > 200) return error.PtyWriteStalled;
                try self.waitOnce();
            }
        }

        /// Let the wait timer expire so the loop can be torn down.
        fn settle(self: *@This()) !void {
            while (self.timer_armed) try self.loop.run(.once);
        }
    };

    var reader: Reader = .{
        .loop = &loop,
        .pipe = client,
        .out = received,
        .timer = try xev.Timer.init(),
    };
    defer reader.timer.deinit();

    // Keystroke-sized writes first, each drained, so the next large
    // write does not start at the front of the write pool.
    for (small) |ch| {
        try queueWrite(undefined, alloc, &td, &.{ch}, false);
        try reader.readTo(reader.len + 1);
    }

    // A large write that is only partly drained when the next large write
    // is queued behind it: the shape of a paste or OSC 52 reply that is
    // still flushing when more input is queued.
    try queueWrite(undefined, alloc, &td, big_a, false);
    try reader.readTo(small.len + 3 * WRITE_BUF_SIZE);
    try queueWrite(undefined, alloc, &td, big_b, false);
    try reader.readTo(expected.items.len);
    try reader.settle();

    try testing.expectEqualSlices(u8, expected.items, received);
}

test "init frees the env when it fails" {
    const testing = std.testing;

    var config = try configpkg.Config.default(testing.allocator);
    defer config.deinit();

    const Run = struct {
        fn initWithEnv(alloc: Allocator, cfg: *const configpkg.Config) !void {
            var env: EnvMap = .init(alloc);
            {
                errdefer env.deinit();
                try env.put("HOME", "/home/ghostty");
                try env.put("SHELL", "/bin/sh");
            }

            // The env is not freed here once init has it: the failing
            // allocator reports it as a leak unless init freed it.
            var exec = try init(alloc, .{
                .env = env,
                .resources_dir = null,
                .term = "xterm-ghostty",
                .rt_pre_exec_info = .init(cfg),
                .rt_post_fork_info = .init(cfg),
            });
            exec.deinit();
        }
    };

    // Fail each allocation in turn, while building the env and inside init,
    // as std.testing.checkAllAllocationFailures does. That function cannot
    // be used directly: init deliberately falls back to a basic shell when
    // building the command fails, so some runs succeed despite the failure.
    // Every run must still free all it allocated.
    const count = count: {
        var failing: testing.FailingAllocator = .init(testing.allocator, .{});
        try Run.initWithEnv(failing.allocator(), &config);
        break :count failing.alloc_index;
    };
    for (0..count) |fail_index| {
        var failing: testing.FailingAllocator = .init(testing.allocator, .{
            .fail_index = fail_index,
        });
        Run.initWithEnv(failing.allocator(), &config) catch |err| switch (err) {
            error.OutOfMemory => {},
            else => return err,
        };
        try testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}
