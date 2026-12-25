const std = @import("std");
const builtin = @import("builtin");
const internal_os = @import("os/main.zig");
const windows = internal_os.windows;
const windows_ext = internal_os.windows_ext;
const global = @import("global.zig");
const once = @import("os/once.zig").once;
const posix = std.posix;
const assert = @import("quirks.zig").inlineAssert;

const log = std.log.scoped(.pty);

pub const ConPtySource = enum {
    bundled,
    inbox,
};

pub const ConPtyInfo = struct {
    source: ConPtySource,
    dll_path: ?[]const u8,
    /// Why the in-box conhost is in use; null on the bundled backend.
    fallback: ?ConPtyFallback = null,

    /// The DLL path names the user's directories, so only the source and the
    /// fallback reason are serialized.
    pub fn jsonStringify(
        self: *const ConPtyInfo,
        jws: anytype,
    ) std.Io.Writer.Error!void {
        try jws.beginObject();
        try jws.objectField("source");
        try jws.write(self.source);
        try jws.objectField("fallback");
        try jws.write(self.fallback);
        try jws.endObject();
    }
};

/// Why noctty uses Windows' in-box conhost instead of the bundled pair. On the
/// Windows builds measured, the in-box conhost re-renders output instead of
/// forwarding it, answers device queries (DA, DSR, DECRQM) itself, never
/// returns the OSC 4/10/11/12 colour or XTGETTCAP replies, and strips Kitty
/// graphics and Sixel; see docs/windows.md, "ConPTY source".
pub const ConPtyFallback = WindowsConPty.BundledLoadError || error{
    /// `NOCTTY_CONPTY=inbox` asked for it.
    ForcedInbox,
    /// The bundled pair loaded but could not create a pseudo console, and no
    /// bundled pseudo console was open, so the process was demoted.
    CreateFailed,
};

pub fn describeConPtyFallback(reason: ConPtyFallback) []const u8 {
    return switch (reason) {
        error.ForcedInbox => "NOCTTY_CONPTY=inbox is set",
        error.PathUnavailable => "bundled ConPTY path could not be resolved",
        error.NotFound => "conpty.dll is not next to noctty.exe",
        error.LoadFailed => "bundled ConPTY failed to load",
        error.OpenConsoleMissing => "bundled ConPTY is missing OpenConsole.exe",
        error.OpenConsoleUnreadable => "bundled OpenConsole.exe could not be read",
        error.OpenConsoleWrongArch => "bundled OpenConsole.exe has the wrong architecture",
        error.CreateSymbolMissing => "bundled ConPTY is missing CreatePseudoConsole",
        error.ResizeSymbolMissing => "bundled ConPTY is missing ResizePseudoConsole",
        error.CloseSymbolMissing => "bundled ConPTY is missing ClosePseudoConsole",
        error.CreateFailed => "bundled ConPTY failed to create a pseudo console",
    };
}

/// Returns the process-wide ConPTY selection. On Windows this initializes the
/// same resolver used by Pty.open; other platforms do not have ConPTY.
pub fn conPtyInfo() ?ConPtyInfo {
    if (comptime builtin.os.tag != .windows) return null;
    return WindowsConPty.functions().info();
}

pub fn hasPendingConPtyFallbackBanner() bool {
    if (comptime builtin.os.tag != .windows) return false;
    return WindowsConPty.fallback_banner_pending.load(.acquire);
}

/// The fallback banner text, once per signalled fallback.
pub fn takeConPtyFallbackBanner() ?[]const u8 {
    if (comptime builtin.os.tag != .windows) return null;
    if (!WindowsConPty.fallback_banner_pending.swap(false, .acq_rel)) return null;
    return conPtyFallbackBanner(conPtyInfo().?.fallback orelse return null);
}

fn conPtyFallbackBanner(reason: ConPtyFallback) []const u8 {
    return switch (reason) {
        inline else => |r| "Using Windows' in-box console host because " ++
            comptime describeConPtyFallback(r) ++
                ": colour queries, synchronized output, Kitty graphics and Sixel may not work.",
    };
}

/// Redeclare this winsize struct so we can just use a Zig struct. This
/// layout should be correct on all tested platforms. The defaults on this
/// are some reasonable screen size but you should probably not use them.
pub const winsize = extern struct {
    ws_row: u16 = 100,
    ws_col: u16 = 80,
    ws_xpixel: u16 = 800,
    ws_ypixel: u16 = 600,
};

/// How the pseudo console measures text, named after ConPTY's
/// `--textMeasurement`. It must agree with the terminal's own width model:
/// console programs (cmd's line editor, PSReadLine) place the cursor with the
/// widths ConPTY measured, so a line holding an emoji or a ZWJ sequence lands
/// on different columns when the two disagree. Other platforms ignore it.
pub const TextMeasurement = enum {
    /// Grapheme clusters, ConPTY's default (`grapheme-width-method = unicode`).
    graphemes,
    /// Per code point, as wcswidth (`grapheme-width-method = legacy`).
    wcswidth,
};

pub const OpenOptions = struct {
    text_measurement: TextMeasurement = .graphemes,
    /// The terminal's top-level window (an HWND) that hosts the new pseudo
    /// console. Its window is given this owner and this window's visibility
    /// before the child starts, as Windows Terminal does, so a console
    /// program never sees an unowned or hidden console window. Windows only.
    console_owner: ?*anyopaque = null,
};

pub const Pty = switch (builtin.os.tag) {
    .windows => WindowsPty,
    .ios => NullPty,
    else => PosixPty,
};

/// A Windows pseudo-terminal session whose console process already exists.
/// The client handle is retained only for its eventual exit code; output-pipe
/// EOF remains authoritative because descendants can outlive the root client.
pub const AdoptedSession = if (builtin.os.tag == .windows) struct {
    pty: Pty,
    client_process: windows.HANDLE,
} else void;

/// The modes of a pty. Not all of these modes are supported on
/// all platforms but all platforms share the same mode struct.
///
/// The default values of fields in this struct are set to the
/// most typical values for a pty. This makes it easier for cross-platform
/// code which doesn't support all of the modes to work correctly.
pub const Mode = packed struct {
    /// ICANON on POSIX
    canonical: bool = true,

    /// ECHO on POSIX
    echo: bool = true,
};

pub const ProcessInfo = enum {
    /// The PID of the process that controls the PTY.
    foreground_pid,
    /// Gets the name of the slave PTY. Returned name points to an internal buffer
    /// so it should not be modified or freed.
    tty_name,

    pub fn Type(comptime info: ProcessInfo) type {
        return switch (info) {
            .foreground_pid => u64,
            .tty_name => [:0]const u8,
        };
    }
};

// A pty implementation that does nothing.
//
// TODO: This should be removed. This is only temporary until we have
// a termio that doesn't use a pty. This isn't used in any user-facing
// artifacts, this is just a stopgap to get compilation to work on iOS.
const NullPty = struct {
    pub const Error = OpenError || GetModeError || SetSizeError || ChildPreExecError;

    pub const Fd = posix.fd_t;

    master: Fd,
    slave: Fd,

    pub const OpenError = error{};

    pub fn open(size: winsize, options: OpenOptions) OpenError!Pty {
        _ = size;
        _ = options;
        return .{ .master = 0, .slave = 0 };
    }

    pub fn deinit(self: *Pty) void {
        _ = self;
    }

    pub const GetModeError = error{GetModeFailed};

    pub fn getMode(self: Pty) GetModeError!Mode {
        _ = self;
        return .{};
    }

    pub const SetSizeError = error{};

    pub fn setSize(self: *Pty, size: winsize) SetSizeError!void {
        _ = self;
        _ = size;
    }

    pub const ChildPreExecError = error{};

    pub fn childPreExec(self: Pty) ChildPreExecError!void {
        _ = self;
    }

    /// Get information about the process(es) attached to the PTY. Returns
    /// `null` if there was an error getting the information or the information
    /// is not available on a particular platform.
    pub fn getProcessInfo(_: *Pty, comptime info: ProcessInfo) ?ProcessInfo.Type(info) {
        return null;
    }
};

/// Posix PTY creation and management. This is just a thin layer on top
/// of Posix syscalls. The caller is responsible for detail-oriented handling
/// of the returned file handles.
const PosixPty = struct {
    pub const Error = OpenError || GetModeError || GetSizeError || SetSizeError || ChildPreExecError;

    pub const Fd = posix.fd_t;

    const c = @import("pty-c");

    /// The file descriptors for the master and slave side of the pty.
    /// The slave side is never closed automatically by this struct
    /// so the caller is responsible for closing it if things
    /// go wrong.
    master: Fd,
    slave: Fd,

    /// Buffer for storage of slave tty name so that we don't have to recompute
    /// it every time we need it.
    tty_name_buf: [std.Io.Dir.max_path_bytes:0]u8 = undefined,
    /// The name of slave tty. If `null` it has not yet been computed or
    /// may not be available. Should not be accessed directly, but through
    /// `self.getProcessInfo(.tty_name)`
    tty_name: ?[:0]const u8 = null,

    pub const OpenError = error{OpenptyFailed};

    /// Open a new PTY with the given initial size.
    pub fn open(size: winsize, options: OpenOptions) OpenError!Pty {
        _ = options;
        // Need to copy so that it becomes non-const.
        var sizeCopy = size;

        var master_fd: Fd = undefined;
        var slave_fd: Fd = undefined;
        if (c.openpty(
            &master_fd,
            &slave_fd,
            null,
            null,
            @ptrCast(&sizeCopy),
        ) < 0)
            return error.OpenptyFailed;
        errdefer {
            _ = posix.system.close(master_fd);
            _ = posix.system.close(slave_fd);
        }

        // Set CLOEXEC on the master fd, only the slave fd should be inherited
        // by the child process (shell/command).
        cloexec: {
            const flags = posix.system.fcntl(master_fd, posix.F.GETFD);
            if (flags == -1) {
                log.warn("error getting flags for master fd err=E{s}", .{@tagName(posix.errno(-1))});
                break :cloexec;
            }

            switch (posix.errno(posix.system.fcntl(
                master_fd,
                posix.F.SETFD,
                flags | posix.FD_CLOEXEC,
            ))) {
                .SUCCESS => {},
                else => |e| log.warn("error setting CLOEXEC on master fd err=E{}", .{e}),
            }
        }

        // Enable UTF-8 mode. I think this is on by default on Linux but it
        // is NOT on by default on macOS so we ensure that it is always set.
        var attrs: c.termios = undefined;
        if (c.tcgetattr(master_fd, &attrs) != 0)
            return error.OpenptyFailed;
        attrs.c_iflag |= c.IUTF8;
        if (c.tcsetattr(master_fd, c.TCSANOW, &attrs) != 0)
            return error.OpenptyFailed;

        return .{
            .master = master_fd,
            .slave = slave_fd,
            .tty_name_buf = undefined,
            .tty_name = null,
        };
    }

    pub fn deinit(self: *Pty) void {
        _ = posix.system.close(self.master);
        self.* = undefined;
    }

    pub const GetModeError = error{GetModeFailed};

    pub fn getMode(self: Pty) GetModeError!Mode {
        var attrs: c.termios = undefined;
        if (c.tcgetattr(self.master, &attrs) != 0)
            return error.GetModeFailed;

        return .{
            .canonical = (attrs.c_lflag & c.ICANON) != 0,
            .echo = (attrs.c_lflag & c.ECHO) != 0,
        };
    }

    pub const GetSizeError = error{IoctlFailed};

    /// Return the size of the pty.
    pub fn getSize(self: Pty) GetSizeError!winsize {
        var ws: winsize = undefined;
        if (c.ioctl(self.master, c.TIOCGWINSZ, @intFromPtr(&ws)) < 0)
            return error.IoctlFailed;

        return ws;
    }

    pub const SetSizeError = error{IoctlFailed};

    /// Set the size of the pty.
    pub fn setSize(self: *Pty, size: winsize) SetSizeError!void {
        if (c.ioctl(self.master, c.TIOCSWINSZ, @intFromPtr(&size)) < 0)
            return error.IoctlFailed;
    }

    pub const ChildPreExecError = error{ OperationNotSupported, ProcessGroupFailed, SetControllingTerminalFailed };

    /// This should be called prior to exec in the forked child process
    /// in order to setup the tty properly.
    pub fn childPreExec(self: Pty) ChildPreExecError!void {
        // Reset our signals
        var sa: posix.Sigaction = .{
            .handler = .{ .handler = posix.SIG.DFL },
            .mask = posix.sigemptyset(),
            .flags = 0,
        };
        posix.sigaction(posix.SIG.ABRT, &sa, null);
        posix.sigaction(posix.SIG.ALRM, &sa, null);
        posix.sigaction(posix.SIG.BUS, &sa, null);
        posix.sigaction(posix.SIG.CHLD, &sa, null);
        posix.sigaction(posix.SIG.FPE, &sa, null);
        posix.sigaction(posix.SIG.HUP, &sa, null);
        posix.sigaction(posix.SIG.ILL, &sa, null);
        posix.sigaction(posix.SIG.INT, &sa, null);
        posix.sigaction(posix.SIG.PIPE, &sa, null);
        posix.sigaction(posix.SIG.SEGV, &sa, null);
        posix.sigaction(posix.SIG.TRAP, &sa, null);
        posix.sigaction(posix.SIG.TERM, &sa, null);
        posix.sigaction(posix.SIG.QUIT, &sa, null);

        // Create a new process group
        if (c.setsid() < 0) return error.ProcessGroupFailed;

        // Set controlling terminal
        switch (posix.errno(c.ioctl(self.slave, c.TIOCSCTTY, @as(c_ulong, 0)))) {
            .SUCCESS => {},
            else => |err| {
                log.err("error setting controlling terminal errno={}", .{err});
                return error.SetControllingTerminalFailed;
            },
        }

        // Can close master/slave pair now
        _ = posix.system.close(self.slave);
        _ = posix.system.close(self.master);
    }

    /// Get information about the process(es) attached to the PTY. Returns
    /// `null` if there was an error getting the information or the information
    /// is not available on a particular platform.
    pub fn getProcessInfo(self: *PosixPty, comptime info: ProcessInfo) ?ProcessInfo.Type(info) {
        return switch (info) {
            .foreground_pid => {
                switch (builtin.target.os.tag) {
                    .linux => {
                        const linux = std.os.linux;
                        var pgrp: i32 = undefined;
                        const rc = linux.tcgetpgrp(self.master, &pgrp);
                        switch (rc) {
                            0 => return @intCast(pgrp), // SUCCESS
                            else => return null, // Anything else
                        }
                    },
                    else => {
                        const rc = c.tcgetpgrp(self.master);
                        if (rc < 0) return null;
                        return @intCast(rc);
                    },
                }
            },
            .tty_name => {
                if (self.tty_name) |tty_name| return tty_name;

                switch (builtin.target.os.tag) {
                    .macos => {
                        // The macOS TIOCPTYGNAME ioctl does not allow us to
                        // specify the length of the buffer passed to it, but
                        // expects it to be at least 128 bytes long.
                        assert(self.tty_name_buf.len >= 128);
                        switch (posix.errno(c.ioctl(self.master, c.TIOCPTYGNAME, @intFromPtr(&self.tty_name_buf)))) {
                            .SUCCESS => {
                                const tty_name: [:0]const u8 = std.mem.sliceTo(&self.tty_name_buf, 0);
                                self.tty_name = tty_name;
                                return tty_name;
                            },
                            else => |err| {
                                log.err("error getting name of slave PTY errno={t}", .{err});
                                return null;
                            },
                        }
                    },
                    .linux => {
                        if (c.ptsname_r(self.master, &self.tty_name_buf, self.tty_name_buf.len) != 0) return null;
                        const tty_name: [:0]const u8 = std.mem.sliceTo(&self.tty_name_buf, 0);
                        self.tty_name = tty_name;
                        return tty_name;
                    },
                    else => return null,
                }
            },
        };
    }
};

const WindowsConPty = struct {
    const BundledLoadError = error{
        PathUnavailable,
        NotFound,
        LoadFailed,
        OpenConsoleMissing,
        OpenConsoleUnreadable,
        OpenConsoleWrongArch,
        CreateSymbolMissing,
        ResizeSymbolMissing,
        CloseSymbolMissing,
    };

    const Functions = struct {
        source: ConPtySource,
        module: ?windows_ext.HMODULE = null,
        bundled_path: ?[]const u8 = null,
        /// Why an in-box selection was made; null for bundled.
        fallback: ?ConPtyFallback = null,
        create: windows_ext.CreatePseudoConsoleFn,
        resize: windows_ext.ResizePseudoConsoleFn,
        close: windows_ext.ClosePseudoConsoleFn,
        // Optional: only the bundled conpty.dll exports these, and an older
        // one may lack any of them. Null means the call is skipped.
        clear: ?windows_ext.ClearPseudoConsoleFn = null,
        show_hide: ?windows_ext.ShowHidePseudoConsoleFn = null,
        reparent: ?windows_ext.ReparentPseudoConsoleFn = null,

        /// `CreatePseudoConsole` flags for `measurement`. Only the bundled
        /// pair is known to accept the glyph width flags, and the in-box
        /// kernel32 is never handed a flag it may reject: a failed creation
        /// there fails the open. Graphemes stay 0, ConPTY's default.
        fn createFlags(self: *const Functions, measurement: TextMeasurement) windows.DWORD {
            if (self.source != .bundled) return 0;
            return switch (measurement) {
                .graphemes => 0,
                .wcswidth => windows_ext.PSEUDOCONSOLE_GLYPH_WIDTH_WCSWIDTH,
            };
        }

        fn info(self: *const Functions) ConPtyInfo {
            return .{
                .source = self.source,
                .dll_path = if (self.source == .bundled) self.bundled_path else null,
                .fallback = self.fallback,
            };
        }

        fn inboxBecause(reason: ConPtyFallback) Functions {
            var result = inbox_functions;
            result.fallback = reason;
            return result;
        }
    };

    const inbox_functions: Functions = .{
        .source = .inbox,
        .create = &windows.exp.kernel32.CreatePseudoConsole,
        .resize = &windows.exp.kernel32.ResizePseudoConsole,
        .close = &windows.exp.kernel32.ClosePseudoConsole,
    };
    var bundled_functions: Functions = inbox_functions;
    /// The in-box selection `resolve` makes, written before it is published.
    var fallback_functions: Functions = inbox_functions;
    const demoted_functions: Functions = .inboxBecause(error.CreateFailed);
    var selected = std.atomic.Value(*const Functions).init(&inbox_functions);
    var resolver_once = once(initialize);
    /// Number of bundled pseudo consoles currently open in this process.
    /// Incremented under `backend_lock` when a bundled creation succeeds and
    /// decremented by `WindowsPty.deinit` after the handle is closed, so a
    /// zero here means no live handle would be split from the selection.
    var live_bundled_hpcons = std.atomic.Value(u32).init(0);
    var fallback_banner_pending = std.atomic.Value(bool).init(false);

    fn functions() *const Functions {
        resolver_once.call();
        return selected.load(.acquire);
    }

    /// Serializes backend selection, pseudo console creation, and the
    /// demotion decision into one critical section. Without it a bundled
    /// creation that already succeeded can be preempted before it records
    /// itself in `live_bundled_hpcons`; a concurrent open whose bundled
    /// creation failed then reads a stale zero, demotes the selection, and
    /// leaves a live bundled HPCON behind an in-box selection that
    /// `conPtyInfo` and the fallback banner both misreport. Opens happen once
    /// per surface and already spawn OpenConsole.exe, so the contention cost
    /// is irrelevant.
    var backend_lock: std.Io.Mutex = .init;

    /// Pick the backend that will own a new pseudo console.
    ///
    /// `context` performs the creation attempt via `context.attempt(functions)`
    /// returning whether it succeeded; `WindowsPty.open` calls
    /// `CreatePseudoConsole` there and the concurrency test injects a
    /// deterministic outcome. Returns the backend that owns the pseudo
    /// console.
    ///
    /// A failed bundled creation demotes the whole process to the in-box
    /// conhost and retries there, but only while no bundled HPCON is live:
    /// demoting past a live one would split the process across two ConPTY
    /// implementations, so such an open fails with
    /// `error.BundledConptyInconsistent` instead. Once the last bundled
    /// handle closes the count returns to zero and demotion is allowed again.
    fn selectBackend(context: anytype) SelectError!*const Functions {
        backend_lock.lockUncancelable(global.io());
        defer backend_lock.unlock(global.io());

        const initial = functions();
        if (context.attempt(initial)) {
            if (initial.source == .bundled) _ = live_bundled_hpcons.fetchAdd(1, .acq_rel);
            return initial;
        }
        if (initial.source != .bundled) return error.CreatePseudoConsoleFailed;
        const live = live_bundled_hpcons.load(.acquire);
        if (live != 0) {
            log.warn(
                "bundled ConPTY failed to create a pseudo console while {d} bundled pseudo console(s) are still open; refusing to mix ConPTY implementations in one process",
                .{live},
            );
            return error.BundledConptyInconsistent;
        }

        // Demote only once the in-box conhost has created this one: a
        // creation both reject (a size neither accepts) says nothing against
        // the bundled pair, and demotion lasts for the process.
        if (!context.attempt(&inbox_functions)) return error.CreatePseudoConsoleFailed;
        if (selected.cmpxchgStrong(
            initial,
            &demoted_functions,
            .acq_rel,
            .acquire,
        ) == null) {
            log.warn("{s}; {s}", .{ describeConPtyFallback(error.CreateFailed), inbox_consequences });
            signalFallbackBanner();
        }
        return &inbox_functions;
    }

    const SelectError = error{
        CreatePseudoConsoleFailed,
        BundledConptyInconsistent,
    };

    /// Called by `WindowsPty.deinit` after a bundled pseudo console has been
    /// closed through the implementation that created it.
    fn releaseBundledHpcon() void {
        const previous = live_bundled_hpcons.fetchSub(1, .acq_rel);
        std.debug.assert(previous != 0);
    }

    fn initialize() void {
        selected.store(resolve(), .release);
    }

    const inbox_consequences = "using the in-box conhost, which re-renders output, answers DA/DSR/DECRQM itself, drops OSC 4/10/11/12 and XTGETTCAP replies, and may strip Kitty graphics (APC) and Sixel (DCS)";

    fn resolve() *const Functions {
        const reason: ConPtyFallback = reason: {
            if (forceInbox()) break :reason error.ForcedInbox;
            const bundled = loadBundled() catch |err| break :reason err;
            log.info("using bundled ConPTY: {s}", .{bundled.bundled_path.?});
            bundled_functions = bundled;
            return &bundled_functions;
        };

        log.warn("{s}; {s}", .{ describeConPtyFallback(reason), inbox_consequences });
        // An explicit NOCTTY_CONPTY=inbox is the user's own choice.
        if (reason != error.ForcedInbox) signalFallbackBanner();
        fallback_functions = .inboxBecause(reason);
        return &fallback_functions;
    }

    fn forceInbox() bool {
        // A live read of the process environment, once per process (the
        // resolver runs once), as 0.15's `getEnvVarOwned` was.
        const value = global.environ().getAlloc(
            std.heap.page_allocator,
            "NOCTTY_CONPTY",
        ) catch return false;
        defer std.heap.page_allocator.free(value);

        return std.ascii.eqlIgnoreCase(value, "inbox");
    }

    fn loadBundled() BundledLoadError!Functions {
        var exe_dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const exe_dir_len = std.process.executableDirPath(global.io(), &exe_dir_buf) catch
            return error.PathUnavailable;
        return loadBundledFrom(exe_dir_buf[0..exe_dir_len]);
    }

    fn loadBundledFrom(exe_dir: []const u8) BundledLoadError!Functions {
        const path = std.fs.path.join(
            std.heap.page_allocator,
            &.{ exe_dir, "conpty.dll" },
        ) catch return error.PathUnavailable;
        errdefer std.heap.page_allocator.free(path);

        const path_w = std.unicode.wtf8ToWtf16LeAllocZ(
            std.heap.page_allocator,
            path,
        ) catch return error.PathUnavailable;
        defer std.heap.page_allocator.free(path_w);

        const flags = windows_ext.LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR |
            windows_ext.LOAD_LIBRARY_SEARCH_SYSTEM32;
        // A conpty.dll that is not a valid image makes the loader raise a
        // system-error dialog ("Bad Image") from inside LoadLibraryExW and wait
        // for someone to click it, unless the thread asks for failure codes
        // instead. Measured with a stale file: the test thread sat in
        // NtRaiseHardError at 0 CPU for 13 minutes whenever the process was
        // started with the default error mode (cmd.exe -> zig build). The
        // fallback to the in-box console host is the answer to a bad file, not
        // a dialog.
        const loader_errors = struct {
            extern "kernel32" fn SetThreadErrorMode(new_mode: u32, old_mode: ?*u32) callconv(.winapi) i32;
        };
        const sem_failcriticalerrors: u32 = 0x0001;
        const sem_noopenfileerrorbox: u32 = 0x8000;
        var previous_mode: u32 = 0;
        const suppressed = loader_errors.SetThreadErrorMode(sem_failcriticalerrors | sem_noopenfileerrorbox, &previous_mode) != 0;
        defer if (suppressed) {
            _ = loader_errors.SetThreadErrorMode(previous_mode, null);
        };
        const module = windows_ext.kernel32.LoadLibraryExW(
            path_w.ptr,
            null,
            flags,
        ) orelse return switch (windows_ext.kernel32.GetLastError()) {
            // MOD_NOT_FOUND also means a DLL that conpty.dll needs is missing.
            .FILE_NOT_FOUND, .PATH_NOT_FOUND, .MOD_NOT_FOUND => if (std.Io.Dir.accessAbsolute(global.io(), path, .{}))
                error.LoadFailed
            else |_|
                error.NotFound,
            else => error.LoadFailed,
        };
        errdefer _ = windows_ext.kernel32.FreeLibrary(module);

        const open_console_path = std.fs.path.join(
            std.heap.page_allocator,
            &.{ exe_dir, "OpenConsole.exe" },
        ) catch return error.PathUnavailable;
        defer std.heap.page_allocator.free(open_console_path);
        if (openConsoleMatchesArchitecture(open_console_path)) |matches| {
            if (!matches) return error.OpenConsoleWrongArch;
        } else |err| switch (err) {
            error.FileNotFound => return error.OpenConsoleMissing,
            else => {
                log.warn("bundled OpenConsole.exe could not be read err={}", .{err});
                return error.OpenConsoleUnreadable;
            },
        }

        const create: windows_ext.CreatePseudoConsoleFn = @ptrCast(@alignCast(
            windows_ext.kernel32.GetProcAddress(module, "CreatePseudoConsole") orelse
                return error.CreateSymbolMissing,
        ));
        const resize: windows_ext.ResizePseudoConsoleFn = @ptrCast(@alignCast(
            windows_ext.kernel32.GetProcAddress(module, "ResizePseudoConsole") orelse
                return error.ResizeSymbolMissing,
        ));
        const close: windows_ext.ClosePseudoConsoleFn = @ptrCast(@alignCast(
            windows_ext.kernel32.GetProcAddress(module, "ClosePseudoConsole") orelse
                return error.CloseSymbolMissing,
        ));

        return .{
            .source = .bundled,
            .module = module,
            .bundled_path = path,
            .create = create,
            .resize = resize,
            .close = close,
            .clear = @ptrCast(@alignCast(windows_ext.kernel32.GetProcAddress(module, "ConptyClearPseudoConsole"))),
            .show_hide = @ptrCast(@alignCast(windows_ext.kernel32.GetProcAddress(module, "ConptyShowHidePseudoConsole"))),
            .reparent = @ptrCast(@alignCast(windows_ext.kernel32.GetProcAddress(module, "ConptyReparentPseudoConsole"))),
        };
    }

    fn openConsoleMatchesArchitecture(path: []const u8) !bool {
        const io = global.io();
        var file = try std.Io.Dir.openFileAbsolute(io, path, .{ .allow_directory = false });
        defer file.close(io);

        var dos_header: [64]u8 = undefined;
        if (try file.readPositionalAll(io, &dos_header, 0) != dos_header.len) return false;
        if (!std.mem.eql(u8, dos_header[0..2], "MZ")) return false;

        const pe_offset = std.mem.readInt(u32, dos_header[0x3c..0x40], .little);
        var pe_header: [6]u8 = undefined;
        if (try file.readPositionalAll(io, &pe_header, @as(u64, pe_offset)) != pe_header.len) return false;
        if (!std.mem.eql(u8, pe_header[0..4], "PE\x00\x00")) return false;

        const expected: u16 = switch (builtin.cpu.arch) {
            .x86 => 0x014c,
            .x86_64 => 0x8664,
            .arm, .thumb => 0x01c4,
            .aarch64 => 0xaa64,
            else => return false,
        };
        return std.mem.readInt(u16, pe_header[4..6], .little) == expected;
    }

    /// Source builds stage the bundled pair too (src/build/ConptyRedist.zig),
    /// so every build mode warns.
    fn signalFallbackBanner() void {
        fallback_banner_pending.store(true, .release);
    }

    fn resetForTest() void {
        std.debug.assert(builtin.is_test);
        // No live HPCON may cross this reset or its module provenance would change.
        // Nor a resolve: a reset under a running `initialize` would race it (council F12).
        std.debug.assert(!resolver_once.isRunning());

        selected.store(&inbox_functions, .release);
        if (bundled_functions.module) |module| _ = windows_ext.kernel32.FreeLibrary(module);
        if (bundled_functions.bundled_path) |path| std.heap.page_allocator.free(path);
        bundled_functions = inbox_functions;
        fallback_functions = inbox_functions;
        resolver_once = once(initialize);
        live_bundled_hpcons.store(0, .release);
        fallback_banner_pending.store(false, .release);
    }
};

const user32 = struct {
    extern "user32" fn IsWindowVisible(hwnd: windows_ext.HWND) callconv(.winapi) windows_ext.BOOL;
    extern "user32" fn IsIconic(hwnd: windows_ext.HWND) callconv(.winapi) windows_ext.BOOL;
    extern "user32" fn GetDesktopWindow() callconv(.winapi) windows_ext.HWND;
};

/// Windows PTY creation and management.
const WindowsPty = struct {
    pub const Error = OpenError || GetSizeError || SetSizeError || SetAdoptedVisibilityError;

    pub const Fd = windows.HANDLE;

    // Process-wide counter for pipe names
    var pipe_name_counter = std.atomic.Value(u32).init(1);

    out_pipe: windows.HANDLE,
    in_pipe: windows.HANDLE,
    out_pipe_pty: ?windows.HANDLE,
    in_pipe_pty: ?windows.HANDLE,
    control: Control,
    size: winsize,

    const Control = union(enum) {
        pseudo_console: PseudoConsole,
        handoff: HandoffControl,
    };

    /// A pseudo console together with the ConPTY implementation that created
    /// it, so a handle is only ever resized or closed by its creator.
    const PseudoConsole = struct {
        handle: windows.HPCON,
        conpty: *const WindowsConPty.Functions,
    };

    const HandoffControl = struct {
        signal: ?windows.HANDLE,
        server_process: windows.HANDLE,
        reference: windows.HANDLE,
        signal_write_mutex: std.Io.Mutex = .init,

        /// Write one whole packet to the signal pipe under the write lock.
        /// False when the pipe is closed or the write fails or falls short.
        fn writeSignal(self: *HandoffControl, packet: []const u8) bool {
            self.signal_write_mutex.lockUncancelable(global.io());
            defer self.signal_write_mutex.unlock(global.io());
            const signal = self.signal orelse return false;
            var written: windows.DWORD = 0;
            return windows_ext.kernel32.WriteFile(signal, packet.ptr, @intCast(packet.len), &written, null) != 0 and
                written == packet.len;
        }
    };

    pub const HandoffHandles = struct {
        /// Read by OpenConsole; noctty writes keystrokes to `in_pipe`.
        input: windows.HANDLE,
        /// Written by OpenConsole; noctty reads application output here.
        output: windows.HANDLE,
    };

    pub const OpenError = error{
        Unexpected,
        /// The bundled ConPTY could not create a pseudo console while other
        /// bundled pseudo consoles are still open in this process, so falling
        /// back to the in-box conhost was refused rather than mixing two
        /// ConPTY implementations. Closing the other terminals allows the
        /// fallback.
        BundledConptyInconsistent,
    };

    fn openPipes(size: winsize) OpenError!Pty {
        var pty: Pty = undefined;

        var pipe_path_buf: [128]u8 = undefined;
        var pipe_path_buf_w: [128]u16 = undefined;
        const pipe_path = std.mem.printSentinel(
            &pipe_path_buf,
            "\\\\.\\pipe\\LOCAL\\ghostty-pty-{d}-{d}",
            .{
                windows.GetCurrentProcessId(),
                pipe_name_counter.fetchAdd(1, .monotonic),
            },
            0,
        ) catch unreachable;

        const pipe_path_w_len = std.unicode.utf8ToUtf16Le(
            &pipe_path_buf_w,
            pipe_path,
        ) catch unreachable;
        pipe_path_buf_w[pipe_path_w_len] = 0;
        const pipe_path_w = pipe_path_buf_w[0..pipe_path_w_len :0];

        const security_attributes = windows.SECURITY_ATTRIBUTES{
            .nLength = @sizeOf(windows.SECURITY_ATTRIBUTES),
            .bInheritHandle = windows.FALSE,
            .lpSecurityDescriptor = null,
        };

        pty.in_pipe = windows.exp.kernel32.CreateNamedPipeW(
            pipe_path_w.ptr,
            windows.PIPE_ACCESS_OUTBOUND |
                windows.FILE_FLAG_FIRST_PIPE_INSTANCE |
                windows.FILE_FLAG_OVERLAPPED,
            windows.PIPE_TYPE_BYTE,
            1,
            4096,
            4096,
            0,
            &security_attributes,
        );
        if (pty.in_pipe == windows.INVALID_HANDLE_VALUE) {
            return windows.unexpectedError(windows.GetLastError());
        }
        errdefer _ = windows.exp.kernel32.CloseHandle(pty.in_pipe);

        var security_attributes_read = security_attributes;
        const in_pipe_pty = windows.exp.kernel32.CreateFileW(
            pipe_path_w.ptr,
            windows.GENERIC_READ,
            0,
            &security_attributes_read,
            windows.OPEN_EXISTING,
            windows.FILE_ATTRIBUTE_NORMAL,
            null,
        );
        if (in_pipe_pty == windows.INVALID_HANDLE_VALUE) {
            return windows.unexpectedError(windows.GetLastError());
        }
        pty.in_pipe_pty = in_pipe_pty;
        errdefer _ = windows.exp.kernel32.CloseHandle(in_pipe_pty);

        // The in_pipe needs to be created as a named pipe, since anonymous
        // pipes created with CreatePipe do not support overlapped operations,
        // and the IOCP backend of libxev only uses overlapped operations on files.
        //
        // It would be ideal to use CreatePipe here, so that our pipe isn't
        // visible to any other processes.

        // if (windows.exp.kernel32.CreatePipe(&pty.in_pipe_pty, &pty.in_pipe, null, 0) == 0) {
        //     return windows.unexpectedError(windows_ext.kernel32.GetLastError());
        // }
        // errdefer {
        //     _ = windows_ext.CloseHandle(pty.in_pipe_pty);
        //     _ = windows_ext.CloseHandle(pty.in_pipe);
        // }

        var out_pipe_pty: windows.HANDLE = undefined;
        if (windows.exp.kernel32.CreatePipe(&pty.out_pipe, &out_pipe_pty, null, 0) == windows.FALSE) {
            return windows.unexpectedError(windows.GetLastError());
        }
        pty.out_pipe_pty = out_pipe_pty;
        errdefer {
            _ = windows.exp.kernel32.CloseHandle(pty.out_pipe);
            _ = windows.exp.kernel32.CloseHandle(out_pipe_pty);
        }

        const SetHandleInformation = struct {
            fn f(hObject: windows.HANDLE) !void {
                if (windows.exp.kernel32.SetHandleInformation(
                    hObject,
                    windows.HANDLE_FLAG_INHERIT,
                    0,
                ) == windows.FALSE) {
                    return windows.unexpectedError(windows.GetLastError());
                }
            }
        };

        try SetHandleInformation.f(pty.in_pipe);
        try SetHandleInformation.f(in_pipe_pty);
        try SetHandleInformation.f(pty.out_pipe);
        try SetHandleInformation.f(out_pipe_pty);

        pty.size = size;
        return pty;
    }

    /// Open a new PTY with the given initial size.
    pub fn open(size: winsize, options: OpenOptions) OpenError!Pty {
        var pty = try openPipes(size);
        errdefer pty.closePipes();

        var pseudo_console: windows.HPCON = undefined;

        // Selection, creation, and the demotion decision are one critical
        // section. See `WindowsConPty.backend_lock`.
        const Creation = struct {
            pty: *const Pty,
            size: winsize,
            text_measurement: TextMeasurement,
            pseudo_console: *windows.HPCON,

            fn attempt(
                self: *const @This(),
                conpty: *const WindowsConPty.Functions,
            ) bool {
                return conpty.create(
                    consoleSize(self.size),
                    self.pty.in_pipe_pty.?,
                    self.pty.out_pipe_pty.?,
                    conpty.createFlags(self.text_measurement),
                    self.pseudo_console,
                ) == windows.S_OK;
            }
        };
        const creation: Creation = .{
            .pty = &pty,
            .size = size,
            .text_measurement = options.text_measurement,
            .pseudo_console = &pseudo_console,
        };
        const conpty = WindowsConPty.selectBackend(&creation) catch |err| switch (err) {
            error.CreatePseudoConsoleFailed => return error.Unexpected,
            error.BundledConptyInconsistent => return error.BundledConptyInconsistent,
        };

        pty.control = .{ .pseudo_console = .{
            .handle = pseudo_console,
            .conpty = conpty,
        } };
        // Not worth failing the terminal over: the window is only cosmetic.
        // Visibility is read here, on the IO thread just before the child
        // starts, because a new window is shown while its pty is created.
        if (options.console_owner) |owner_ptr| {
            const owner: windows_ext.HWND = @ptrCast(owner_ptr);
            pty.reparentPseudoConsole(owner) catch |err| {
                log.warn("pseudo console owner signal failed err={}", .{err});
            };
            if (user32.IsWindowVisible(owner) != 0 and user32.IsIconic(owner) == 0) {
                pty.showPseudoConsole(true) catch |err| {
                    log.warn("pseudo console visibility signal failed err={}", .{err});
                };
            }
        }
        return pty;
    }

    /// Build the terminal-owned pipes for an existing OpenConsole session.
    /// All three control handles must already be durable duplicates owned by
    /// the caller. No HPCON exists in this mode.
    pub fn openAdopted(
        size: winsize,
        signal: windows.HANDLE,
        server_process: windows.HANDLE,
        reference: windows.HANDLE,
    ) OpenError!Pty {
        var pty = try openPipes(size);
        pty.control = .{ .handoff = .{
            .signal = signal,
            .server_process = server_process,
            .reference = reference,
        } };
        return pty;
    }

    pub fn pseudoConsole(self: *const Pty) ?windows.HPCON {
        return switch (self.control) {
            .pseudo_console => |pc| pc.handle,
            .handoff => null,
        };
    }

    pub fn isAdopted(self: *const Pty) bool {
        return self.control == .handoff;
    }

    pub fn handoffHandles(self: *const Pty) ?HandoffHandles {
        if (!self.isAdopted()) return null;
        return .{
            .input = self.in_pipe_pty orelse return null,
            .output = self.out_pipe_pty orelse return null,
        };
    }

    /// Give up the OpenConsole-side ends of an adopted session's pipes without
    /// closing them, because this process no longer owns them.
    ///
    /// `ITerminalHandoff3::EstablishPtyHandoff` returns those two ends as
    /// `[out] system_handle(sh_pipe)` parameters. That marshaling transfers
    /// ownership: once the method returns `S_OK` the RPC stub duplicates each
    /// handle into the client and closes this process's original. Closing them
    /// again afterwards is not a leak fix, it is a double close, and
    /// `std.os.windows.CloseHandle` asserts that `NtClose` succeeded, so the
    /// second close aborts the process before the adopted session can ever
    /// become a window.
    pub fn releaseHandoffPipeCopies(self: *Pty) void {
        if (!self.isAdopted()) return;
        self.in_pipe_pty = null;
        self.out_pipe_pty = null;
    }

    /// Closing the signal pipe asks OpenConsole to begin orderly shutdown.
    pub fn closeAdoptedSignal(self: *Pty) void {
        switch (self.control) {
            .pseudo_console => {},
            .handoff => |*handoff| {
                handoff.signal_write_mutex.lockUncancelable(global.io());
                defer handoff.signal_write_mutex.unlock(global.io());
                if (handoff.signal) |handle| {
                    _ = windows_ext.CloseHandle(handle);
                    handoff.signal = null;
                }
            },
        }
    }

    pub const SetAdoptedVisibilityError = error{VisibilityFailed};

    /// Keep OpenConsole's pseudo HWND in sync with its hosting window. This
    /// is the reverse of OpenConsole's CSI 1/2 t notifications, not pane or
    /// renderer occlusion. Only adopted sessions expose their signal pipe.
    pub fn setAdoptedVisibility(self: *Pty, visible: bool) SetAdoptedVisibilityError!void {
        switch (self.control) {
            .pseudo_console => {},
            .handoff => |*handoff| {
                // PtySignal::ShowHideWindow (u16), then a u16 boolean.
                const packet = [_]u8{ 1, 0, @intFromBool(visible), 0 };
                if (!handoff.writeSignal(&packet)) return error.VisibilityFailed;
            },
        }
    }

    pub const PseudoConsoleSignalError = error{SignalFailed};

    /// The pseudo console this process created; null for an adopted session.
    fn createdPseudoConsole(self: *const Pty) ?PseudoConsole {
        return switch (self.control) {
            .pseudo_console => |pc| pc,
            .handoff => null,
        };
    }

    /// Whether local clears also move this backend's cursor. Undo must
    /// keep that live coordinate space rather than replay a saved cursor.
    pub fn hasSynchronizedClear(self: *const Pty) bool {
        return switch (self.control) {
            .pseudo_console => |pc| pc.conpty.clear != null,
            .handoff => false,
        };
    }

    /// Clear ConPTY's own buffer after the terminal cleared its screen
    /// without the child seeing it (an off-prompt clear, a reset). ConPTY
    /// places console programs' output by its own cursor, so a buffer left
    /// behind puts the next prompt on the old row. `keep_cursor_row` makes
    /// the cursor's row the top row, as `Screen.eraseActive` does, but ConPTY
    /// drops the rows below it where `eraseActive` moves them up too; they
    /// are usually blank while output runs at the bottom. Otherwise
    /// everything goes and the cursor homes, as a reset does.
    ///
    /// A no-op for the in-box conhost (no such export) and for adopted
    /// sessions, whose console host may predate the signal: conhost ends the
    /// session on a signal it does not know (PtySignalInputThread.cpp).
    pub fn clearPseudoConsole(self: *Pty, keep_cursor_row: bool) PseudoConsoleSignalError!void {
        const pc = self.createdPseudoConsole() orelse return;
        const clear = pc.conpty.clear orelse return;
        if (clear(pc.handle, @intFromBool(keep_cursor_row)) != windows.S_OK) return error.SignalFailed;
    }

    /// Tell ConPTY whether its hosting window is shown, so a console
    /// program's `IsIconic(GetConsoleWindow())` follows the terminal's
    /// window. Same scope as `clearPseudoConsole`; adopted sessions use
    /// `setAdoptedVisibility`.
    pub fn showPseudoConsole(self: *Pty, visible: bool) PseudoConsoleSignalError!void {
        const pc = self.createdPseudoConsole() orelse return;
        const show_hide = pc.conpty.show_hide orelse return;
        if (show_hide(pc.handle, @intFromBool(visible)) != windows.S_OK) return error.SignalFailed;
    }

    /// Make the terminal's top-level window the owner of ConPTY's pseudo
    /// window, so dialogs a console program parents to `GetConsoleWindow()`
    /// belong to the terminal (conhost sets `GWLP_HWNDPARENT`, which moves
    /// neither focus nor the foreground). Same scope as `clearPseudoConsole`.
    /// Sent again when the terminal's tab moves to another window
    /// (`Exec.ptyOwner`), as Windows Terminal does for a torn-off tab.
    pub fn reparentPseudoConsole(self: *Pty, owner: windows_ext.HWND) PseudoConsoleSignalError!void {
        const pc = self.createdPseudoConsole() orelse return;
        const reparent = pc.conpty.reparent orelse return;
        if (reparent(pc.handle, owner) != windows.S_OK) return error.SignalFailed;
    }

    /// Close a pipe handle that a caller may already have taken from this
    /// process.
    ///
    /// `std.os.windows.CloseHandle` asserts that `NtClose` succeeded, which
    /// turns an ownership mistake into an abort of the whole terminal. A pty's
    /// pipe ends are reachable by COM handle marshaling, so an external caller
    /// must not be able to decide whether this process lives. Report instead.
    fn closePipeHandle(handle: windows.HANDLE) void {
        if (std.os.windows.ntdll.NtClose(handle) != .SUCCESS) {
            log.warn("pty pipe handle was not owned by this process", .{});
        }
    }

    fn closePipes(self: *Pty) void {
        if (self.in_pipe_pty) |handle| closePipeHandle(handle);
        closePipeHandle(self.in_pipe);
        if (self.out_pipe_pty) |handle| closePipeHandle(handle);
        closePipeHandle(self.out_pipe);
        self.in_pipe_pty = null;
        self.out_pipe_pty = null;
    }

    pub fn deinit(self: *Pty) void {
        self.closeAdoptedSignal();
        self.closePipes();
        switch (self.control) {
            .pseudo_console => |pc| {
                pc.conpty.close(pc.handle);
                // Only after the close: a zero count promises no live handle.
                if (pc.conpty.source == .bundled) WindowsConPty.releaseBundledHpcon();
            },
            .handoff => |handoff| {
                _ = windows_ext.CloseHandle(handoff.server_process);
                _ = windows_ext.CloseHandle(handoff.reference);
            },
        }
        self.* = undefined;
    }

    pub const GetSizeError = error{};

    /// Return the size of the pty.
    pub fn getSize(self: Pty) GetSizeError!winsize {
        return self.size;
    }

    pub const SetSizeError = error{ResizeFailed};

    /// The console size of a pseudo console for `size`. A COORD holds signed
    /// 16-bit counts, so a count past 32767 saturates there. Nothing reaches
    /// that today (it takes a client over 32767 px at a 1 px cell); if
    /// something does, the console is narrower than the grid, which `setSize`
    /// still records at the requested size.
    pub fn consoleSize(size: winsize) windows.COORD {
        const max = std.math.maxInt(i16);
        return .{ .X = @intCast(@min(size.ws_col, max)), .Y = @intCast(@min(size.ws_row, max)) };
    }

    pub fn encodeHandoffResize(columns: u16, rows: u16) [6]u8 {
        var packet: [6]u8 = undefined;
        std.mem.writeInt(u16, packet[0..2], 8, .little);
        std.mem.writeInt(u16, packet[2..4], columns, .little);
        std.mem.writeInt(u16, packet[4..6], rows, .little);
        return packet;
    }

    /// Set the size of the pty.
    pub fn setSize(self: *Pty, size: winsize) SetSizeError!void {
        switch (self.control) {
            .pseudo_console => |pc| {
                const result = pc.conpty.resize(pc.handle, consoleSize(size));
                if (result != windows.S_OK) return error.ResizeFailed;
            },
            .handoff => |*handoff| {
                const packet = encodeHandoffResize(size.ws_col, size.ws_row);
                if (!handoff.writeSignal(&packet)) return error.ResizeFailed;
            },
        }
        self.size = size;
    }

    /// Get information about the process(es) attached to the PTY. Returns
    /// `null` if there was an error getting the information or the information
    /// is not available on a particular platform.
    pub fn getProcessInfo(_: *WindowsPty, comptime info: ProcessInfo) ?ProcessInfo.Type(info) {
        return null;
    }
};

/// An adopted pty that holds only `signal`, for tests of the signal pipe.
/// Its pipes are undefined, so it is never passed to `deinit`.
fn handoffPtyForTest(signal: windows.HANDLE) WindowsPty {
    return .{
        .out_pipe = undefined,
        .in_pipe = undefined,
        .out_pipe_pty = null,
        .in_pipe_pty = null,
        .control = .{ .handoff = .{
            .signal = signal,
            .server_process = windows.INVALID_HANDLE_VALUE,
            .reference = windows.INVALID_HANDLE_VALUE,
        } },
        .size = .{},
    };
}

test "handoff release drops the marshaled pipe ends without closing them" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;

    const process = std.os.windows.GetCurrentProcess();
    var signal_read: windows.HANDLE = undefined;
    var signal_write: windows.HANDLE = undefined;
    try std.testing.expect(windows.exp.kernel32.CreatePipe(&signal_read, &signal_write, null, 0) != windows.FALSE);
    defer _ = windows_ext.CloseHandle(signal_read);

    // `openAdopted` takes ownership of all three control handles, and `deinit`
    // closes them, so they have to be real closable handles.
    var server_process: windows.HANDLE = undefined;
    var reference: windows.HANDLE = undefined;
    for ([_]*windows.HANDLE{ &server_process, &reference }) |slot| {
        try std.testing.expect(windows_ext.kernel32.DuplicateHandle(
            process,
            process,
            process,
            slot,
            0,
            windows_ext.FALSE,
            std.os.windows.DUPLICATE_SAME_ACCESS,
        ) != 0);
    }

    var pty = try Pty.openAdopted(.{}, signal_write, server_process, reference);
    const handles = pty.handoffHandles().?;

    // Returning S_OK from `EstablishPtyHandoff` transfers these two ends to the
    // RPC stub, which duplicates them into the client and closes our originals.
    // Releasing must therefore only forget them.
    pty.releaseHandoffPipeCopies();
    try std.testing.expect(pty.handoffHandles() == null);
    pty.deinit();

    // Standing in for the stub: the ends are still live after the pty is gone,
    // so exactly one close each succeeds. When the pty closed them itself, the
    // stub's close was the second one, and `std.os.windows.CloseHandle` asserts
    // `NtClose` succeeded, which aborted the process before the adopted session
    // could become a window.
    try std.testing.expectEqual(
        std.os.windows.NTSTATUS.SUCCESS,
        std.os.windows.ntdll.NtClose(handles.input),
    );
    try std.testing.expectEqual(
        std.os.windows.NTSTATUS.SUCCESS,
        std.os.windows.ntdll.NtClose(handles.output),
    );
}

test "pseudo console size saturates at the largest COORD" {
    // A COORD holds signed 16-bit counts and a winsize unsigned ones.
    try std.testing.expectEqual(
        windows.COORD{ .X = 80, .Y = 24 },
        WindowsPty.consoleSize(.{ .ws_col = 80, .ws_row = 24 }),
    );
    try std.testing.expectEqual(
        windows.COORD{ .X = 32767, .Y = 32767 },
        WindowsPty.consoleSize(.{ .ws_col = 40000, .ws_row = 65535 }),
    );
}

test "handoff resize writes one exact signal packet" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;

    var signal_read: windows.HANDLE = undefined;
    var signal_write: windows.HANDLE = undefined;
    try std.testing.expect(windows.exp.kernel32.CreatePipe(&signal_read, &signal_write, null, 0) != windows.FALSE);
    defer _ = windows_ext.CloseHandle(signal_read);
    defer _ = windows_ext.CloseHandle(signal_write);

    var pty = handoffPtyForTest(signal_write);
    try pty.setSize(.{ .ws_col = 80, .ws_row = 24 });

    var packet: [6]u8 = undefined;
    var read: windows.DWORD = 0;
    try std.testing.expect(windows_ext.kernel32.ReadFile(signal_read, &packet, packet.len, &read, null) != windows.FALSE);
    try std.testing.expectEqual(@as(windows.DWORD, packet.len), read);
    try std.testing.expectEqualSlices(u8, &.{ 0x08, 0x00, 0x50, 0x00, 0x18, 0x00 }, &packet);
}

test "handoff visibility writes exact boolean packets and fails after signal close" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;

    var signal_read: windows.HANDLE = undefined;
    var signal_write: windows.HANDLE = undefined;
    try std.testing.expect(windows.exp.kernel32.CreatePipe(&signal_read, &signal_write, null, 0) != windows.FALSE);
    defer _ = windows_ext.CloseHandle(signal_read);

    var pty = handoffPtyForTest(signal_write);
    defer pty.closeAdoptedSignal();

    try pty.setAdoptedVisibility(true);
    try pty.setAdoptedVisibility(false);
    var packet: [8]u8 = undefined;
    var read: windows.DWORD = 0;
    try std.testing.expect(windows_ext.kernel32.ReadFile(signal_read, &packet, packet.len, &read, null) != windows.FALSE);
    try std.testing.expectEqual(@as(windows.DWORD, packet.len), read);
    try std.testing.expectEqualSlices(u8, &.{ 1, 0, 1, 0, 1, 0, 0, 0 }, &packet);

    pty.closeAdoptedSignal();
    try std.testing.expectError(error.VisibilityFailed, pty.setAdoptedVisibility(true));
    try std.testing.expectError(error.VisibilityFailed, pty.setAdoptedVisibility(false));

    // A regular HPCON must never be interpreted as a handoff signal pipe.
    pty.control = .{ .pseudo_console = .{ .handle = undefined, .conpty = undefined } };
    try pty.setAdoptedVisibility(true);
    try pty.setAdoptedVisibility(false);
}

test "handoff visibility reports a broken signal receiver" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;

    var signal_read: windows.HANDLE = undefined;
    var signal_write: windows.HANDLE = undefined;
    try std.testing.expect(windows.exp.kernel32.CreatePipe(&signal_read, &signal_write, null, 0) != windows.FALSE);
    _ = windows_ext.CloseHandle(signal_read);
    defer _ = windows_ext.CloseHandle(signal_write);

    var pty = handoffPtyForTest(signal_write);
    try std.testing.expectError(error.VisibilityFailed, pty.setAdoptedVisibility(true));
}

test "handoff visibility resize and close share the signal lock" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;

    const Operation = enum { visibility, resize, close };
    const Worker = struct {
        pty: *WindowsPty,
        operation: Operation,
        entered: std.Io.Event = .unset,
        done: std.Io.Event = .unset,
        failure: ?anyerror = null,

        fn run(self: *@This()) void {
            self.entered.set(std.testing.io);
            switch (self.operation) {
                .visibility => self.pty.setAdoptedVisibility(true) catch |err| {
                    self.failure = err;
                },
                .resize => self.pty.setSize(.{ .ws_col = 80, .ws_row = 24 }) catch |err| {
                    self.failure = err;
                },
                .close => self.pty.closeAdoptedSignal(),
            }
            self.done.set(std.testing.io);
        }
    };

    inline for (.{ Operation.visibility, Operation.resize, Operation.close }) |operation| {
        var signal_read: windows.HANDLE = undefined;
        var signal_write: windows.HANDLE = undefined;
        try std.testing.expect(windows.exp.kernel32.CreatePipe(&signal_read, &signal_write, null, 0) != windows.FALSE);
        defer _ = windows_ext.CloseHandle(signal_read);
        var pty = handoffPtyForTest(signal_write);
        defer pty.closeAdoptedSignal();
        var worker: Worker = .{ .pty = &pty, .operation = operation };
        var thread: ?std.Thread = null;
        defer if (thread) |value| value.join();
        {
            pty.control.handoff.signal_write_mutex.lockUncancelable(std.testing.io);
            defer pty.control.handoff.signal_write_mutex.unlock(std.testing.io);
            thread = try std.Thread.spawn(.{}, Worker.run, .{&worker});
            try worker.entered.waitTimeout(std.testing.io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } });
            try std.testing.expectError(error.Timeout, worker.done.waitTimeout(std.testing.io, .{ .duration = .{ .raw = .fromMilliseconds(20), .clock = .awake } }));
            var available: windows.DWORD = 0;
            try std.testing.expect(windows.exp.kernel32.PeekNamedPipe(signal_read, null, 0, null, &available, null) != windows.FALSE);
            try std.testing.expectEqual(@as(windows.DWORD, 0), available);
        }
        thread.?.join();
        thread = null;
        try std.testing.expect(worker.failure == null);
        try std.testing.expect(worker.done.isSet());
    }
}

/// The caller's `NOCTTY_CONPTY`, if set, for `restoreConPtyEnvForTest`.
fn saveConPtyEnvForTest(alloc: std.mem.Allocator) !?[:0]u8 {
    const raw = std.testing.environ.getAlloc(alloc, "NOCTTY_CONPTY") catch return null;
    defer alloc.free(raw);
    return try alloc.dupeSentinel(u8, raw, 0);
}

fn restoreConPtyEnvForTest(original: ?[:0]const u8) void {
    WindowsConPty.resetForTest();
    if (original) |value| {
        _ = internal_os.setenv("NOCTTY_CONPTY", value);
    } else {
        _ = internal_os.unsetenv("NOCTTY_CONPTY");
    }
}

test "Windows ConPTY resolver selects inbox and default auto backends" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    const original = try saveConPtyEnvForTest(testing.allocator);
    defer if (original) |value| testing.allocator.free(value);
    defer restoreConPtyEnvForTest(original);

    WindowsConPty.resetForTest();
    try testing.expectEqual(@as(c_int, 0), internal_os.setenv("NOCTTY_CONPTY", "inbox"));
    try testing.expectEqual(ConPtySource.inbox, conPtyInfo().?.source);
    try testing.expectEqual(error.ForcedInbox, conPtyInfo().?.fallback.?);
    // The user asked for it, so there is nothing to warn about.
    try testing.expect(!hasPendingConPtyFallbackBanner());
    {
        var inbox_pty = try WindowsPty.open(.{ .ws_row = 24, .ws_col = 80 }, .{});
        defer inbox_pty.deinit();
        try inbox_pty.setSize(.{ .ws_row = 40, .ws_col = 120 });
        try testing.expectEqual(@as(u16, 40), (try inbox_pty.getSize()).ws_row);
    }

    WindowsConPty.resetForTest();
    try testing.expectEqual(@as(c_int, 0), internal_os.unsetenv("NOCTTY_CONPTY"));
    // The test binary may or may not sit beside a staged pair; either way an
    // in-box selection says why and a bundled one does not.
    const auto = conPtyInfo().?;
    try testing.expectEqual(auto.source == .inbox, auto.fallback != null);
    // An automatic fallback is never silent.
    try testing.expectEqual(auto.source == .inbox, hasPendingConPtyFallbackBanner());
    {
        var auto_pty = try WindowsPty.open(.{ .ws_row = 24, .ws_col = 80 }, .{});
        defer auto_pty.deinit();
        try auto_pty.setSize(.{ .ws_row = 50, .ws_col = 100 });
        try testing.expectEqual(@as(u16, 100), (try auto_pty.getSize()).ws_col);
    }
}

/// Install a bundled-looking backend without loading conpty.dll, so the
/// selection bookkeeping can be exercised without creating a pseudo console.
/// The resolver's once (`os/once.zig`) is burned first, otherwise the next `functions()`
/// call would overwrite the fake selection with a real resolve.
fn installFakeBundledBackendForTest() void {
    std.debug.assert(builtin.is_test);

    _ = internal_os.setenv("NOCTTY_CONPTY", "inbox");
    _ = conPtyInfo();
    _ = internal_os.unsetenv("NOCTTY_CONPTY");

    WindowsConPty.bundled_functions = .{
        .source = .bundled,
        .create = WindowsConPty.inbox_functions.create,
        .resize = WindowsConPty.inbox_functions.resize,
        .close = WindowsConPty.inbox_functions.close,
    };
    WindowsConPty.selected.store(&WindowsConPty.bundled_functions, .release);
}

test "Windows ConPTY keeps the bundled backend when the in-box retry fails too" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    const original = try saveConPtyEnvForTest(testing.allocator);
    defer if (original) |value| testing.allocator.free(value);
    defer restoreConPtyEnvForTest(original);

    // A creation both backends reject, as one for a size neither accepts
    // would be, says nothing against the bundled pair: it must neither demote
    // the process nor show the fallback banner, so the next terminal still
    // gets the bundled backend.
    const Creation = struct {
        succeeds: bool,

        fn attempt(self: *const @This(), _: *const WindowsConPty.Functions) bool {
            return self.succeeds;
        }
    };
    WindowsConPty.resetForTest();
    installFakeBundledBackendForTest();
    const rejected: Creation = .{ .succeeds = false };
    try testing.expectError(error.CreatePseudoConsoleFailed, WindowsConPty.selectBackend(&rejected));
    try testing.expectEqual(ConPtySource.bundled, WindowsConPty.selected.load(.acquire).source);
    try testing.expect(!WindowsConPty.fallback_banner_pending.load(.acquire));

    const accepted: Creation = .{ .succeeds = true };
    try testing.expectEqual(ConPtySource.bundled, (try WindowsConPty.selectBackend(&accepted)).source);
    WindowsConPty.releaseBundledHpcon();
}

test "Windows ConPTY demotion never outruns a live bundled pseudo console" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    const original = try saveConPtyEnvForTest(testing.allocator);
    defer if (original) |value| testing.allocator.free(value);
    defer restoreConPtyEnvForTest(original);

    // A creation attempt with an injected outcome: the in-box backend always
    // succeeds, the bundled backend succeeds only for the designated winner.
    const Creation = struct {
        succeeds_on_bundled: bool,
        ready: ?*std.atomic.Value(u32) = null,
        chosen: ?ConPtySource = null,
        failure: ?WindowsConPty.SelectError = null,

        fn attempt(
            self: *const @This(),
            conpty: *const WindowsConPty.Functions,
        ) bool {
            // Widen the window the lock has to close.
            std.Thread.yield() catch {};
            return conpty.source == .inbox or self.succeeds_on_bundled;
        }

        fn run(self: *@This()) void {
            if (self.ready) |ready| {
                _ = ready.fetchAdd(1, .acq_rel);
                while (ready.load(.acquire) < 2) std.atomic.spinLoopHint();
            }
            if (WindowsConPty.selectBackend(self)) |backend| {
                self.chosen = backend.source;
            } else |err| {
                self.failure = err;
            }
        }
    };

    // A bundled success claims the process: a later bundled failure must fail
    // the open rather than demote past the live HPCON and split transports.
    WindowsConPty.resetForTest();
    installFakeBundledBackendForTest();
    var winner: Creation = .{ .succeeds_on_bundled = true };
    winner.run();
    var late: Creation = .{ .succeeds_on_bundled = false };
    late.run();
    try testing.expectEqual(ConPtySource.bundled, winner.chosen.?);
    try testing.expect(late.chosen == null);
    try testing.expectEqual(error.BundledConptyInconsistent, late.failure.?);
    try testing.expectEqual(
        ConPtySource.bundled,
        WindowsConPty.selected.load(.acquire).source,
    );
    try testing.expectEqual(@as(u32, 1), WindowsConPty.live_bundled_hpcons.load(.acquire));

    // Once the winner's pseudo console is closed no live handle remains, so
    // the very same failure now demotes the process instead of refusing.
    WindowsConPty.releaseBundledHpcon();
    try testing.expectEqual(@as(u32, 0), WindowsConPty.live_bundled_hpcons.load(.acquire));
    var after_close: Creation = .{ .succeeds_on_bundled = false };
    after_close.run();
    try testing.expectEqual(ConPtySource.inbox, after_close.chosen.?);
    try testing.expectEqual(
        ConPtySource.inbox,
        WindowsConPty.selected.load(.acquire).source,
    );
    try testing.expectEqual(error.CreateFailed, conPtyInfo().?.fallback.?);

    // A bundled failure that gets there first demotes the process, and every
    // later open — including one that would have succeeded on bundled — is
    // resolved to the in-box conhost inside the same critical section.
    WindowsConPty.resetForTest();
    installFakeBundledBackendForTest();
    var first_failure: Creation = .{ .succeeds_on_bundled = false };
    first_failure.run();
    var after_demotion: Creation = .{ .succeeds_on_bundled = true };
    after_demotion.run();
    try testing.expectEqual(ConPtySource.inbox, first_failure.chosen.?);
    try testing.expectEqual(ConPtySource.inbox, after_demotion.chosen.?);
    try testing.expectEqual(@as(u32, 0), WindowsConPty.live_bundled_hpcons.load(.acquire));

    // Racing opens must land on one of those two consistent outcomes; a live
    // bundled HPCON alongside an in-box selection is the state the lock
    // exists to make unreachable.
    WindowsConPty.resetForTest();
    installFakeBundledBackendForTest();
    var ready: std.atomic.Value(u32) = .init(0);
    var racing_success: Creation = .{ .succeeds_on_bundled = true, .ready = &ready };
    var racing_failure: Creation = .{ .succeeds_on_bundled = false, .ready = &ready };
    const success_thread = try std.Thread.spawn(.{}, Creation.run, .{&racing_success});
    const failure_thread = try std.Thread.spawn(.{}, Creation.run, .{&racing_failure});
    success_thread.join();
    failure_thread.join();

    const selection = WindowsConPty.selected.load(.acquire).source;
    if (WindowsConPty.live_bundled_hpcons.load(.acquire) != 0) {
        try testing.expectEqual(ConPtySource.bundled, selection);
        try testing.expectEqual(ConPtySource.bundled, racing_success.chosen.?);
        try testing.expect(racing_failure.chosen == null);
        try testing.expectEqual(error.BundledConptyInconsistent, racing_failure.failure.?);
    } else {
        try testing.expectEqual(ConPtySource.inbox, selection);
        try testing.expectEqual(ConPtySource.inbox, racing_success.chosen.?);
        try testing.expectEqual(ConPtySource.inbox, racing_failure.chosen.?);
    }
}

test "Windows ConPTY fallback names a missing or unloadable bundled pair" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", testing.allocator);
    defer testing.allocator.free(dir);

    // What a source build that could not download the pair runs into.
    try testing.expectError(error.NotFound, WindowsConPty.loadBundledFrom(dir));
    try testing.expectEqualStrings(
        "Using Windows' in-box console host because conpty.dll is not next to noctty.exe: colour queries, synchronized output, Kitty graphics and Sixel may not work.",
        conPtyFallbackBanner(error.NotFound),
    );

    // A conpty.dll that is there but does not load is not "missing".
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "conpty.dll", .data = "stale" });
    try testing.expectError(error.LoadFailed, WindowsConPty.loadBundledFrom(dir));
}

test "Windows ConPTY live bundled count follows real pseudo console open and close" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    const original = try saveConPtyEnvForTest(testing.allocator);
    defer if (original) |value| testing.allocator.free(value);
    defer restoreConPtyEnvForTest(original);

    // The fake bundled backend creates real pseudo consoles through kernel32
    // while reporting as bundled, so `open` and `deinit` exercise the exact
    // counting paths a real conpty.dll would.
    WindowsConPty.resetForTest();
    installFakeBundledBackendForTest();
    try testing.expectEqual(@as(u32, 0), WindowsConPty.live_bundled_hpcons.load(.acquire));

    var first = try WindowsPty.open(.{ .ws_row = 24, .ws_col = 80 }, .{});
    try testing.expectEqual(ConPtySource.bundled, first.control.pseudo_console.conpty.source);
    try testing.expectEqual(@as(u32, 1), WindowsConPty.live_bundled_hpcons.load(.acquire));
    var second = try WindowsPty.open(.{ .ws_row = 24, .ws_col = 80 }, .{});
    try testing.expectEqual(@as(u32, 2), WindowsConPty.live_bundled_hpcons.load(.acquire));

    first.deinit();
    try testing.expectEqual(@as(u32, 1), WindowsConPty.live_bundled_hpcons.load(.acquire));
    second.deinit();
    try testing.expectEqual(@as(u32, 0), WindowsConPty.live_bundled_hpcons.load(.acquire));

    // An adopted session owns no HPCON and must not touch the count.
    var signal_read: windows.HANDLE = undefined;
    var signal_write: windows.HANDLE = undefined;
    try testing.expect(windows.exp.kernel32.CreatePipe(&signal_read, &signal_write, null, 0) != windows.FALSE);
    defer _ = windows_ext.CloseHandle(signal_read);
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
    const current = std.os.windows.GetCurrentProcess();
    const server_process = try duplicate(current);
    const reference = try duplicate(current);
    var adopted = try WindowsPty.openAdopted(.{}, signal_write, server_process, reference);
    adopted.deinit();
    try testing.expectEqual(@as(u32, 0), WindowsConPty.live_bundled_hpcons.load(.acquire));
}

/// Stand-ins for the bundled exports: they record what they were given and
/// create real pseudo consoles through kernel32, always with flags 0, so a
/// test can see the flags noctty asked for without kernel32 judging them.
const RecordingConPty = struct {
    var create_flags: ?windows.DWORD = null;
    var clear_args: ?struct { handle: windows.HPCON, keep: windows_ext.BOOL } = null;
    var show_args: ?struct { handle: windows.HPCON, show: windows_ext.BOOL } = null;
    var reparent_args: ?struct { handle: windows.HPCON, owner: windows_ext.HWND } = null;
    var result: windows.HRESULT = windows.S_OK;

    fn create(
        size: windows.COORD,
        input: windows.HANDLE,
        output: windows.HANDLE,
        flags: windows.DWORD,
        handle: *windows.HPCON,
    ) callconv(.winapi) windows.HRESULT {
        create_flags = flags;
        return windows.exp.kernel32.CreatePseudoConsole(size, input, output, 0, handle);
    }

    fn clear(handle: windows.HPCON, keep: windows_ext.BOOL) callconv(.winapi) windows.HRESULT {
        clear_args = .{ .handle = handle, .keep = keep };
        return result;
    }

    fn showHide(handle: windows.HPCON, show: windows_ext.BOOL) callconv(.winapi) windows.HRESULT {
        show_args = .{ .handle = handle, .show = show };
        return result;
    }

    fn reparent(handle: windows.HPCON, owner: windows_ext.HWND) callconv(.winapi) windows.HRESULT {
        reparent_args = .{ .handle = handle, .owner = owner };
        return result;
    }

    fn install() void {
        installFakeBundledBackendForTest();
        WindowsConPty.bundled_functions.create = &create;
        WindowsConPty.bundled_functions.clear = &clear;
        WindowsConPty.bundled_functions.show_hide = &showHide;
        WindowsConPty.bundled_functions.reparent = &reparent;
        create_flags = null;
        clear_args = null;
        show_args = null;
        reparent_args = null;
        result = windows.S_OK;
    }
};

test "Windows ConPTY measures text the terminal's way, on the bundled backend only" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    const original = try saveConPtyEnvForTest(testing.allocator);
    defer if (original) |value| testing.allocator.free(value);
    defer restoreConPtyEnvForTest(original);

    WindowsConPty.resetForTest();
    RecordingConPty.install();
    {
        // `grapheme-width-method = legacy`.
        var pty = try WindowsPty.open(.{ .ws_row = 24, .ws_col = 80 }, .{ .text_measurement = .wcswidth });
        defer pty.deinit();
        try testing.expectEqual(@as(?windows.DWORD, windows_ext.PSEUDOCONSOLE_GLYPH_WIDTH_WCSWIDTH), RecordingConPty.create_flags);
    }
    {
        // The default keeps the flags it always had: ConPTY measures
        // graphemes unless told otherwise.
        var pty = try WindowsPty.open(.{ .ws_row = 24, .ws_col = 80 }, .{});
        defer pty.deinit();
        try testing.expectEqual(@as(?windows.DWORD, 0), RecordingConPty.create_flags);
    }

    // kernel32 is never handed a glyph width flag: it may not know it, and
    // a failed in-box creation fails the open.
    const inbox = WindowsConPty.inbox_functions;
    try testing.expectEqual(@as(windows.DWORD, 0), inbox.createFlags(.wcswidth));
    try testing.expectEqual(@as(windows.DWORD, 0), inbox.createFlags(.graphemes));
}

test "Windows ConPTY optional exports reach the creating backend and are skipped when missing" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    const original = try saveConPtyEnvForTest(testing.allocator);
    defer if (original) |value| testing.allocator.free(value);
    defer restoreConPtyEnvForTest(original);

    const owner: windows_ext.HWND = @ptrFromInt(0x1234);

    WindowsConPty.resetForTest();
    RecordingConPty.install();
    {
        // A host that is not shown (no such window) owns a hidden console.
        var pty = try WindowsPty.open(.{ .ws_row = 24, .ws_col = 80 }, .{ .console_owner = owner });
        defer pty.deinit();
        try testing.expectEqual(owner, (RecordingConPty.reparent_args orelse return error.OwnerNotSetAtOpen).owner);
        try testing.expect(RecordingConPty.show_args == null);
    }
    {
        // The hosting window is set before `open` returns, so before any
        // child can start and ask for it. The desktop window is always shown.
        const shown_owner = user32.GetDesktopWindow();
        var pty = try WindowsPty.open(.{ .ws_row = 24, .ws_col = 80 }, .{ .console_owner = shown_owner });
        defer pty.deinit();
        const handle = pty.pseudoConsole().?;
        try testing.expect(pty.hasSynchronizedClear());
        const created_owned = RecordingConPty.reparent_args orelse return error.OwnerNotSetAtOpen;
        try testing.expectEqual(handle, created_owned.handle);
        try testing.expectEqual(shown_owner, created_owned.owner);
        const created_shown = RecordingConPty.show_args orelse return error.VisibilityNotSetAtOpen;
        try testing.expectEqual(handle, created_shown.handle);
        try testing.expectEqual(@as(windows_ext.BOOL, 1), created_shown.show);

        try pty.clearPseudoConsole(true);
        const kept = RecordingConPty.clear_args orelse return error.ClearNotForwarded;
        try testing.expectEqual(handle, kept.handle);
        try testing.expectEqual(@as(windows_ext.BOOL, 1), kept.keep);
        try pty.clearPseudoConsole(false);
        try testing.expectEqual(@as(windows_ext.BOOL, 0), RecordingConPty.clear_args.?.keep);

        try pty.showPseudoConsole(false);
        const shown = RecordingConPty.show_args orelse return error.ShowHideNotForwarded;
        try testing.expectEqual(handle, shown.handle);
        try testing.expectEqual(@as(windows_ext.BOOL, 0), shown.show);

        try pty.reparentPseudoConsole(owner);
        const owned = RecordingConPty.reparent_args orelse return error.ReparentNotForwarded;
        try testing.expectEqual(handle, owned.handle);
        try testing.expectEqual(owner, owned.owner);

        // A signal ConPTY could not deliver is reported, not hidden.
        RecordingConPty.result = @bitCast(@as(u32, 0x80004005)); // E_FAIL
        try testing.expectError(error.SignalFailed, pty.clearPseudoConsole(true));
        try testing.expectError(error.SignalFailed, pty.showPseudoConsole(true));
        try testing.expectError(error.SignalFailed, pty.reparentPseudoConsole(owner));
    }

    // The in-box conhost has none of them: every call is a no-op.
    WindowsConPty.resetForTest();
    try testing.expectEqual(@as(c_int, 0), internal_os.setenv("NOCTTY_CONPTY", "inbox"));
    {
        var pty = try WindowsPty.open(.{ .ws_row = 24, .ws_col = 80 }, .{ .text_measurement = .wcswidth });
        defer pty.deinit();
        try testing.expectEqual(ConPtySource.inbox, pty.control.pseudo_console.conpty.source);
        try testing.expect(!pty.hasSynchronizedClear());
        try pty.clearPseudoConsole(true);
        try pty.showPseudoConsole(true);
        try pty.reparentPseudoConsole(owner);
    }

    // Nor does an adopted session get them: an OpenConsole that does not
    // know a signal ends the session, so nothing reaches its signal pipe.
    var signal_read: windows.HANDLE = undefined;
    var signal_write: windows.HANDLE = undefined;
    try testing.expect(windows.exp.kernel32.CreatePipe(&signal_read, &signal_write, null, 0) != windows.FALSE);
    defer _ = windows_ext.CloseHandle(signal_read);
    var adopted = handoffPtyForTest(signal_write);
    defer adopted.closeAdoptedSignal();
    try testing.expect(!adopted.hasSynchronizedClear());
    try adopted.clearPseudoConsole(true);
    try adopted.showPseudoConsole(true);
    try adopted.reparentPseudoConsole(owner);
    var available: windows.DWORD = 0;
    try testing.expect(windows.exp.kernel32.PeekNamedPipe(signal_read, null, 0, null, &available, null) != windows.FALSE);
    try testing.expectEqual(@as(windows.DWORD, 0), available);
}

test "Windows ConPTY bundled loader rejects a DLL without create symbol" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    WindowsConPty.resetForTest();
    defer WindowsConPty.resetForTest();

    // The pair goes in a directory of the test's own, not beside the test
    // executable: `-Dtest-shards` runs several processes of that executable
    // at once, and a sibling shard opening a pseudo console would load the
    // stand-in (and keep the cleanup from deleting a mapped image).
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", testing.allocator);
    defer testing.allocator.free(dir);
    const conpty_path = try std.fs.path.join(testing.allocator, &.{ dir, "conpty.dll" });
    defer testing.allocator.free(conpty_path);
    const open_console_path = try std.fs.path.join(testing.allocator, &.{ dir, "OpenConsole.exe" });
    defer testing.allocator.free(open_console_path);

    const system_root = try testing.environ.getAlloc(testing.allocator, "SystemRoot");
    defer testing.allocator.free(system_root);
    const known_bad = try std.fs.path.join(testing.allocator, &.{ system_root, "System32", "version.dll" });
    defer testing.allocator.free(known_bad);
    try std.Io.Dir.copyFileAbsolute(known_bad, conpty_path, testing.io, .{});

    // A companion that is there but cannot be read is not "missing".
    try testing.expectError(error.OpenConsoleMissing, WindowsConPty.loadBundledFrom(dir));
    try tmp.dir.createDirPath(testing.io, "OpenConsole.exe");
    try testing.expectError(error.OpenConsoleUnreadable, WindowsConPty.loadBundledFrom(dir));
    try tmp.dir.deleteDir(testing.io, "OpenConsole.exe");

    try std.Io.Dir.copyFileAbsolute(known_bad, open_console_path, testing.io, .{});

    try testing.expectError(error.CreateSymbolMissing, WindowsConPty.loadBundledFrom(dir));
}

test {
    const testing = std.testing;
    var ws: winsize = .{
        .ws_row = 50,
        .ws_col = 80,
        .ws_xpixel = 1,
        .ws_ypixel = 1,
    };

    var pty = try Pty.open(ws, .{});
    defer pty.deinit();

    // Initialize size should match what we gave it
    try testing.expectEqual(ws, try pty.getSize());

    // Can set and read new sizes
    ws.ws_row *= 2;
    try pty.setSize(ws);
    try testing.expectEqual(ws, try pty.getSize());

    switch (builtin.target.os.tag) {
        .freebsd => try testing.expect(std.mem.startsWith(u8, pty.getProcessInfo(.tty_name).?, "/dev/")),
        .linux => try testing.expect(std.mem.startsWith(u8, pty.getProcessInfo(.tty_name).?, "/dev/pts/")),
        .macos => try testing.expect(std.mem.startsWith(u8, pty.getProcessInfo(.tty_name).?, "/dev/")),
        else => try testing.expect(pty.getProcessInfo(.tty_name) == null),
    }
}
