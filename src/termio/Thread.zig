//! Represents the "writer" thread for terminal IO. The reader side is
//! handled by the Termio struct itself and dependent on the underlying
//! implementation (i.e. if its a pty, manual, etc.).
//!
//! The writer thread does handle writing bytes to the pty but also handles
//! different events such as starting synchronized output, changing some
//! modes (like linefeed), etc. The goal is to offload as much from the
//! reader thread as possible since it is the hot path in parsing VT
//! sequences and updating terminal state.
//!
//! This thread state can only be used by one thread at a time.
pub const Thread = @This();

const std = @import("std");
const ArenaAllocator = std.heap.ArenaAllocator;
const builtin = @import("builtin");
const global = @import("../global.zig");
const xev = global.xev;
const crash = @import("../crash/main.zig");
const internal_os = @import("../os/main.zig");
const termio = @import("../termio.zig");
const renderer = @import("../renderer.zig");
const thread_role = @import("../sync/thread_role.zig");

const Allocator = std.mem.Allocator;
const log = std.log.scoped(.io_thread);
const darwin = if (builtin.os.tag.isDarwin()) struct {
    fn setThreadName(name: [*:0]const u8) void {
        internal_os.macos.pthread_setname_np(name);
    }
} else struct {
    fn setThreadName(_: [*:0]const u8) void {}
};

/// This stores the information that is coalesced.
const Coalesce = struct {
    /// The number of milliseconds to coalesce certain messages like resize for.
    /// Not all message types are coalesced.
    const min_ms = 25;

    resize: ?renderer.Size = null,
};

/// The number of milliseconds before we reset the synchronized output flag
/// if the running program hasn't already.
const sync_reset_ms = 1000;

/// The number of milliseconds between each movement during selection scrolling.
const selection_scroll_ms = 15;

/// Allocator used for some state
alloc: std.mem.Allocator,

/// The main event loop for the thread. The user data of this loop
/// is always the allocator used to create the loop. This is a convenience
/// so that users of the loop always have an allocator.
loop: xev.Loop,

/// The completion to use for the wakeup async handle that is present
/// on the termio.Writer.
wakeup_c: xev.Completion = .{},

/// This can be used to stop the thread on the next loop iteration.
stop: xev.Async,
stop_c: xev.Completion = .{},

/// This is used for timer-based selection scrolling.
scroll: xev.Timer,
scroll_c: xev.Completion = .{},
scroll_active: bool = false,

/// This is used to coalesce resize events.
coalesce: xev.Timer,
coalesce_c: xev.Completion = .{},
coalesce_cancel_c: xev.Completion = .{},
coalesce_data: Coalesce = .{},

/// This timer is used to reset synchronized output modes so that
/// the terminal doesn't freeze with a bad actor.
sync_reset: xev.Timer,
sync_reset_c: xev.Completion = .{},
sync_reset_cancel_c: xev.Completion = .{},

flags: packed struct {
    /// This is set to true only when an abnormal exit is detected. It
    /// tells our mailbox system to drain and ignore all messages.
    drain: bool = false,

    /// True if linefeed mode is enabled. This is duplicated here so that the
    /// write thread doesn't need to grab a lock to check this on every write.
    linefeed_mode: bool = false,

    /// This is true when the inspector is active.
    has_inspector: bool = false,
} = .{},

/// The relock tests' hook (`DrainHook`), in test builds only; only
/// `drainForTest` sets it.
drain_hook: if (builtin.is_test) ?*DrainHook else void = if (builtin.is_test) null else {},

/// The relock tests' hook (PLAN.md §2.7 acceptance test 7, §19.6), in test
/// builds only: a drain takes and releases the renderer-state mutex once,
/// before its first pop. A sender that found the mailbox full dropped that
/// mutex before it waits for room (`Mailbox.send`), and the pop that makes
/// its room comes after the hook, so the hook's acquisition falls inside
/// that dropped window every time: a test that reads `count` at least 1 once
/// its send has returned knows the send let the IO thread take the mutex.
pub const DrainHook = struct {
    /// The drains that took and released the mutex.
    count: std.atomic.Value(u32) = .init(0),
};

/// Initialize the thread. This does not START the thread. This only sets
/// up all the internal state necessary prior to starting the thread. It
/// is up to the caller to start the thread with the threadMain entrypoint.
pub fn init(
    alloc: Allocator,
) !Thread {
    // Create our event loop.
    var loop = try xev.Loop.init(.{});
    errdefer loop.deinit();

    // This async handle is used to stop the loop and force the thread to end.
    var stop_h = try xev.Async.init();
    errdefer stop_h.deinit();

    // This timer is used for selection scrolling.
    var scroll_h = try xev.Timer.init();
    errdefer scroll_h.deinit();

    // This timer is used to coalesce resize events.
    var coalesce_h = try xev.Timer.init();
    errdefer coalesce_h.deinit();

    // This timer is used to reset synchronized output modes.
    var sync_reset_h = try xev.Timer.init();
    errdefer sync_reset_h.deinit();

    return Thread{
        .alloc = alloc,
        .loop = loop,
        .stop = stop_h,
        .scroll = scroll_h,
        .coalesce = coalesce_h,
        .sync_reset = sync_reset_h,
    };
}

/// Clean up the thread. This is only safe to call once the thread
/// completes executing; the caller must join prior to this.
pub fn deinit(self: *Thread) void {
    self.scroll.deinit();
    self.coalesce.deinit();
    self.sync_reset.deinit();
    self.stop.deinit();
    self.loop.deinit();
}

fn writeCommandError(
    alloc: Allocator,
    io: *termio.Termio,
    err: anyerror,
    cause: ?anyerror,
    heading: []const u8,
    detail: []const u8,
) void {
    const command = std.mem.join(alloc, " ", switch (io.backend) {
        .exec => |*exec| exec.subprocess.args,
    }) catch "<command unavailable>";
    const error_heading = if (cause != null)
        "error starting IO thread"
    else
        "error in IO thread";
    const cause_suffix = if (cause) |value|
        std.fmt.allocPrint(alloc, " (cause: {})", .{value}) catch
            " (underlying error unavailable)"
    else
        "";
    const str = std.fmt.allocPrint(
        alloc,
        \\{s}: {}{s}
        \\
        \\{s}
        \\
        \\{s}
        \\
        \\{s}
        \\If this looks like a bug, please report it.
        \\
        \\This terminal is non-functional. Please close it and try again.
    ,
        .{ error_heading, err, cause_suffix, heading, command, detail },
    ) catch
        \\Out of memory. This terminal is non-functional. Please close it and try again.
    ;

    const t = io.renderer_state.terminal;
    t.eraseDisplay(.complete, false);
    t.printString(str) catch {};
}

/// The main entrypoint for the thread.
pub fn threadMain(self: *Thread, io: *termio.Termio) void {
    // The IO thread's role, for its mailbox handlers and the error screen
    // below, which take the renderer-state mutex (PLAN.md §2.7 RQ5).
    const role = thread_role.enter(.termio);
    defer role.exit();

    // Call child function so we can use errors...
    self.threadMain_(io) catch |err| {
        log.warn("error in io thread err={}", .{err});

        // Register this before the cleanup defers below so the terminal mutex
        // is released before the renderer wakes and reads the error surface.
        defer io.renderer_wakeup.notify() catch |notify_err| {
            log.warn("failed to render io thread error err={}", .{notify_err});
        };

        // Use an arena to simplify memory management below
        var arena = ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const alloc = arena.allocator();

        // If there is an error, we replace our terminal screen with
        // the error message. It might be better in the future to send
        // the error to the surface thread and let the apprt deal with it
        // in some way but this works for now. Without this, the user would
        // just see a blank terminal window.
        io.renderer_state.mutex.lockUncancelable();
        defer io.renderer_state.mutex.unlock();
        const t = io.renderer_state.terminal;

        // Hide the cursor
        t.modes.set(.cursor_visible, false);

        // This is weird but just ensures that no matter what our underlying
        // implementation we have the errors below. For example, Windows doesn't
        // have "OpenptyFailed".
        const Err = @TypeOf(err) || error{
            OpenptyFailed,
            BundledConptyInconsistent,
            InputNotFound,
            InputFailed,
        };

        switch (@as(Err, @errorCast(err))) {
            error.OpenptyFailed => {
                const str =
                    \\Your system cannot allocate any more pty devices.
                    \\
                    \\Ghostty requires a pty device to launch a new terminal.
                    \\This error is usually due to having too many terminal
                    \\windows open or having another program that is using too
                    \\many pty devices.
                    \\
                    \\Please free up some pty devices and try again.
                ;

                t.eraseDisplay(.complete, false);
                t.printString(str) catch {};
            },

            error.BundledConptyInconsistent => {
                const str =
                    \\The bundled ConPTY (conpty.dll next to noctty.exe) could not
                    \\create a pseudo console for this terminal.
                    \\
                    \\Other terminals in this process are still running on the
                    \\bundled ConPTY, so noctty refused to fall back to the in-box
                    \\conhost for just this one: mixing the two implementations in
                    \\one process is not supported.
                    \\
                    \\Close the other terminals and open a new one to allow the
                    \\fallback, or restart noctty with NOCTTY_CONPTY=inbox.
                    \\
                    \\This terminal is non-functional. Please close it and try again.
                ;

                t.eraseDisplay(.complete, false);
                t.printString(str) catch {};
            },

            error.InputNotFound,
            error.InputFailed,
            => {
                const str =
                    \\A configured `input` path was not found, was not readable,
                    \\was too large, or the underlying pty failed to accept
                    \\the write.
                    \\
                    \\Ghostty can't continue since it can't guarantee that
                    \\initial terminal state will be as desired. Please review
                    \\the value of `input` in your configuration file and
                    \\ensure that all the path values exist and are readable.
                ;

                t.eraseDisplay(.complete, false);
                t.printString(str) catch {};
            },

            error.ProcessNotStarted => {
                const cause = switch (io.backend) {
                    .exec => |*exec| exec.process_start_error,
                } orelse err;
                writeCommandError(
                    alloc,
                    io,
                    err,
                    cause,
                    "noctty failed to launch the requested command:",
                    \\No child process was created, so there is no exit code.
                    \\
                    \\The underlying shell or command was unable to be started.
                    \\Check the reported cause above; common causes include a
                    \\missing, inaccessible, or invalid executable.
                    ,
                );
            },

            error.ProcessStartedThenFailed => {
                const cause = switch (io.backend) {
                    .exec => |*exec| exec.process_start_error,
                } orelse err;
                writeCommandError(
                    alloc,
                    io,
                    err,
                    cause,
                    "noctty failed to launch the requested command:",
                    \\The child process was created, but noctty could not
                    \\finish launching it. Depending on the cause above, the
                    \\child either exited on its own during launch setup or
                    \\cleanup attempted to stop it, so no exit code is
                    \\reported for it here.
                    \\
                    \\This happens during the post-creation launch steps, so a
                    \\common cause is the optional Windows Job Object limits
                    \\failing to apply.
                    ,
                );
            },

            else => {
                writeCommandError(
                    alloc,
                    io,
                    err,
                    null,
                    "noctty encountered an IO-thread failure while running the requested command:",
                    "The command or its terminal IO could not continue.",
                );
            },
        }
    };

    // If our loop is not stopped, then we need to keep running so that
    // messages are drained and we can wait for the surface to send a stop
    // message.
    if (!self.loop.stopped()) {
        log.warn("abrupt io thread exit detected, starting xev to drain mailbox", .{});
        defer log.debug("io thread fully exiting after abnormal failure", .{});
        self.flags.drain = true;
        self.loop.run(.until_done) catch |err| {
            log.err("failed to start xev loop for draining err={}", .{err});
        };
    }
}

fn threadMain_(self: *Thread, io: *termio.Termio) !void {
    defer log.debug("IO thread exited", .{});

    // Publish the worker's own startup before backend initialization can
    // spawn the reader thread and publish its later benchmark stage.
    io.surface_mailbox.surface.noteBenchmarkIoThreadStarted();

    // Right now, on Darwin, `std.Thread.setName` can only name the current
    // thread, and we have no way to get the current thread from within it,
    // so instead we use this code to name the thread instead.
    if (builtin.os.tag.isDarwin()) {
        darwin.setThreadName("io");
    }

    // Setup our crash metadata
    crash.sentry.thread_state = .{
        .type = .io,
        .surface = io.surface_mailbox.surface,
    };
    defer crash.sentry.thread_state = null;

    // Get the mailbox. This must be an SPSC mailbox for threading.
    const mailbox = switch (io.mailbox) {
        .spsc => |*v| v,
        // else => return error.TermioUnsupportedMailbox,
    };

    // This is the data sent to xev callbacks. We want a pointer to both
    // ourselves and the thread data so we can thread that through (pun intended).
    var cb: CallbackData = .{ .self = self, .io = io };

    // Run our thread start/end callbacks. This allows the implementation
    // to hook into the event loop as needed. The thread data is created
    // on the stack here so that it has a stable pointer throughout the
    // lifetime of the thread.
    try io.threadEnter(self, &cb.data);
    defer cb.data.deinit();
    defer io.threadExit(&cb.data);

    // Start the async handlers.
    mailbox.wakeup.wait(&self.loop, &self.wakeup_c, CallbackData, &cb, wakeupCallback);
    self.stop.wait(&self.loop, &self.stop_c, CallbackData, &cb, stopCallback);

    // Run
    log.debug("starting IO thread", .{});
    defer log.debug("starting IO thread shutdown", .{});
    try self.loop.run(.until_done);
}

/// This is the data passed to xev callbacks on the thread.
const CallbackData = struct {
    self: *Thread,
    io: *termio.Termio,
    data: termio.Termio.ThreadData = undefined,
};

/// Drain the mailbox, handling all the messages in our terminal implementation.
fn drainMailbox(
    self: *Thread,
    cb: *CallbackData,
) !void {
    // We assert when starting the thread that this is the state
    const mailbox = cb.io.mailbox.spsc.queue;
    const io = cb.io;
    const data = &cb.data;

    // If we're draining, we just drain the mailbox and return.
    if (self.flags.drain) {
        while (mailbox.pop(global.io())) |message| message.deinit();
        return;
    }

    // The relock tests' hook (test builds only, `DrainHook`): before the
    // pop that makes a waiting sender's room.
    if (comptime builtin.is_test) {
        if (self.drain_hook) |hook| {
            io.renderer_state.mutex.lockUncancelable();
            io.renderer_state.mutex.unlock();
            _ = hook.count.fetchAdd(1, .release);
        }
    }

    // This holds the mailbox lock for the duration of the drain. The
    // expectation is that all our message handlers will be non-blocking
    // ENOUGH to not mess up throughput on producers.
    var redraw: bool = false;
    while (mailbox.pop(global.io())) |message| {
        if (messageNeedsRedraw(message)) redraw = true;

        log.debug("mailbox message={s}", .{@tagName(message)});
        switch (message) {
            .color_scheme_report => |v| try io.colorSchemeReport(data, v.force),
            .visibility_report => |v| try io.visibilityReport(
                data,
                v.visible,
                v.force,
            ),
            .crash => @panic("crash request, crashing intentionally"),
            .change_config => |config| {
                defer config.alloc.destroy(config.ptr);
                try io.changeConfig(data, config.ptr);
            },
            .inspector => |v| self.flags.has_inspector = v,
            .resize => |v| self.handleResize(cb, v),
            .size_report => |v| try io.sizeReport(data, v),
            .clear_screen => |v| try io.clearScreen(data, v.history),
            .scroll_viewport => |v| io.scrollViewport(v),
            .selection_scroll => |v| {
                if (v) {
                    self.startScrollTimer(cb);
                } else {
                    self.stopScrollTimer();
                }
            },
            .jump_to_prompt => |v| try io.jumpToPrompt(v),
            .kitty_clipboard_grant_read => |v| {
                defer v.alloc.free(v.pw);
                try io.kittyClipboardGrant(v.pw, .read);
            },
            .kitty_clipboard_grant_write => |v| {
                defer v.alloc.free(v.pw);
                try io.kittyClipboardGrant(v.pw, .write);
            },
            .start_synchronized_output => self.startSynchronizedOutput(cb),
            .linefeed_mode => |v| self.flags.linefeed_mode = v,
            .focused => |v| try io.focusGained(data, v),
            .pty_visibility => |v| io.ptyVisibility(v) catch |err| {
                // The console host can close its signal pipe during teardown.
                // Keep draining input and shutdown messages in that case.
                log.warn("pty visibility signal failed err={}", .{err});
            },
            .pty_clear => |v| io.ptyClear(v.keep_cursor_row),
            .pty_owner => |v| io.ptyOwner(v) catch |err| {
                log.warn("pty owner signal failed err={}", .{err});
            },
            .write_small => |v| try io.queueWrite(
                data,
                v.data[0..v.len],
                self.flags.linefeed_mode,
            ),
            .write_stable => |v| try io.queueWrite(
                data,
                v,
                self.flags.linefeed_mode,
            ),
            .write_alloc => |v| {
                defer v.alloc.free(v.data);
                try io.queueWrite(
                    data,
                    v.data,
                    self.flags.linefeed_mode,
                );
            },
        }
    }

    // Trigger a redraw after we've drained so we don't waste cyces
    // messaging a redraw.
    if (redraw) {
        try io.renderer_wakeup.notify();
    }
}

/// The relock tests' IO thread (PLAN.md §2.7 acceptance test 7, §19.6), in
/// test builds only: one drain of `mailbox` on the calling thread, as the IO
/// thread's wakeup runs `drainMailbox`, with `hook` armed. The termio it
/// drains for holds only what the drain and its handlers read: `state`, an
/// exec backend whose process has exited, so a queued pty write is dropped
/// (`Exec.queueWrite`), and a renderer wakeup of its own. The caller enters
/// `.termio` first, as `threadMain` does (RQ9).
///
/// `state` is the renderer state, typed through the field it fills: the
/// static gate reads a file that spells a word another file declares as a
/// type, or that file's stem, comments included, as naming that file, so
/// the type's own name here gave this file's `stopCallback` a false caller
/// edge to the search thread's reviewed `stop` row.
pub fn drainForTest(
    mailbox: *termio.Mailbox,
    state: @FieldType(termio.Termio, "renderer_state"),
    hook: *DrainHook,
) !void {
    if (comptime !builtin.is_test) @compileError("drainForTest is the relock tests' seam");
    var wakeup = try xev.Async.init();
    defer wakeup.deinit();
    var io: termio.Termio = undefined;
    // The queue alone: the drain never notifies, and the senders use
    // `mailbox`'s own wakeup meanwhile.
    io.mailbox = .{ .spsc = .{ .queue = mailbox.spsc.queue, .wakeup = undefined } };
    io.renderer_state = state;
    io.renderer_wakeup = &wakeup;
    io.backend = .{ .exec = undefined };
    var thread: Thread = undefined;
    thread.flags = .{};
    thread.drain_hook = hook;
    var cb: CallbackData = .{ .self = &thread, .io = &io };
    cb.data.backend = .{ .exec = undefined };
    cb.data.backend.exec.exited = true;
    try thread.drainMailbox(&cb);
}

/// Whether handling `message` can change what the renderer draws.
///
/// A pty write changes nothing on screen: whatever the child echoes back
/// arrives as output, which wakes the renderer itself, and a caller that
/// changes the screen before writing (a typed key scrolling to the bottom,
/// a reported click dropping the selection) queues its own render. Since
/// Win32 input mode (#335) every key release and modifier press writes a
/// record, and waking the renderer for those presented one extra,
/// unchanged frame per keystroke on the UI thread.
fn messageNeedsRedraw(message: termio.Message) bool {
    return switch (message) {
        .write_small, .write_stable, .write_alloc, .pty_visibility, .pty_clear, .pty_owner => false,
        else => true,
    };
}

test "termio pty writes do not ask the renderer for a frame" {
    const testing = std.testing;
    var empty: [0]u8 = .{};
    try testing.expect(!messageNeedsRedraw(.{ .write_small = .{} }));
    try testing.expect(!messageNeedsRedraw(.{ .pty_visibility = true }));
    try testing.expect(!messageNeedsRedraw(.{ .pty_visibility = false }));
    try testing.expect(!messageNeedsRedraw(.{ .pty_clear = .{ .keep_cursor_row = false } }));
    try testing.expect(!messageNeedsRedraw(.{ .pty_owner = 1 }));
    try testing.expect(!messageNeedsRedraw(.{ .write_stable = "\x1b[65;30;97;0;0;1_" }));
    try testing.expect(!messageNeedsRedraw(.{ .write_alloc = .{
        .alloc = testing.allocator,
        .data = &empty,
    } }));

    try testing.expect(messageNeedsRedraw(.{ .clear_screen = .{ .history = false } }));
    try testing.expect(messageNeedsRedraw(.{ .scroll_viewport = .{ .bottom = {} } }));
    try testing.expect(messageNeedsRedraw(.{ .jump_to_prompt = -1 }));
    try testing.expect(messageNeedsRedraw(.{ .focused = true }));
}

fn startSynchronizedOutput(self: *Thread, cb: *CallbackData) void {
    self.sync_reset.reset(
        &self.loop,
        &self.sync_reset_c,
        &self.sync_reset_cancel_c,
        sync_reset_ms,
        CallbackData,
        cb,
        syncResetCallback,
    );
}

fn handleResize(self: *Thread, cb: *CallbackData, resize: renderer.Size) void {
    self.coalesce_data.resize = resize;

    // If the timer is already active we just return. In the future we want
    // to reset the timer up to a maximum wait time but for now this ensures
    // relatively smooth resizing.
    if (self.coalesce_c.state() == .active) return;

    self.coalesce.reset(
        &self.loop,
        &self.coalesce_c,
        &self.coalesce_cancel_c,
        Coalesce.min_ms,
        CallbackData,
        cb,
        coalesceCallback,
    );
}

fn syncResetCallback(
    cb_: ?*CallbackData,
    _: *xev.Loop,
    _: *xev.Completion,
    r: xev.Timer.RunError!void,
) xev.CallbackAction {
    _ = r catch |err| switch (err) {
        error.Canceled => {},
        else => {
            log.warn("error during sync reset callback err={}", .{err});
            return .disarm;
        },
    };

    const cb = cb_ orelse return .disarm;
    cb.io.resetSynchronizedOutput();
    return .disarm;
}

fn coalesceCallback(
    cb_: ?*CallbackData,
    _: *xev.Loop,
    _: *xev.Completion,
    r: xev.Timer.RunError!void,
) xev.CallbackAction {
    _ = r catch |err| switch (err) {
        error.Canceled => {},
        else => {
            log.warn("error during coalesce callback err={}", .{err});
            return .disarm;
        },
    };

    const cb = cb_ orelse return .disarm;

    if (cb.self.coalesce_data.resize) |v| {
        cb.self.coalesce_data.resize = null;
        cb.io.resize(&cb.data, v) catch |err| {
            log.warn("error during resize err={}", .{err});
        };
    }

    return .disarm;
}

fn wakeupCallback(
    cb_: ?*CallbackData,
    _: *xev.Loop,
    _: *xev.Completion,
    r: xev.Async.WaitError!void,
) xev.CallbackAction {
    _ = r catch |err| {
        log.err("error in wakeup err={}", .{err});
        return .rearm;
    };

    // When we wake up, we check the mailbox. Mailbox producers should
    // wake up our thread after publishing.
    const cb = cb_ orelse return .rearm;
    cb.self.drainMailbox(cb) catch |err|
        log.err("error draining mailbox err={}", .{err});

    return .rearm;
}

fn stopCallback(
    cb_: ?*CallbackData,
    _: *xev.Loop,
    _: *xev.Completion,
    r: xev.Async.WaitError!void,
) xev.CallbackAction {
    _ = r catch unreachable;
    cb_.?.self.loop.stop();
    return .disarm;
}

fn startScrollTimer(self: *Thread, cb: *CallbackData) void {
    self.scroll_active = true;

    switch (self.scroll_c.state()) {
        // If it is already active, e.g. startScrollTimer is called multiple
        // times, then we just return. We can't simply check `scroll_active`
        // because its possible that `stopScrollTimer` was called but there
        // was no loop tick between then and now to halt out completion.
        .active => return,

        // If the completion is not active then we need to start it.
        .dead => self.scroll.run(
            &self.loop,
            &self.scroll_c,
            selection_scroll_ms,
            CallbackData,
            cb,
            selectionScrollCallback,
        ),
    }
}

fn stopScrollTimer(self: *Thread) void {
    // This will stop the scrolling on the next iteration.
    self.scroll_active = false;
}

fn selectionScrollCallback(
    cb_: ?*CallbackData,
    _: *xev.Loop,
    _: *xev.Completion,
    r: xev.Timer.RunError!void,
) xev.CallbackAction {
    _ = r catch |err| switch (err) {
        error.Canceled => return .disarm,
        else => {
            log.warn("error during selection scroll callback err={}", .{err});
            return .disarm;
        },
    };

    const cb = cb_ orelse return .disarm;
    const self = cb.self;

    if (postSelectionScrollTick(cb.io.surface_mailbox, self.scroll_active)) self.scroll.run(
        &self.loop,
        &self.scroll_c,
        selection_scroll_ms,
        CallbackData,
        cb,
        selectionScrollCallback,
    );

    return .disarm;
}

/// The last tick releases the UI's active flag. Retry it at the normal
/// interval if the queue was full, or a later drag may never restart.
fn postSelectionScrollTick(mailbox: @import("../Surface.zig").Mailbox, active: bool) bool {
    const queued = mailbox.push(.{ .selection_scroll_tick = active }, .instant);
    return active or queued == 0;
}

test "selection scroll retries a full mailbox on stop and can restart" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const rt_app = try alloc.create(@import("../apprt.zig").App);
    defer alloc.destroy(rt_app);
    rt_app.ui_thread_id = 0;
    const surface = try alloc.create(@import("../Surface.zig"));
    defer alloc.destroy(surface);
    surface.id = 1;
    const queue = try @import("../App.zig").Mailbox.Queue.create(alloc);
    defer queue.destroy(alloc);
    const mailbox: @import("../Surface.zig").Mailbox = .{
        .surface = surface,
        .app = .{ .rt_app = rt_app, .mailbox = queue },
    };
    while (queue.push(testing.io, .quit, .instant) != 0) {}
    try testing.expect(postSelectionScrollTick(mailbox, false));
    while (queue.pop(testing.io)) |msg| try testing.expect(msg == .quit);
    try testing.expect(!postSelectionScrollTick(mailbox, false));
    try testing.expect(postSelectionScrollTick(mailbox, true));
    for ([_]bool{ false, true }) |active| {
        const msg = queue.pop(testing.io) orelse return error.MissingScrollTick;
        try testing.expectEqual(active, msg.surface_message.message.selection_scroll_tick);
    }
    try testing.expect(queue.pop(testing.io) == null);
}
