//! App is the primary GUI application for ghostty. This builds the window,
//! sets up the renderer, etc. The primary run loop is started by calling
//! the "run" function.
const App = @This();

const std = @import("std");
const builtin = @import("builtin");
const assert = @import("quirks.zig").inlineAssert;
const Allocator = std.mem.Allocator;
const apprt = @import("apprt.zig");
const Surface = @import("Surface.zig");
const input = @import("input.zig");
const configpkg = @import("config.zig");
const Config = configpkg.Config;
const BlockingQueue = @import("datastruct/main.zig").BlockingQueue;
const renderer = @import("renderer.zig");
const font = @import("font/main.zig");
const global = @import("global.zig");

const log = std.log.scoped(.app);

const SurfaceList = std.ArrayListUnmanaged(*apprt.Surface);

/// General purpose allocator
alloc: Allocator,

/// The list of surfaces that are currently active.
surfaces: SurfaceList,

/// This is true if the app that Ghostty is in is focused. This may
/// mean that no surfaces (terminals) are focused but the app is still
/// focused, i.e. may an about window. On macOS, this concept is known
/// as the "active" app while focused windows are known as the
/// "main" window.
///
/// This is used to determine if keyboard shortcuts that are non-global
/// should be processed. If the app is not focused, then we don't want
/// to process keyboard shortcuts that are not global.
///
/// This defaults to true since we assume that the app is focused when
/// Ghostty is initialized but a well behaved apprt should call
/// focusEvent to set this to the correct value right away.
focused: bool = true,

/// The last focused surface. This surface may not be valid;
/// you must always call hasSurface to validate it.
focused_surface: ?*Surface = null,

/// The mailbox that can be used to send this thread messages. Note
/// this is a blocking queue so if it is full you will get errors (or block).
mailbox: Mailbox.Queue,

/// UI-owned, like the per-surface renderer health slots. A closed surface
/// automatically drops its pending notification when it leaves the list.
renderer_health_pending: bool = false,
renderer_health_next: usize = 0,

/// Messages that cannot run while a native modal loop has runtime frames
/// on the stack. These retain ownership until the next ordinary tick.
modal_mailbox: ModalMailbox = .{},
outer_tick_active: bool = false,
modal_tick_active: bool = false,

/// The set of font GroupCache instances shared by surfaces with the
/// same font configuration.
font_grid_set: font.SharedGridSet,

/// The app-scoped render device, shared by the renderers of all surfaces.
device: ?*renderer.Device,

// Used to rate limit desktop notifications. Some platforms (notably macOS) will
// run out of resources if desktop notifications are sent too fast and the OS
// will kill Ghostty.
last_notification_time: ?std.Io.Timestamp = null,
last_notification_digest: u64 = 0,

/// The conditional state of the configuration. See the equivalent field
/// in the Surface struct for more information. In this case, this applies
/// to the app-level config and as a default for new surfaces.
config_conditional_state: configpkg.ConditionalState,

/// Set to false once we've created at least one surface. This
/// never goes true again. This can be used by surfaces to determine
/// if they are the first surface.
first: bool = true,

pub const CreateError = Allocator.Error || font.SharedGridSet.InitError;

/// Create a new app instance. This returns a stable pointer to the app
/// instance which is required for callbacks.
pub fn create(alloc: Allocator) CreateError!*App {
    var app = try alloc.create(App);
    errdefer alloc.destroy(app);
    try app.init(alloc);
    app.font_grid_set.startDiscoveryPrefetch();
    return app;
}

/// Initialize the main app instance. This creates the main window, sets
/// up the renderer state, compiles the shaders, etc. This is the primary
/// "startup" logic.
///
/// After calling this function, well behaved apprts should then call
/// `focusEvent` to set the initial focus state of the app.
pub fn init(
    self: *App,
    alloc: Allocator,
) CreateError!void {
    var font_grid_set = try font.SharedGridSet.init(alloc);
    errdefer font_grid_set.deinit();

    self.* = .{
        .alloc = alloc,
        .surfaces = .empty,
        .mailbox = .{},
        .font_grid_set = font_grid_set,
        .device = null,
        .config_conditional_state = .{},
    };
}

pub fn deinit(self: *App) void {
    self.modal_mailbox.deinit(self.alloc);
    while (self.mailbox.pop(global.io())) |message| message.deinit(self.alloc);

    // Clean up all our surfaces
    for (self.surfaces.items) |surface| surface.deinit();
    self.surfaces.deinit(self.alloc);

    // Clean up our font group cache
    // We should have zero items in the grid set at this point because
    // destroy only gets called when the app is shutting down and this
    // should gracefully close all surfaces.
    assert(self.font_grid_set.count() == 0);
    self.font_grid_set.deinit();

    // Clean up our render device. This must happen after all surfaces
    // are gone since their renderers borrow it.
    if (self.device) |dev| dev.deinit(self.alloc);
}

pub fn destroy(self: *App) void {
    // Deinitialize the app
    self.deinit();

    // Free the app memory
    self.alloc.destroy(self);
}

test "App create overlaps Windows font discovery with runtime startup" {
    if (comptime builtin.target.os.tag != .windows or
        !@hasDecl(font.Discover, "refresh")) return;

    const app = try create(std.testing.allocator);
    defer app.destroy();
    try std.testing.expect(app.font_grid_set.discoveryPrefetchStarted());
}

/// Tick ticks the app loop. This will drain our mailbox and process those
/// events. This should be called by the application runtime on every loop
/// tick.
pub fn tick(self: *App, rt_app: *apprt.App) !void {
    if (self.outer_tick_active or self.modal_tick_active) return;
    self.outer_tick_active = true;
    defer self.outer_tick_active = false;

    // Drain our mailbox
    try self.drainMailbox(rt_app, .outer);
}

/// Keep producer mailboxes moving inside menus and native move/size loops.
/// A modal loop entered by an ordinary handler may drain safe work, but a
/// handler cannot recursively drain the mailbox underneath itself.
pub fn tickModal(self: *App, rt_app: *apprt.App) !void {
    if (self.modal_tick_active) return;
    self.modal_tick_active = true;
    defer self.modal_tick_active = false;
    self.modal_mailbox.beginModalBatch();
    try self.drainMailbox(rt_app, .modal);
    // A producer can refill slots as quickly as we pop them. Yield to the
    // native pump after one batch, then wake again for still-queued work.
    // Deferred work alone must not keep posting wakes inside the modal loop.
    if (self.modal_mailbox.needsModalWake(&self.mailbox)) rt_app.wakeup();
}

/// Update the configuration associated with the app. This can only be
/// called from the main thread. The caller owns the config memory. The
/// memory can be freed immediately when this returns.
pub fn updateConfig(self: *App, rt_app: *apprt.App, config: *const Config) !void {
    // Go through and update all of the surface configurations.
    for (self.surfaces.items) |surface| {
        try surface.core().handleMessage(.{ .change_config = config });
    }

    // Apply our conditional state. If we fail to apply the conditional state
    // then we log and attempt to move forward with the old config.
    // We only apply this to the app-level config because the surface
    // config applies its own conditional state.
    var applied_: ?configpkg.Config = config.changeConditionalState(
        self.config_conditional_state,
    ) catch |err| err: {
        log.warn("failed to apply conditional state to config err={}", .{err});
        break :err null;
    };
    defer if (applied_) |*c| c.deinit();
    const applied: *const configpkg.Config = if (applied_) |*c| c else config;

    // Notify the apprt that the app has changed configuration.
    _ = try rt_app.performAction(
        .app,
        .config_change,
        .{ .config = applied },
    );
}

/// Add an initialized surface. This is really only for the runtime
/// implementations to call and should NOT be called by general app users.
/// The surface must be from the pool.
pub fn addSurface(
    self: *App,
    rt_surface: *apprt.Surface,
) Allocator.Error!void {
    try self.surfaces.append(self.alloc, rt_surface);

    // Since we have non-zero surfaces, we can cancel the quit timer.
    // It is up to the apprt if there is a quit timer at all and if it
    // should be canceled.
    _ = rt_surface.rtApp().performAction(
        .app,
        .quit_timer,
        .stop,
    ) catch |err| {
        log.warn("error stopping quit timer err={}", .{err});
    };
}

/// Delete the surface from the known surface list. This will NOT call the
/// destructor or free the memory.
pub fn deleteSurface(self: *App, rt_surface: *apprt.Surface) void {
    // If this surface is the focused surface then we need to clear it.
    // There was a bug where we relied on hasSurface to return false and
    // just let focused surface be but the allocator was reusing addresses
    // after free and giving false positives, so we must clear it.
    if (self.focused_surface) |focused| {
        if (focused == rt_surface.core()) {
            self.focused_surface = null;
        }
    }

    var i: usize = 0;
    while (i < self.surfaces.items.len) {
        if (self.surfaces.items[i] == rt_surface) {
            _ = self.surfaces.swapRemove(i);
            continue;
        }

        i += 1;
    }

    // If we have no surfaces, we can start the quit timer. It is up to the
    // apprt to determine if this is necessary.
    if (self.surfaces.items.len == 0) _ = rt_surface.rtApp().performAction(
        .app,
        .quit_timer,
        .start,
    ) catch |err| {
        log.warn("error starting quit timer err={}", .{err});
    };
}

/// The last focused surface. This is only valid while on the main thread
/// before tick is called.
pub fn focusedSurface(self: *const App) ?*Surface {
    const surface = self.focused_surface orelse return null;
    if (!self.hasSurface(surface)) return null;
    return surface;
}

test "a drained redraw is not logged, other messages are" {
    // The 1B.1 merge dropped this arm without a trace (renderer.md's
    // 2026-10-10 drainMailbox entry): Win32 sends one redraw per frame.
    // Never dereferenced: only the message's tag is read.
    const surface: *apprt.Surface = @ptrFromInt(0x10000);
    try std.testing.expect(!logsMailboxMessage(.{ .redraw_surface = surface }));
    try std.testing.expect(logsMailboxMessage(.{ .open_config = .os_open }));
}

test "automation-action safety rejects terminal input and crash actions" {
    try std.testing.expect(isSafeAutomationAction(.new_tab));
    try std.testing.expect(isSafeAutomationAction(.{ .launch_layout = "demo" }));
    try std.testing.expect(isSafeAutomationAction(.toggle_fullscreen));
    try std.testing.expect(isSafeAutomationAction(.quit));
    try std.testing.expect(isSafeAutomationAction(.goto_attention));
    try std.testing.expect(isSafeAutomationAction(.move_tab_to_new_window));
    try std.testing.expect(!isSafeAutomationAction(.unbind));
    try std.testing.expect(!isSafeAutomationAction(.{ .text = "hello" }));
    try std.testing.expect(!isSafeAutomationAction(.{ .csi = "0m" }));
    try std.testing.expect(!isSafeAutomationAction(.paste_from_clipboard));
    try std.testing.expect(!isSafeAutomationAction(.{ .write_screen_file = .copy }));
    try std.testing.expect(!isSafeAutomationAction(.{ .crash = .main }));

    // end_key_sequence flushes the queued key-sequence writes to the pty,
    // so it is terminal input even though it takes no argument.
    try std.testing.expect(!isSafeAutomationAction(.end_key_sequence));

    // clear_screen writes 0x0C to the child at a prompt and erases the
    // full scrollback, so it is terminal input too.
    try std.testing.expect(!isSafeAutomationAction(.clear_screen));

    // undo/redo REPLAY a previously captured action, so allowlisting them
    // would re-open every action they can replay. The Win32 undo stack can
    // hold a `clear_screen` entry, and redoing it calls
    // `reapplyUndoableAction`, which queues the same
    // `.clear_screen{ .history = true }` io message the direct action does
    // (src/apprt/win32/terminal_window.zig `reapplyUndoableAction`) -- i.e. a pty write and a
    // full scrollback erase, reachable without ever naming `clear_screen`.
    // Undo additionally restores a snapshot title straight into the apprt
    // cache, bypassing the title sanitizer these setters otherwise enforce.
    // Gating on the replayed entry would mean plumbing the automation origin
    // through the whole apprt action dispatch; refusing both is the
    // deny-by-default answer and costs only IPC-driven undo/redo.
    try std.testing.expect(!isSafeAutomationAction(.undo));
    try std.testing.expect(!isSafeAutomationAction(.redo));

    // Key table actions only move the binding stack and stay allowed.
    try std.testing.expect(isSafeAutomationAction(.deactivate_all_key_tables));
}

test "automation-action safety rejects end_key_sequence parsed from IPC text" {
    const action = try input.Binding.Action.parse("end_key_sequence");
    try std.testing.expect(!isSafeAutomationAction(action));
}

/// An App with just enough state for `performAutomationAction` to run its
/// pre-dispatch checks. `font_grid_set` is untouched on that path, so this
/// avoids standing up the font subsystem for a pure gating test.
fn testAutomationApp() App {
    return .{
        .alloc = std.testing.allocator,
        .surfaces = .empty,
        .mailbox = .{},
        .font_grid_set = undefined,
        .device = null,
        .config_conditional_state = .{},
    };
}

test "automation-action dispatch rejects unsafe actions before dispatching" {
    var app = testAutomationApp();
    defer app.surfaces.deinit(app.alloc);

    // `performAutomationAction` returns before it touches `rt_app` for every
    // outcome asserted here: the safety gate rejects first, and with no
    // focused surface the fallback is a surface-scope check. A dangling but
    // correctly aligned pointer is therefore never dereferenced.
    const rt_app: *apprt.App = @ptrFromInt(@alignOf(apprt.App));

    // These go through the real IPC entry point, so deleting the
    // `isSafeAutomationAction` gate inside `performAutomationAction` fails
    // this test rather than leaving the parse-only tests above green.
    for ([_][]const u8{
        "end_key_sequence",
        "clear_screen",
        "paste_from_clipboard",
        // Reachable pty writes by replay rather than by name.
        "undo",
        "redo",
    }) |action_text| {
        try std.testing.expectError(
            error.UnsafeAutomationAction,
            app.performAutomationAction(rt_app, .focused, action_text),
        );
        try std.testing.expectError(
            error.UnsafeAutomationAction,
            app.performAutomationAction(rt_app, .{ .surface_id = 1 }, action_text),
        );
    }

    // An allowlisted surface-scoped action gets past the gate and fails
    // later for lack of a target, which is what proves the gate is what
    // rejected the actions above.
    try std.testing.expectError(
        error.NoAutomationTarget,
        app.performAutomationAction(rt_app, .focused, "scroll_to_top"),
    );

    // Unparseable action text is rejected before the gate.
    try std.testing.expectError(
        error.InvalidAutomationAction,
        app.performAutomationAction(rt_app, .focused, "no_such_action_zz"),
    );
}

fn fuzzAutomationActionParser(_: void, data: []const u8) !void {
    if (input.Binding.Action.parse(data)) |action| {
        const safe = isSafeAutomationAction(action);
        if (std.mem.eql(u8, data, "new_tab")) try std.testing.expect(safe);
        if (std.mem.startsWith(u8, data, "text:") or
            std.mem.startsWith(u8, data, "csi:") or
            std.mem.startsWith(u8, data, "esc:") or
            std.mem.eql(u8, data, "paste_from_clipboard"))
        {
            try std.testing.expect(!safe);
        }
    } else |err| switch (err) {
        error.InvalidAction, error.InvalidFormat => {},
    }
}

fn fuzzAutomationActionParserSmith(_: void, smith: *std.testing.Smith) !void {
    var buf: [4096]u8 = undefined;
    const bounded_fuzz = @import("testing/bounded_fuzz.zig");
    try fuzzAutomationActionParser({}, bounded_fuzz.smithBytes(smith, &buf));
}

test "fuzz automation action parser safety" {
    try std.testing.fuzz({}, fuzzAutomationActionParserSmith, .{ .corpus = &.{
        "new_tab",
        "text:echo unsafe",
        "csi:0m",
        "esc:c",
        "paste_from_clipboard",
    } });
}

test "bounded fuzz campaign automation action parser safety" {
    const bounded_fuzz = @import("testing/bounded_fuzz.zig");
    try bounded_fuzz.run({}, fuzzAutomationActionParser, .{
        .random_seed = 0x50AA_E3C2_9471_7B6D,
        .corpus = &.{
            "new_tab",
            "text:echo unsafe",
            "csi:0m",
            "esc:c",
            "paste_from_clipboard",
        },
    });
}

test "automation-action surface id targets reject app scoped actions" {
    const action = try input.Binding.Action.parse("quit");
    try std.testing.expectEqual(input.Binding.Action.Scope.app, action.scope());
    try std.testing.expectEqual(
        error.InvalidAutomationTarget,
        automationActionTargetError(.{ .surface_id = 42 }, action).?,
    );
    try std.testing.expectEqual(
        null,
        automationActionTargetError(.focused, action),
    );
    try std.testing.expectEqual(
        null,
        automationActionTargetError(.{ .surface_id = 42 }, .new_tab),
    );
}

/// Returns true if confirmation is needed to quit the app. It is up to
/// the apprt to call this.
pub fn needsConfirmQuit(self: *const App) bool {
    for (self.surfaces.items) |v| {
        if (v.core().needsConfirmQuit()) return true;
    }

    return false;
}

/// Whether a debug build logs `message` as it drains it.
fn logsMailboxMessage(message: Message) bool {
    return switch (message) {
        // these tend to be way too verbose for normal debugging (on Win32 a
        // redraw arrives once per frame)
        .redraw_surface => false,
        else => true,
    };
}

/// Take one pending result before dispatching any action that could reenter
/// the native pump. Keep no iterator or surface pointer across that action.
fn takeRendererHealth(self: *App) ?*Surface {
    if (!self.renderer_health_pending) return null;
    self.renderer_health_pending = false;
    var next: ?*Surface = null;
    // Start after the last delivery so a repeatedly failing pane can't
    // starve another one. The list may have shrunk since the last tick.
    const panes = self.surfaces.items;
    const start = self.renderer_health_next;
    for (0..panes.len) |offset| {
        const index = (start + offset) % panes.len;
        const rt_surface = panes[index];
        // The runtime registers a pane before initializing its core.
        if (!rt_surface.core_initialized) continue;
        const surface = rt_surface.core();
        if (!surface.renderer_health_pending) continue;
        if (next != null) {
            self.renderer_health_pending = true;
            break;
        }
        surface.renderer_health_pending = false;
        self.renderer_health_next = index + 1;
        next = surface;
    }
    return next;
}

/// Drain the mailbox.
fn drainMailbox(self: *App, rt_app: *apprt.App, mode: MailboxTickMode) !void {
    // Health is safe in both tick modes. Bound synchronous recovery work
    // even when requesting a repaint completes another frame immediately.
    if (self.takeRendererHealth()) |surface| {
        if (self.renderer_health_pending) rt_app.wakeup();
        try surface.handleMessage(.{ .renderer_health = surface.renderer_health });
    }
    while (try self.modal_mailbox.next(self.alloc, &self.mailbox, mode)) |message| {
        if (comptime std.log.logEnabled(.debug, .app)) {
            if (logsMailboxMessage(message)) log.debug("mailbox message={t}", .{message});
        }
        const handled = switch (message) {
            .open_config => |v| self.performAction(
                rt_app,
                .{
                    .open_config = switch (v) {
                        .os_open => .os_open,
                        .new_window => .new_window,
                    },
                },
            ),
            .new_window => |msg| new_window: {
                defer msg.deinit(self.alloc);
                break :new_window self.newWindow(rt_app, msg);
            },
            .automation_window_list => |request| {
                if (request.lifecycle.claim()) {
                    request.result = rt_app.buildAutomationWindowListJson(request.alloc) catch |err| blk: {
                        request.err = err;
                        break :blk null;
                    };
                    request.lifecycle.complete();
                }
                request.release();
            },
            .automation_action => |request| {
                if (request.lifecycle.claim()) {
                    self.performAutomationAction(
                        rt_app,
                        request.target,
                        request.action_text,
                    ) catch |err| {
                        request.err = err;
                    };
                    request.lifecycle.complete();
                }
                request.release();
            },
            .automation_command => |request| {
                if (request.lifecycle.claim()) {
                    rt_app.performAutomationCommand(request.command) catch |err| {
                        request.err = err;
                    };
                    request.lifecycle.complete();
                }
                request.release();
            },
            .close => |surface| self.closeSurface(surface),
            .surface_message => |msg| self.surfaceMessage(msg),
            .redraw_surface => |surface| self.redrawSurface(rt_app, surface),

            // If we're quitting, then we set the quit flag and stop
            // draining the mailbox immediately. This lets us defer
            // mailbox processing to the next tick so that the apprt
            // can try to quit as quickly as possible.
            .quit => {
                log.info("quit message received, short circuiting mailbox drain", .{});
                try self.performAction(rt_app, .quit);
                return;
            },
        };
        // A failed message is dropped, not fatal, whatever the error,
        // OutOfMemory included. Returning it would end the apprt's run loop
        // and close every window over, say, one that could not be created.
        handled catch |err| log.warn("mailbox message={t} failed err={}", .{ message, err });
    }
}

const MailboxTickMode = enum { outer, modal };

/// The UI thread is the only consumer. A modal tick can overtake unsafe
/// work, but unsafe messages retain their original FIFO order, including
/// messages arriving during an ordinary handler's nested native loop.
const ModalMailbox = struct {
    const modal_batch_limit = 64;

    deferred: std.ArrayList(Message) = .empty,
    read: usize = 0,
    modal_remaining: usize = modal_batch_limit,
    // If growing the FIFO fails after a pop, keep its owned payload here.
    // Further modal draining applies backpressure until storage is available
    // or the outer loop resumes; it never executes or drops unsafe work.
    overflow: ?Message = null,

    fn beginModalBatch(self: *ModalMailbox) void {
        self.modal_remaining = modal_batch_limit;
    }

    fn needsModalWake(self: *const ModalMailbox, mailbox: *Mailbox.Queue) bool {
        if (self.modal_remaining != 0) return false;
        mailbox.mutex.lockUncancelable(global.io());
        defer mailbox.mutex.unlock(global.io());
        return mailbox.len != 0;
    }

    fn deinit(self: *ModalMailbox, alloc: Allocator) void {
        for (self.deferred.items[self.read..]) |message| message.deinit(alloc);
        self.deferred.deinit(alloc);
        if (self.overflow) |message| message.deinit(alloc);
        self.* = .{};
    }

    fn next(
        self: *ModalMailbox,
        alloc: Allocator,
        mailbox: *Mailbox.Queue,
        mode: MailboxTickMode,
    ) Allocator.Error!?Message {
        switch (mode) {
            .outer => {
                if (self.read < self.deferred.items.len) {
                    const message = self.deferred.items[self.read];
                    self.read += 1;
                    if (self.read == self.deferred.items.len) {
                        self.deferred.clearRetainingCapacity();
                        self.read = 0;
                    }
                    return message;
                }
                if (self.overflow) |message| {
                    self.overflow = null;
                    return message;
                }
                return mailbox.pop(global.io());
            },
            .modal => {
                if (self.overflow) |message| {
                    try self.deferred.append(alloc, message);
                    self.overflow = null;
                }
                while (self.modal_remaining != 0) {
                    const message = mailbox.pop(global.io()) orelse return null;
                    self.modal_remaining -= 1;
                    if (messageSafeDuringModal(message)) return message;
                    self.deferred.append(alloc, message) catch |err| {
                        self.overflow = message;
                        return err;
                    };
                }
                return null;
            },
        }
    }
};

fn messageSafeDuringModal(message: Message) bool {
    return switch (message) {
        .redraw_surface => true,
        .open_config,
        .new_window,
        .automation_window_list,
        .automation_action,
        .automation_command,
        .close,
        .quit,
        => false,
        .surface_message => |payload| switch (payload.message) {
            // Lifetime changes, native dialogs, terminal locks, and blocking
            // sends to other worker mailboxes belong in the outer loop.
            .close,
            .child_exited,
            .change_config,
            .clipboard_read,
            .clipboard_write,
            .report_title,
            .password_input,
            .selection_scroll_tick,
            .present_surface,
            .window_visibility,
            .search_viewport_matches,
            .search_selected_match,
            .search_clear,
            // Upstream 1.4.0's: a window resize the program asks for, and
            // the Kitty clipboard protocol's reads and writes, as the
            // clipboard messages above.
            .resize_window,
            .kitty_clipboard_read,
            .kitty_clipboard_write,
            => false,
            .set_title,
            .set_mouse_shape,
            .desktop_notification,
            .renderer_health,
            .color_change,
            .pwd_change,
            .ring_bell,
            .progress_report,
            .program_status,
            .start_command,
            .stop_command,
            .scrollbar,
            .search_total,
            .search_selected,
            .search_match_rows,
            // Upstream 1.4.0's frame-present redraw, as `.redraw_surface`.
            .redraw,
            => true,
        },
    };
}

test "modal mailbox drains past unsafe messages in a full producer queue" {
    var queue: Mailbox.Queue = .{};
    var pending: ModalMailbox = .{};
    defer pending.deinit(std.testing.allocator);

    for (0..63) |i| {
        const surface: *Surface = @ptrFromInt((i + 1) * @alignOf(Surface));
        try std.testing.expect(queue.push(std.testing.io, .{ .close = surface }, .instant) != 0);
    }
    try std.testing.expect(queue.push(std.testing.io, .{ .surface_message = .{
        .surface_id = 1,
        .message = .ring_bell,
    } }, .instant) != 0);
    try std.testing.expectEqual(@as(Mailbox.Queue.Size, 0), queue.push(std.testing.io, .quit, .instant));

    const safe = (try pending.next(std.testing.allocator, &queue, .modal)).?;
    try std.testing.expect(safe.surface_message.message == .ring_bell);
    // Space is available before the native loop returns, even though the
    // first 63 messages all require the outer loop.
    try std.testing.expect(queue.push(std.testing.io, .quit, .instant) != 0);
    try std.testing.expect(try pending.next(std.testing.allocator, &queue, .modal) == null);

    for (0..63) |i| {
        const expected: *Surface = @ptrFromInt((i + 1) * @alignOf(Surface));
        const message = (try pending.next(std.testing.allocator, &queue, .outer)).?;
        try std.testing.expectEqual(expected, message.close);
    }
    try std.testing.expect((try pending.next(std.testing.allocator, &queue, .outer)).? == .quit);
    try std.testing.expect(try pending.next(std.testing.allocator, &queue, .outer) == null);
}

test "frame health reaches the UI even with a full app mailbox" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var app = testAutomationApp();
    defer app.surfaces.deinit(alloc);
    defer app.modal_mailbox.deinit(alloc);
    const rt_app = try alloc.create(apprt.App);
    defer alloc.destroy(rt_app);
    rt_app.ui_thread_id = 0;
    rt_app.registry = .{};
    defer rt_app.registry.deinit(alloc);
    const pane = try alloc.create(apprt.Surface);
    defer alloc.destroy(pane);
    pane.core_initialized = true;
    pane.app = rt_app;
    pane.hwnd = null;
    pane.size = .{ .width = 80, .height = 24 };
    try rt_app.registry.addWindow(alloc, pane);
    try app.surfaces.append(alloc, pane);
    const surface = pane.core();
    surface.id = 1;
    surface.app = &app;
    surface.rt_app = rt_app;
    surface.renderer_health = .healthy;
    surface.renderer_health_pending = false;

    // Check the actual completion path with room first. A regression to a
    // blocking queue write fails here before the saturation case can hang.
    const fixture = @import("renderer/generic.zig").test_gl_teardown;
    const gl = try alloc.create(fixture.Gl);
    defer alloc.destroy(gl);
    gl.surface_mailbox = .{ .surface = surface, .app = .{ .rt_app = rt_app, .mailbox = &app.mailbox } };
    gl.health = .init(.healthy);
    gl.swap_chain = .{ .frames = undefined, .frame_sema = .{ .permits = 0 } };
    gl.frameCompleted(.unhealthy);
    try testing.expectEqual(@as(Mailbox.Queue.Size, 0), app.mailbox.len);
    try testing.expectEqual(@as(usize, 1), gl.swap_chain.frame_sema.permits);
    try testing.expectEqual(.unhealthy, (app.takeRendererHealth() orelse return error.MissingHealth).renderer_health);

    for (0..64) |_| try testing.expect(app.mailbox.push(testing.io, .quit, .instant) != 0);
    try testing.expect(app.mailbox.push(testing.io, .quit, .instant) == 0);
    gl.frameCompleted(.healthy);
    try testing.expectEqual(@as(usize, 2), gl.swap_chain.frame_sema.permits);
    try testing.expectEqual(.healthy, (app.takeRendererHealth() orelse return error.MissingHealth).renderer_health);

    // Fail in the actual rebuild, before a frame context can release
    // the slot or report its health. No real window or driver is used.
    const dispatch = fixture.Dispatch.failShaderAllocation();
    defer dispatch.restore();
    gl.alloc = alloc;
    gl.draw_mutex = .init;
    gl.scrollbar_dirty = false;
    gl.api.rt_surface = pane;
    gl.api.alloc = alloc;
    gl.size.screen = .{ .width = 1, .height = 1 };
    gl.config.custom_shaders = .{};
    gl.shaders = .uninit;
    gl.reinitialize_shaders = true;
    gl.swap_chain.frame_sema.permits = 1;
    try testing.expectError(error.OutOfMemory, gl.drawFrame(true));
    try testing.expectEqual(@as(usize, 1), gl.swap_chain.frame_sema.permits);
    try testing.expect(gl.reinitialize_shaders);
    try testing.expectEqual(.unhealthy, (app.takeRendererHealth() orelse return error.MissingHealth).renderer_health);
    try testing.expectError(error.OutOfMemory, gl.drawFrame(true));
    try testing.expectEqual(@as(usize, 1), gl.swap_chain.frame_sema.permits);
    try testing.expect(app.takeRendererHealth() == null);

    // A healthy completion clears both Win32 recovery flags through
    // the real modal tick. Quit messages stay deferred in this mode.
    pane.renderer_repaint_requested = .init(true);
    pane.renderer_repaint_retry_pending = .init(true);
    gl.frameCompleted(.healthy);
    try testing.expectEqual(@as(Mailbox.Queue.Size, 64), app.mailbox.len);
    try app.tickModal(rt_app);
    try testing.expect(!pane.renderer_repaint_requested.load(.acquire));
    try testing.expect(!pane.renderer_repaint_retry_pending.load(.acquire));
    try testing.expectEqual(64, app.modal_mailbox.deferred.items.len);
    try testing.expect(app.takeRendererHealth() == null);

    const other = try alloc.create(apprt.Surface);
    defer alloc.destroy(other);
    other.core_initialized = true;
    try app.surfaces.append(alloc, other);
    other.core().renderer_health_pending = true;
    gl.frameCompleted(.unhealthy);
    try testing.expectEqual(other.core(), app.takeRendererHealth().?);
    try testing.expectEqual(surface, app.takeRendererHealth().?);
    try testing.expect(app.takeRendererHealth() == null);
}

test "modal mailbox bounds continuously refilled safe messages and requests followup" {
    var queue: Mailbox.Queue = .{};
    var pending: ModalMailbox = .{};
    defer pending.deinit(std.testing.allocator);
    const message: Message = .{ .surface_message = .{
        .surface_id = 1,
        .message = .ring_bell,
    } };
    try std.testing.expect(queue.push(std.testing.io, message, .instant) != 0);

    for (0..3) |_| {
        pending.beginModalBatch();
        for (0..ModalMailbox.modal_batch_limit) |_| {
            try std.testing.expect((try pending.next(std.testing.allocator, &queue, .modal)).?.surface_message.message == .ring_bell);
            // The producer replaces each consumed message before the next
            // pop. Empty-queue draining would never yield in this scenario.
            try std.testing.expect(queue.push(std.testing.io, message, .instant) != 0);
        }
        try std.testing.expect(try pending.next(std.testing.allocator, &queue, .modal) == null);
        try std.testing.expect(pending.needsModalWake(&queue));
        try std.testing.expectEqual(@as(Mailbox.Queue.Size, 1), queue.len);
    }
    _ = queue.pop(std.testing.io);
    try std.testing.expect(!pending.needsModalWake(&queue));
}

test "modal mailbox budget counts deferred messages without replay wakes" {
    var queue: Mailbox.Queue = .{};
    var pending: ModalMailbox = .{};
    defer pending.deinit(std.testing.allocator);
    for (0..ModalMailbox.modal_batch_limit) |_| {
        try std.testing.expect(queue.push(std.testing.io, .quit, .instant) != 0);
    }
    try std.testing.expect(try pending.next(std.testing.allocator, &queue, .modal) == null);
    try std.testing.expectEqual(@as(usize, 0), pending.modal_remaining);
    try std.testing.expectEqual(@as(usize, ModalMailbox.modal_batch_limit), pending.deferred.items.len);
    try std.testing.expect(!pending.needsModalWake(&queue));

    // A newer producer message requires a follow-up, but draining it into
    // the deferred FIFO must end the wake chain until the outer loop runs.
    try std.testing.expect(queue.push(std.testing.io, .quit, .instant) != 0);
    try std.testing.expect(pending.needsModalWake(&queue));
    pending.beginModalBatch();
    try std.testing.expect(try pending.next(std.testing.allocator, &queue, .modal) == null);
    try std.testing.expect(!pending.needsModalWake(&queue));
    try std.testing.expectEqual(@as(usize, ModalMailbox.modal_batch_limit + 1), pending.deferred.items.len);
}

test "modal mailbox retains unsafe FIFO order under an active outer handler" {
    var queue: Mailbox.Queue = .{};
    var pending: ModalMailbox = .{};
    defer pending.deinit(std.testing.allocator);
    const surfaces = [_]*Surface{
        @ptrFromInt(@alignOf(Surface)),
        @ptrFromInt(2 * @alignOf(Surface)),
        @ptrFromInt(3 * @alignOf(Surface)),
        @ptrFromInt(4 * @alignOf(Surface)),
    };
    for (surfaces[0..2]) |surface| {
        try std.testing.expect(queue.push(std.testing.io, .{ .close = surface }, .instant) != 0);
    }
    try std.testing.expect(try pending.next(std.testing.allocator, &queue, .modal) == null);
    const active = (try pending.next(std.testing.allocator, &queue, .outer)).?;
    try std.testing.expectEqual(surfaces[0], active.close);

    // The first outer handler enters a native loop while the second
    // deferred message is still pending. Newly arriving unsafe work goes
    // after that second message, even if a safe message overtakes it.
    try std.testing.expect(queue.push(std.testing.io, .{ .close = surfaces[2] }, .instant) != 0);
    try std.testing.expect(queue.push(std.testing.io, .{ .surface_message = .{
        .surface_id = 1,
        .message = .ring_bell,
    } }, .instant) != 0);
    try std.testing.expect(queue.push(std.testing.io, .{ .close = surfaces[3] }, .instant) != 0);
    pending.beginModalBatch();
    try std.testing.expect((try pending.next(std.testing.allocator, &queue, .modal)).?.surface_message.message == .ring_bell);
    try std.testing.expect(try pending.next(std.testing.allocator, &queue, .modal) == null);
    for (surfaces[1..]) |surface| {
        try std.testing.expectEqual(surface, (try pending.next(std.testing.allocator, &queue, .outer)).?.close);
    }
    try std.testing.expect(try pending.next(std.testing.allocator, &queue, .outer) == null);
}

test "modal mailbox retains owned automation on allocation failure" {
    const request = try Message.AutomationWindowListRequest.create(
        std.testing.allocator,
        std.math.maxInt(u64),
        automationTestNow,
    );
    defer request.release();
    request.retain(); // Consumer ownership transferred into the queue.
    var queue: Mailbox.Queue = .{};
    var pending: ModalMailbox = .{};
    defer pending.deinit(std.testing.allocator);
    try std.testing.expect(queue.push(std.testing.io, .{ .automation_window_list = request }, .instant) != 0);
    try std.testing.expect(queue.push(std.testing.io, .{ .surface_message = .{
        .surface_id = 1,
        .message = .ring_bell,
    } }, .instant) != 0);

    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, pending.next(failing.allocator(), &queue, .modal));
    try std.testing.expectEqual(@as(usize, 2), request.refs.load(.acquire));
    try std.testing.expect(pending.overflow != null);
    try std.testing.expectError(error.OutOfMemory, pending.next(failing.allocator(), &queue, .modal));

    // A later modal wake can recover, drain the safe work, and retain the
    // earlier owned request without changing its position in the FIFO.
    try std.testing.expect((try pending.next(std.testing.allocator, &queue, .modal)).?.surface_message.message == .ring_bell);
    const owned = (try pending.next(std.testing.allocator, &queue, .outer)).?;
    try std.testing.expectEqual(request, owned.automation_window_list);
    owned.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), request.refs.load(.acquire));
}

test "modal tick drains safely under an outer tick and rejects recursive modal draining" {
    var app = testAutomationApp();
    defer app.modal_mailbox.deinit(app.alloc);
    const rt_app: *apprt.App = @ptrFromInt(@alignOf(apprt.App));
    try std.testing.expect(app.mailbox.push(std.testing.io, .quit, .instant) != 0);
    const payload = try apprt.surface.Message.WriteReq.init(app.alloc, &@as([300]u8, @splat('x')));
    try std.testing.expect(app.mailbox.push(std.testing.io, .{ .surface_message = .{
        .surface_id = 1,
        .message = .{ .pwd_change = payload },
    } }, .instant) != 0);

    app.modal_tick_active = true;
    try app.tickModal(rt_app);
    try std.testing.expectEqual(@as(Mailbox.Queue.Size, 2), app.mailbox.len);
    app.modal_tick_active = false;
    app.outer_tick_active = true;
    try app.tickModal(rt_app);
    try std.testing.expectEqual(@as(Mailbox.Queue.Size, 0), app.mailbox.len);
    try std.testing.expectEqual(@as(usize, 1), app.modal_mailbox.deferred.items.len);
    try std.testing.expect(app.modal_mailbox.deferred.items[0] == .quit);
    // The nonexistent surface's owned pwd payload was freed by the actual
    // dispatch path. The testing allocator checks this on test completion.
}

test "modal mailbox teardown releases deferred and overflow ownership" {
    var queue: Mailbox.Queue = .{};
    var pending: ModalMailbox = .{};
    const first = try Message.AutomationWindowListRequest.create(std.testing.allocator, 0, automationTestNow);
    defer first.release();
    first.retain();
    const second = try Message.AutomationWindowListRequest.create(std.testing.allocator, 0, automationTestNow);
    defer second.release();
    second.retain();
    try pending.deferred.append(std.testing.allocator, .{ .automation_window_list = first });
    pending.overflow = .{ .automation_window_list = second };
    pending.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), first.refs.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), second.refs.load(.acquire));
    try std.testing.expect(try pending.next(std.testing.allocator, &queue, .outer) == null);
}

pub fn closeSurface(self: *App, surface: *Surface) void {
    if (!self.hasSurface(surface)) return;
    surface.close();
}

pub fn focusSurface(self: *App, surface: *Surface) void {
    if (!self.hasSurface(surface)) return;
    self.focused_surface = surface;
}

/// Create a new window
pub fn newWindow(self: *App, rt_app: *apprt.App, msg: Message.NewWindow) !void {
    const target: apprt.Target = target: {
        const parent = msg.parent orelse break :target .app;
        if (self.hasSurface(parent)) break :target .{ .surface = parent };
        break :target .app;
    };

    _ = try rt_app.performAction(
        target,
        .new_window,
        .{ .arguments = msg.arguments },
    );
}

/// Create a new elevated window, preserving the invoking surface as the
/// source of working-directory and profile context when it is still live.
pub fn newWindowElevated(
    self: *App,
    rt_app: *apprt.App,
    parent: ?*Surface,
    profile_key: []const u8,
) !void {
    const target: apprt.Target = target: {
        const surface = parent orelse break :target .app;
        if (self.hasSurface(surface)) break :target .{ .surface = surface };
        break :target .app;
    };

    _ = try rt_app.performAction(
        target,
        .new_window_elevated,
        .{ .profile_key = profile_key },
    );
}

/// Handle an app-level focus event. This should be called whenever
/// the focus state of the entire app containing Ghostty changes.
/// This is separate from surface focus events. See the `focused`
/// field for more information.
pub fn focusEvent(self: *App, focused: bool) void {
    // Prevent redundant focus events
    if (self.focused == focused) return;

    log.debug("focus event focused={}", .{focused});
    self.focused = focused;
}

/// Handle a key event at the app-scope. If this key event is used,
/// this will return true and the caller shouldn't continue processing
/// the event. If the event is not used, this will return false.
///
/// If the app currently has focus then all key events are processed.
/// If the app does not have focus then only global key events are
/// processed.
pub fn keyEvent(
    self: *App,
    rt_app: *apprt.App,
    event: input.KeyEvent,
) bool {
    switch (event.action) {
        // We don't care about key release events.
        .release => return false,

        // Continue processing key press events.
        .press, .repeat => {},
    }

    // Get the keybind entry for this event. We don't support key sequences
    // so we can look directly in the top-level set.
    const entry = rt_app.config.keybind.set.getEvent(event) orelse return false;
    const leaf: input.Binding.Set.GenericLeaf = switch (entry.value_ptr.*) {
        // Sequences aren't supported. Our configuration parser verifies
        // this for global keybinds but we may still get an entry for
        // a non-global keybind.
        .leader => return false,

        // Leaf entries are good
        inline .leaf, .leaf_chained => |leaf| leaf.generic(),
    };
    assert(leaf.actionsSlice().len > 0);

    // If we aren't focused, then we only process global keybinds.
    if (!self.focused and !leaf.flags.global) return false;

    // Global keybinds are done using performAll so that they
    // can target all surfaces too. It runs the chain from its own copy.
    if (leaf.flags.global) {
        self.performAllChainedAction(rt_app, leaf.actionsSlice());
        return true;
    }

    // A copy, not the binding storage: a reload in the chain replaces
    // `rt_app.config`, which owns that storage, before the chain is done.
    var actions_arena: std.heap.ArenaAllocator = .init(self.alloc);
    defer actions_arena.deinit();
    const actions = leaf.cloneActions(actions_arena.allocator()) catch |err| {
        log.warn("error copying app keybind actions err={}", .{err});
        return false;
    };

    // Must be focused to process non-global keybinds
    assert(self.focused);
    assert(!leaf.flags.global);

    // If we are focused, then we process keybinds only if they are
    // app-scoped. Otherwise, we do nothing. Surface-scoped should
    // be processed by Surface.keyEvent. For chained actions, all
    // actions must be app-scoped.
    for (actions) |action| if (action.scoped(.app) == null) return false;
    for (actions) |action| {
        self.performAction(
            rt_app,
            action.scoped(.app).?,
        ) catch |err| {
            log.warn("error performing app keybind action action={s} err={}", .{
                @tagName(action),
                err,
            });
        };
    }

    return true;
}

/// Call to notify Ghostty that the color scheme for the app has changed.
/// "Color scheme" in this case refers to system themes such as "light/dark".
pub fn colorSchemeEvent(
    self: *App,
    rt_app: *apprt.App,
    scheme: apprt.ColorScheme,
) !void {
    const new_scheme: configpkg.ConditionalState.Theme = switch (scheme) {
        .light => .light,
        .dark => .dark,
    };

    // If our scheme didn't change, then we don't do anything.
    if (self.config_conditional_state.theme == new_scheme) return;

    // Setup our conditional state which has the current color theme.
    self.config_conditional_state.theme = new_scheme;

    // Request our configuration be reloaded because the new scheme may
    // impact the colors of the app.
    _ = try rt_app.performAction(
        .app,
        .reload_config,
        .{ .soft = true },
    );
}

/// Perform a binding action. This only accepts actions that are scoped
/// to the app. Callers can use performAllAction to perform any action
/// and any non-app-scoped actions will be performed on all surfaces.
pub fn performAction(
    self: *App,
    rt_app: *apprt.App,
    action: input.Binding.Action.Scoped(.app),
) !void {
    switch (action) {
        .unbind => unreachable,
        .ignore => {},
        .quit => _ = try rt_app.performAction(.app, .quit, {}),
        .new_window => _ = try self.newWindow(rt_app, .{ .parent = null }),
        .launch_layout => |name| _ = try rt_app.performAction(
            .app,
            .launch_layout,
            .{ .name = name },
        ),
        .new_window_elevated => |profile_key| _ = try self.newWindowElevated(
            rt_app,
            null,
            profile_key,
        ),
        .open_config => |v| _ = try rt_app.performAction(
            .app,
            .open_config,
            switch (v) {
                .os_open => .os_open,
                .new_window => .new_window,
            },
        ),
        .reload_config => _ = try rt_app.performAction(.app, .reload_config, .{}),
        .close_all_windows => _ = try rt_app.performAction(.app, .close_all_windows, {}),
        .toggle_quick_terminal => _ = try rt_app.performAction(.app, .toggle_quick_terminal, {}),
        .toggle_visibility => _ = try rt_app.performAction(.app, .toggle_visibility, {}),
        .check_for_updates => _ = try rt_app.performAction(.app, .check_for_updates, {}),
        .show_gtk_inspector => _ = try rt_app.performAction(.app, .show_gtk_inspector, {}),
        .undo => _ = try rt_app.performAction(.app, .undo, {}),

        .redo => _ = try rt_app.performAction(.app, .redo, {}),
    }
}

/// Performs a chained action. We will continue executing each action
/// even if there is a failure in a prior action.
///
/// `actions` may be borrowed from binding storage: the chain runs from a
/// copy taken first, because an action can free that storage while the
/// chain still runs (a reload frees the config that owns it; a close
/// frees the surface that owns its own). Every action runs, after a
/// closing one too: with the copy, nothing here reads what a close frees
/// (`performAllAction` walks the surfaces as they are then), so an app-wide
/// chain is not cut short. The surface whose key ran it may be gone, which
/// is the caller's to handle (`Surface.dispatchLeaf` returns `.closed`).
pub fn performAllChainedAction(
    self: *App,
    rt_app: *apprt.App,
    actions: []const input.Binding.Action,
) void {
    self.performChainedAs(rt_app, actions, .borrowed);
}

fn performChainedAs(
    self: *App,
    rt_app: *apprt.App,
    actions: []const input.Binding.Action,
    comptime ownership: enum { borrowed, owned },
) void {
    const Performer = struct {
        app: *App,
        rt_app: *apprt.App,

        fn performAllAction(p: @This(), action: input.Binding.Action) !void {
            return p.app.performAllAction(p.rt_app, action);
        }
    };
    // The chain can close the last window and open one again
    // (`close_window>new_window`): the runtime decides a last-window quit
    // once the chain is done, not part way (Win32's `holdLastWindowQuit`).
    const holds_quit = comptime @hasDecl(apprt.App, "holdLastWindowQuit");
    if (comptime holds_quit) rt_app.holdLastWindowQuit();
    defer if (comptime holds_quit) rt_app.releaseLastWindowQuit();

    const performer: Performer = .{ .app = self, .rt_app = rt_app };
    switch (ownership) {
        .borrowed => performChainOnAll(self.alloc, performer, actions),
        .owned => runChainOnAll(performer, actions),
    }
}

/// Performs an app-wide chain from `actions` that are the caller's own
/// copy, which no action can free (a key handler's per-call copy:
/// `Surface.dispatchLeaf`), without copying them again. With a second
/// copy, one that failed after the first succeeded would run nothing while
/// the key handler reported the binding performed.
pub fn performAllOwnedChain(
    self: *App,
    rt_app: *apprt.App,
    actions: []const input.Binding.Action,
) void {
    self.performChainedAs(rt_app, actions, .owned);
}

/// The body of `performAllChainedAction`, over any `performer` with a
/// `performAllAction(action) !void` (the app; a stand-in in tests).
fn performChainOnAll(
    alloc: Allocator,
    performer: anytype,
    actions: []const input.Binding.Action,
) void {
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const owned = input.Binding.Action.cloneSlice(arena.allocator(), actions) catch |err| {
        log.warn("error copying chained actions err={}", .{err});
        return;
    };
    runChainOnAll(performer, owned);
}

/// Performs every action of `actions`, which nothing the chain does can
/// free, through `performer.performAllAction`.
fn runChainOnAll(
    performer: anytype,
    actions: []const input.Binding.Action,
) void {
    for (actions) |action| {
        performer.performAllAction(action) catch |err| {
            log.warn("error performing chained action action={s} err={}", .{
                @tagName(action),
                err,
            });
        };
    }
}

/// Whether an app-wide action (`all:`, `global:`) reaches `surface`: not
/// when the runtime keeps it out of every live tab, as Win32 does a pane
/// detached for undo, hidden with its program still running
/// (`receivesAppWideActions` on the runtime surface, which also gates every
/// binding through `Surface.CloseToken.attached`).
fn receivesAppWideActions(surface: *apprt.Surface) bool {
    if (comptime @hasDecl(apprt.Surface, "receivesAppWideActions")) {
        return surface.receivesAppWideActions();
    }
    return true;
}

test "the Win32 runtime declares every hook this file probes by name" {
    // `@hasDecl` is false for a declaration that is not `pub`, so a hook
    // that loses `pub`, or its name, turns its call off without a compile
    // error (tooling.md: 2026-11-06 FACADE-S8-HASDECL, 2026-11-26
    // HASDECL-PRIVATE-017).
    if (comptime @import("build_config.zig").app_runtime != .win32) return error.SkipZigTest;
    try std.testing.expect(@hasDecl(apprt.App, "holdLastWindowQuit"));
    try std.testing.expect(@hasDecl(apprt.Surface, "receivesAppWideActions"));
}

/// Calls `visitor.visit(item)` for each item of `list` as it stood at the
/// call, in order, that `visitor.receives(item)`. A visit can remove items
/// and add some: an item that is gone when its turn comes is skipped, and
/// one added is not visited. An item is known by its address and
/// `visitor.id(item)` together, since a freed address can come back as a
/// new item (Surface ids are random u64 values), and `id` is read only
/// from an item still in the list.
fn forEachListed(
    alloc: Allocator,
    comptime T: type,
    list: *const std.ArrayListUnmanaged(T),
    visitor: anytype,
) Allocator.Error!void {
    const Seen = struct { item: T, id: u64 };
    const seen = try alloc.alloc(Seen, list.items.len);
    defer alloc.free(seen);
    for (list.items, seen) |item, *out| out.* = .{ .item = item, .id = visitor.id(item) };
    for (seen) |entry| {
        if (std.mem.indexOfScalar(T, list.items, entry.item) == null) continue;
        if (visitor.id(entry.item) != entry.id) continue;
        if (!visitor.receives(entry.item)) continue;
        visitor.visit(entry.item);
    }
}

const TestListedItem = struct { id: u64 };

/// A visitor that runs `script` on its first visit and records each visit.
const TestListedVisitor = struct {
    list: *std.ArrayListUnmanaged(*TestListedItem),
    visited: *std.ArrayListUnmanaged(u64),
    script: *const fn (*std.ArrayListUnmanaged(*TestListedItem)) void,
    skip_odd: bool = false,

    fn id(_: TestListedVisitor, item: *TestListedItem) u64 {
        return item.id;
    }

    /// Items with an odd id stand in for panes kept for undo.
    fn receives(v: TestListedVisitor, item: *TestListedItem) bool {
        return !v.skip_odd or item.id % 2 == 0;
    }

    fn visit(v: TestListedVisitor, item: *TestListedItem) void {
        v.visited.append(std.testing.allocator, item.id) catch unreachable;
        if (v.visited.items.len == 1) v.script(v.list);
    }
};

fn testRemove(list: *std.ArrayListUnmanaged(*TestListedItem), item: *TestListedItem) void {
    const i = std.mem.indexOfScalar(*TestListedItem, list.items, item).?;
    _ = list.swapRemove(i);
}

test "an app-wide fan-out skips a surface an earlier visit removed and visits none it added" {
    const testing = std.testing;
    const S = struct {
        var b: TestListedItem = .{ .id = 2 };
        var c: TestListedItem = .{ .id = 3 };
        var d: TestListedItem = .{ .id = 4 };

        fn script(list: *std.ArrayListUnmanaged(*TestListedItem)) void {
            // A close of a window that holds the last surface, and a split.
            testRemove(list, &c);
            list.append(testing.allocator, &d) catch unreachable;
        }
    };
    var a: TestListedItem = .{ .id = 1 };
    var list: std.ArrayListUnmanaged(*TestListedItem) = .empty;
    defer list.deinit(testing.allocator);
    try list.appendSlice(testing.allocator, &.{ &a, &S.b, &S.c });
    var visited: std.ArrayListUnmanaged(u64) = .empty;
    defer visited.deinit(testing.allocator);

    try forEachListed(testing.allocator, *TestListedItem, &list, TestListedVisitor{
        .list = &list,
        .visited = &visited,
        .script = &S.script,
    });
    try testing.expectEqualSlices(u64, &.{ 1, 2 }, visited.items);
}

test "an app-wide fan-out skips the surfaces that do not receive it" {
    const testing = std.testing;
    const S = struct {
        fn script(_: *std.ArrayListUnmanaged(*TestListedItem)) void {}
    };
    var a: TestListedItem = .{ .id = 2 };
    var b: TestListedItem = .{ .id = 3 };
    var c: TestListedItem = .{ .id = 4 };
    var list: std.ArrayListUnmanaged(*TestListedItem) = .empty;
    defer list.deinit(testing.allocator);
    try list.appendSlice(testing.allocator, &.{ &a, &b, &c });
    var visited: std.ArrayListUnmanaged(u64) = .empty;
    defer visited.deinit(testing.allocator);

    try forEachListed(testing.allocator, *TestListedItem, &list, TestListedVisitor{
        .list = &list,
        .visited = &visited,
        .script = &S.script,
        .skip_odd = true,
    });
    try testing.expectEqualSlices(u64, &.{ 2, 4 }, visited.items);
}

test "an app-wide fan-out skips a new surface at a removed surface's address" {
    const testing = std.testing;
    const S = struct {
        var b: TestListedItem = .{ .id = 2 };

        fn script(list: *std.ArrayListUnmanaged(*TestListedItem)) void {
            // A pane freed (say, disposed from redo history) and a new one
            // made at the same address.
            testRemove(list, &b);
            b = .{ .id = 99 };
            list.append(testing.allocator, &b) catch unreachable;
        }
    };
    var a: TestListedItem = .{ .id = 1 };
    var list: std.ArrayListUnmanaged(*TestListedItem) = .empty;
    defer list.deinit(testing.allocator);
    try list.appendSlice(testing.allocator, &.{ &a, &S.b });
    var visited: std.ArrayListUnmanaged(u64) = .empty;
    defer visited.deinit(testing.allocator);

    try forEachListed(testing.allocator, *TestListedItem, &list, TestListedVisitor{
        .list = &list,
        .visited = &visited,
        .script = &S.script,
    });
    try testing.expectEqualSlices(u64, &.{1}, visited.items);
}

/// A stand-in app for `performChainOnAll` tests. A reload or a closing
/// action overwrites the binding storage the chain came from with another
/// action, as freeing the config that owns it would (a free that leaves
/// valid values, so a stale read fails an assertion instead of ending the
/// test binary).
const TestChainApp = struct {
    const Tag = std.meta.Tag(input.Binding.Action);
    const poison: input.Binding.Action = .clear_screen;

    storage: []input.Binding.Action,
    seen: *std.ArrayListUnmanaged(Tag),

    fn performAllAction(self: TestChainApp, action: input.Binding.Action) !void {
        try self.seen.append(std.testing.allocator, action);
        const closes = switch (action) {
            .close_surface, .close_window, .close_tab => true,
            else => false,
        };
        if (action == .reload_config or closes) {
            @memset(self.storage, poison);
        }
    }
};

fn testChainOnAll(
    chain: []const input.Binding.Action,
    seen: *std.ArrayListUnmanaged(TestChainApp.Tag),
) !void {
    const alloc = std.testing.allocator;
    // The binding storage the chain borrows, as a config's set holds it
    // (a global hotkey passes exactly this: `handleGlobalHotkey`).
    const storage = try alloc.dupe(input.Binding.Action, chain);
    defer alloc.free(storage);
    performChainOnAll(alloc, TestChainApp{ .storage = storage, .seen = seen }, storage);
}

test "an app-wide chain reads the actions after a reload from its own copy" {
    const testing = std.testing;
    var seen: std.ArrayListUnmanaged(TestChainApp.Tag) = .empty;
    defer seen.deinit(testing.allocator);
    try testChainOnAll(&.{ .reload_config, .new_window, .{ .text = "x" } }, &seen);
    try testing.expectEqualSlices(
        TestChainApp.Tag,
        &.{ .reload_config, .new_window, .text },
        seen.items,
    );
}

test "an app-wide chain runs the actions after a closing action from its own copy" {
    const testing = std.testing;
    var seen: std.ArrayListUnmanaged(TestChainApp.Tag) = .empty;
    defer seen.deinit(testing.allocator);
    try testChainOnAll(&.{ .ignore, .close_window, .new_window }, &seen);
    try testing.expectEqualSlices(
        TestChainApp.Tag,
        &.{ .ignore, .close_window, .new_window },
        seen.items,
    );
}

/// Perform an app-wide binding action. If the action is surface-specific
/// then it will be performed on all surfaces. To perform only app-scoped
/// actions, use performAction.
pub fn performAllAction(
    self: *App,
    rt_app: *apprt.App,
    action: input.Binding.Action,
) !void {
    // A named layout is always a snapshot of the focused window. Global
    // bindings normally fan surface actions out to every surface, which would
    // rewrite the same layout once per pane and make iteration order observable.
    if (action == .save_layout or action == .prompt_save_layout) {
        if (self.focusedSurface()) |surface| {
            _ = try surface.performBindingAction(action);
        }
        return;
    }

    // `goto_attention` moves on from the current tab, so fanned out to every
    // surface it would jump once per pane and could end where it started.
    // A global binding runs it once, from the last focused surface.
    if (action == .goto_attention) {
        const surface = self.focusedSurface() orelse
            for (self.surfaces.items) |surface| {
                if (receivesAppWideActions(surface)) break surface.core();
            } else return;
        _ = try surface.performBindingAction(action);
        return;
    }

    switch (action.scope()) {
        // App-scoped actions are handled by the app so that they aren't
        // repeated for each surface (since each surface forwards
        // app-scoped actions back up).
        .app => try self.performAction(
            rt_app,
            action.scoped(.app).?, // asserted through the scope match
        ),

        // Surface-scoped actions are performed on all surfaces in a live
        // tab (`receivesAppWideActions`: not a pane kept hidden for undo).
        // Errors are logged but processing continues. The walk is over the list
        // as it stood (`forEachListed`): an action can free surfaces (a
        // close frees a window's panes, synchronously on Win32; a split
        // can dispose a pane kept for redo) and create them (`new_split`),
        // at an address a freed one had.
        .surface => {
            const Visitor = struct {
                action: input.Binding.Action,

                fn id(_: @This(), surface: *apprt.Surface) u64 {
                    return surface.core().id;
                }

                fn receives(_: @This(), surface: *apprt.Surface) bool {
                    return receivesAppWideActions(surface);
                }

                fn visit(v: @This(), surface: *apprt.Surface) void {
                    _ = surface.core().performBindingAction(v.action) catch |err| {
                        log.warn("error performing binding action on surface id={x} err={}", .{
                            surface.core().id,
                            err,
                        });
                    };
                }
            };
            try forEachListed(self.alloc, *apprt.Surface, &self.surfaces, Visitor{ .action = action });
        },
    }
}

fn performAutomationAction(
    self: *App,
    rt_app: *apprt.App,
    target: apprt.ipc.AutomationActionTarget,
    action_text: []const u8,
) !void {
    const action = input.Binding.Action.parse(action_text) catch |err| switch (err) {
        error.InvalidAction, error.InvalidFormat => return error.InvalidAutomationAction,
    };
    if (!isSafeAutomationAction(action)) return error.UnsafeAutomationAction;
    if (automationActionTargetError(target, action)) |err| return err;

    switch (target) {
        .focused => {
            if (self.focusedSurface()) |surface| {
                _ = try surface.performBindingAction(action);
            } else {
                if (action.scope() != .app) return error.NoAutomationTarget;
                try self.performAction(rt_app, action.scoped(.app).?);
            }
        },
        .surface_id => |id| {
            const surface = self.findSurfaceByID(id) orelse return error.NoAutomationTarget;
            _ = try surface.performBindingAction(action);
        },
    }
}

fn automationActionTargetError(
    target: apprt.ipc.AutomationActionTarget,
    action: input.Binding.Action,
) ?anyerror {
    return switch (target) {
        .focused => null,
        .surface_id => if (action.scope() == .app or action == .save_layout)
            error.InvalidAutomationTarget
        else
            null,
    };
}

/// Actions that `+perform-action` may invoke over IPC.
///
/// Anything that can put bytes on the pty is excluded:
///
///   - `end_key_sequence` resolves to `endKeySequence(.flush, ...)`, which
///     writes the pending key-sequence queue to the terminal.
///   - `clear_screen` reaches `Termio.clearScreen`, which sends `0x0C` (FF)
///     to the child when the cursor is at a prompt, and also erases the
///     full scrollback without regard to `readonly`.
///
/// This is only the boundary for the `.perform_action` IPC request kind.
/// The `.new_window` kind on the same pipe carries argv and is filtered
/// separately in `apprt/win32/ipc_server.zig` (`applyNewWindowArguments`); the pipe
/// itself is restricted to the same user and is not a privilege boundary.
///
/// New action variants default to unsafe until they are reviewed.
fn isSafeAutomationAction(action: input.Binding.Action) bool {
    return switch (action) {
        .ignore,
        .search,
        .navigate_search,
        .search_selection,
        .start_search,
        .end_search,
        .reset,
        .copy_to_clipboard,
        .copy_url_to_clipboard,
        .copy_title_to_clipboard,
        .increase_font_size,
        .decrease_font_size,
        .reset_font_size,
        .set_font_size,
        .prompt_surface_title,
        .prompt_tab_title,
        .set_surface_title,
        .set_tab_title,
        .select_all,
        .scroll_to_top,
        .scroll_to_bottom,
        .scroll_to_selection,
        .scroll_to_row,
        .scroll_page_up,
        .scroll_page_down,
        .scroll_page_fractional,
        .scroll_page_lines,
        .adjust_selection,
        .jump_to_prompt,
        .new_window,
        .launch_layout,
        .save_layout,
        .new_tab,
        .previous_tab,
        .next_tab,
        .last_tab,
        .goto_tab,
        .move_tab,
        .move_tab_to_new_window,
        .toggle_tab_overview,
        .cycle_focus_region,
        .new_split,
        .goto_split,
        .goto_window,
        .goto_attention,
        .toggle_split_zoom,
        .toggle_readonly,
        .resize_split,
        .equalize_splits,
        .reset_window_size,
        .inspector,
        .show_gtk_inspector,
        .show_on_screen_keyboard,
        .open_config,
        .reload_config,
        .close_surface,
        .close_tab,
        .close_window,
        .close_all_windows,
        .toggle_maximize,
        .toggle_fullscreen,
        .toggle_window_decorations,
        .toggle_window_float_on_top,
        .toggle_secure_input,
        .toggle_mouse_reporting,
        .toggle_command_palette,
        .toggle_quick_select,
        .toggle_copy_mode,
        .toggle_quick_terminal,
        .toggle_visibility,
        .toggle_background_opacity,
        .check_for_updates,
        .activate_key_table,
        .activate_key_table_once,
        .deactivate_key_table,
        .deactivate_all_key_tables,
        .quit,
        => true,

        else => false,
    };
}

test "named layout automation save requires the focused target" {
    const action = try input.Binding.Action.parse("save_layout:demo");
    try std.testing.expect(automationActionTargetError(.focused, action) == null);
    try std.testing.expectEqual(
        error.InvalidAutomationTarget,
        automationActionTargetError(.{ .surface_id = 42 }, action).?,
    );
}

/// Redraw a surface on runtimes that draw on the UI thread (the fork's
/// handler; the 1.4 merge dropped it with upstream's GTK GL-area removal).
fn redrawSurface(
    self: *App,
    rt_app: *apprt.App,
    surface: *apprt.Surface,
) !void {
    if (!self.hasRtSurface(surface)) return;

    _ = try rt_app.performAction(
        .{ .surface = surface.core() },
        .render,
        {},
    );
}

/// Handle a surface message
fn surfaceMessage(self: *App, envelope: apprt.surface.Envelope) !void {
    // The surface may have closed before we handled the message, and a new
    // surface may have been allocated at its address since: find it by id.
    const surface = self.findSurfaceByID(envelope.surface_id) orelse {
        // Not a problem, but the queued payload may own memory.
        var dropped = envelope.message;
        dropped.deinit();
        return;
    };
    // Only the UI thread advances this counter, under the renderer mutex
    // so the reader snapshots it with the state that produced the message.
    const reset = surface.io.terminal_stream.handler.surface_mailbox.binding_reset;
    const msg = envelope.take(reset) orelse return;
    try surface.handleMessage(msg);
}

fn hasSurface(self: *const App, surface: *const Surface) bool {
    for (self.surfaces.items) |v| {
        if (v.core() == surface) return true;
    }

    return false;
}

/// Search for a surface by a 64 bit unique ID.
pub fn findSurfaceByID(self: *const App, id: u64) ?*Surface {
    for (self.surfaces.items) |v| {
        const surface: *Surface = v.core();
        if (surface.id == id) return surface;
    }

    return null;
}

/// True if `rt_surface` is still one of the app's surfaces and is the
/// surface whose core id is `id`, not a new one at a freed one's address.
/// Reads the surface only once it is found in the list.
pub fn hasSurfaceInstance(self: *const App, rt_surface: *apprt.Surface, id: u64) bool {
    for (self.surfaces.items) |v| {
        if (v == rt_surface) return v.core().id == id;
    }

    return false;
}

fn hasRtSurface(self: *const App, surface: *apprt.Surface) bool {
    for (self.surfaces.items) |v| {
        if (v == surface) return true;
    }

    return false;
}

/// The message types that can be sent to the app thread.
pub const Message = union(enum) {
    // Open the configuration file
    open_config: OpenConfig,

    /// Create a new terminal window.
    new_window: NewWindow,

    /// Produce a read-only automation window snapshot on the app thread.
    automation_window_list: *AutomationWindowListRequest,

    /// Perform a safe parsed keybinding action on the app thread.
    automation_action: *AutomationActionRequest,

    /// Perform a stable automation verb on the app thread.
    automation_command: *AutomationCommandRequest,

    /// Close a surface. This notifies the runtime that a surface
    /// should close.
    close: *Surface,

    /// Quit
    quit: void,

    /// A message for a specific surface. The surface may be freed, and its
    /// address reused, before the message is handled.
    surface_message: apprt.surface.Envelope,

    /// Redraw a surface. This only has an effect for runtimes that
    /// use single-threaded draws. To redraw a surface for all runtimes,
    /// wake up the renderer thread. The renderer thread will send this
    /// message if it needs to.
    redraw_surface: *apprt.Surface,

    pub fn deinit(self: Message, alloc: Allocator) void {
        switch (self) {
            .new_window => |message| message.deinit(alloc),
            .automation_window_list => |request| request.release(),
            .automation_action => |request| request.release(),
            .automation_command => |request| request.release(),
            .surface_message => |payload| {
                var message = payload.message;
                message.deinit();
            },
            else => {},
        }
    }

    pub const AutomationRequestLifecycle = struct {
        pub const State = enum(u8) {
            pending,
            claimed,
            completed,
            cancelled,
        };

        state: std.atomic.Value(u8),
        deadline_ms: u64,
        now_ms: *const fn () u64,

        pub fn init(deadline_ms: u64, now_ms: *const fn () u64) @This() {
            return .{
                .state = .init(@backingInt(State.pending)),
                .deadline_ms = deadline_ms,
                .now_ms = now_ms,
            };
        }

        pub fn load(self: *const @This()) State {
            return @fromBackingInt(@intCast(self.state.load(.acquire)));
        }

        pub fn claim(self: *@This()) bool {
            if (self.state.cmpxchgStrong(
                @backingInt(State.pending),
                @backingInt(State.claimed),
                .acq_rel,
                .acquire,
            ) != null) return false;

            // Recheck only after winning the claim. Checking first leaves a
            // preemption window where the deadline can pass before the CAS.
            // Equality is the documented zero-timeout one-attempt window.
            if (self.now_ms() <= self.deadline_ms) return true;
            const observed = self.state.cmpxchgStrong(
                @backingInt(State.claimed),
                @backingInt(State.cancelled),
                .acq_rel,
                .acquire,
            );
            std.debug.assert(observed == null);
            return false;
        }

        pub fn cancel(self: *@This()) bool {
            return self.state.cmpxchgStrong(
                @backingInt(State.pending),
                @backingInt(State.cancelled),
                .acq_rel,
                .acquire,
            ) == null;
        }

        pub fn complete(self: *@This()) void {
            std.debug.assert(self.load() == .claimed);
            self.state.store(@backingInt(State.completed), .release);
        }
    };

    pub const AutomationWindowListRequest = struct {
        alloc: Allocator,
        refs: std.atomic.Value(u32) = .init(1),
        lifecycle: AutomationRequestLifecycle,
        result: ?[]u8 = null,
        err: ?anyerror = null,

        pub fn create(
            alloc: Allocator,
            deadline_ms: u64,
            now_ms: *const fn () u64,
        ) !*@This() {
            const request = try alloc.create(@This());
            request.* = .{
                .alloc = alloc,
                .lifecycle = .init(deadline_ms, now_ms),
            };
            return request;
        }

        pub fn retain(self: *@This()) void {
            _ = self.refs.fetchAdd(1, .monotonic);
        }

        pub fn release(self: *@This()) void {
            if (self.refs.fetchSub(1, .acq_rel) != 1) return;
            if (self.result) |result| self.alloc.free(result);
            self.alloc.destroy(self);
        }

        pub fn takeResult(self: *@This()) ?[]u8 {
            const result = self.result;
            self.result = null;
            return result;
        }
    };

    pub const AutomationActionRequest = struct {
        alloc: Allocator,
        refs: std.atomic.Value(u32) = .init(1),
        target: apprt.ipc.AutomationActionTarget,
        action_text: []const u8,
        lifecycle: AutomationRequestLifecycle,
        err: ?anyerror = null,

        pub fn create(
            alloc: Allocator,
            target: apprt.ipc.AutomationActionTarget,
            action_text: []const u8,
            deadline_ms: u64,
            now_ms: *const fn () u64,
        ) !*@This() {
            const request = try alloc.create(@This());
            errdefer alloc.destroy(request);
            request.* = .{
                .alloc = alloc,
                .target = target,
                .action_text = try alloc.dupe(u8, action_text),
                .lifecycle = .init(deadline_ms, now_ms),
            };
            return request;
        }

        pub fn retain(self: *@This()) void {
            _ = self.refs.fetchAdd(1, .monotonic);
        }

        pub fn release(self: *@This()) void {
            if (self.refs.fetchSub(1, .acq_rel) != 1) return;
            self.alloc.free(self.action_text);
            self.alloc.destroy(self);
        }
    };

    pub const AutomationCommandRequest = struct {
        alloc: Allocator,
        refs: std.atomic.Value(u32) = .init(1),
        command: apprt.ipc.AutomationCommand,
        lifecycle: AutomationRequestLifecycle,
        err: ?anyerror = null,

        pub fn create(
            alloc: Allocator,
            command: apprt.ipc.AutomationCommand,
            deadline_ms: u64,
            now_ms: *const fn () u64,
        ) !*@This() {
            const request = try alloc.create(@This());
            errdefer alloc.destroy(request);
            const owned: apprt.ipc.AutomationCommand = switch (command) {
                .new_tab => |value| .{ .new_tab = .{
                    .target = value.target,
                    .working_directory = if (value.working_directory) |cwd| try alloc.dupe(u8, cwd) else null,
                } },
                .new_split => |value| .{ .new_split = .{
                    .target = value.target,
                    .direction = value.direction,
                    .working_directory = if (value.working_directory) |cwd| try alloc.dupe(u8, cwd) else null,
                } },
                .focus => |target| .{ .focus = target },
                .send_text => |value| .{ .send_text = .{
                    .target = value.target,
                    .text = try alloc.dupe(u8, value.text),
                } },
                .toggle_quick_terminal => .toggle_quick_terminal,
            };
            request.* = .{
                .alloc = alloc,
                .command = owned,
                .lifecycle = .init(deadline_ms, now_ms),
            };
            return request;
        }

        pub fn retain(self: *@This()) void {
            _ = self.refs.fetchAdd(1, .monotonic);
        }

        pub fn release(self: *@This()) void {
            if (self.refs.fetchSub(1, .acq_rel) != 1) return;
            switch (self.command) {
                .new_tab => |value| if (value.working_directory) |cwd| self.alloc.free(cwd),
                .new_split => |value| if (value.working_directory) |cwd| self.alloc.free(cwd),
                .send_text => |value| self.alloc.free(value.text),
                .focus, .toggle_quick_terminal => {},
            }
            self.alloc.destroy(self);
        }
    };

    const NewWindow = struct {
        /// The parent surface
        parent: ?*Surface = null,

        /// Optional CLI-style arguments forwarded from a platform IPC path.
        arguments: ?[]const [:0]const u8 = null,

        pub fn deinit(self: NewWindow, alloc: Allocator) void {
            if (self.arguments) |arguments| {
                for (arguments) |arg| alloc.free(arg);
                alloc.free(arguments);
            }
        }
    };

    pub const OpenConfig = enum {
        /// Open the config in the OS default editor.
        os_open,
        /// Open the config in a new window using $EDITOR or $VISUAL
        new_window,
    };
};

test "queued automation messages release consumer ownership during teardown" {
    const action_request = try Message.AutomationActionRequest.create(
        std.testing.allocator,
        .focused,
        "new_tab",
        std.math.maxInt(u64),
        automationTestNow,
    );
    action_request.retain();
    action_request.release();
    (Message{ .automation_action = action_request }).deinit(std.testing.allocator);

    const list_request = try Message.AutomationWindowListRequest.create(
        std.testing.allocator,
        std.math.maxInt(u64),
        automationTestNow,
    );
    list_request.retain();
    list_request.release();
    (Message{ .automation_window_list = list_request }).deinit(std.testing.allocator);

    const focus_request = try Message.AutomationCommandRequest.create(
        std.testing.allocator,
        .{ .focus = .{ .surface_id = 42 } },
        std.math.maxInt(u64),
        automationTestNow,
    );
    focus_request.retain();
    focus_request.release();
    (Message{ .automation_command = focus_request }).deinit(std.testing.allocator);

    const text_request = try Message.AutomationCommandRequest.create(
        std.testing.allocator,
        .{ .send_text = .{ .target = .{ .surface_id = 42 }, .text = "hello" } },
        std.math.maxInt(u64),
        automationTestNow,
    );
    text_request.retain();
    text_request.release();
    (Message{ .automation_command = text_request }).deinit(std.testing.allocator);

    const tab_request = try Message.AutomationCommandRequest.create(
        std.testing.allocator,
        .{ .new_tab = .{ .target = .focused, .working_directory = "C:\\src" } },
        std.math.maxInt(u64),
        automationTestNow,
    );
    tab_request.retain();
    tab_request.release();
    (Message{ .automation_command = tab_request }).deinit(std.testing.allocator);

    const split_request = try Message.AutomationCommandRequest.create(
        std.testing.allocator,
        .{ .new_split = .{
            .target = .{ .surface_id = 42 },
            .direction = .down,
            .working_directory = "C:\\src",
        } },
        std.math.maxInt(u64),
        automationTestNow,
    );
    split_request.retain();
    split_request.release();
    (Message{ .automation_command = split_request }).deinit(std.testing.allocator);
}

var automation_test_now_ms: u64 = 0;

fn automationTestNow() u64 {
    return automation_test_now_ms;
}

test "automation request cancellation prevents late consumer execution" {
    var lifecycle: Message.AutomationRequestLifecycle = .init(100, automationTestNow);
    try std.testing.expect(lifecycle.cancel());
    try std.testing.expect(!lifecycle.claim());
    try std.testing.expectEqual(
        Message.AutomationRequestLifecycle.State.cancelled,
        lifecycle.load(),
    );
}

test "claimed automation request cannot report an ambiguous timeout" {
    var lifecycle: Message.AutomationRequestLifecycle = .init(100, automationTestNow);
    try std.testing.expect(lifecycle.claim());
    try std.testing.expect(!lifecycle.cancel());
    try std.testing.expectEqual(
        Message.AutomationRequestLifecycle.State.claimed,
        lifecycle.load(),
    );
    lifecycle.complete();
    try std.testing.expectEqual(
        Message.AutomationRequestLifecycle.State.completed,
        lifecycle.load(),
    );
}

test "automation request can be claimed on the exact deadline tick" {
    automation_test_now_ms = 100;
    defer automation_test_now_ms = 0;
    var lifecycle: Message.AutomationRequestLifecycle = .init(100, automationTestNow);
    try std.testing.expect(lifecycle.claim());
    try std.testing.expectEqual(
        Message.AutomationRequestLifecycle.State.claimed,
        lifecycle.load(),
    );
}

test "automation request cannot be claimed after the deadline tick" {
    automation_test_now_ms = 101;
    defer automation_test_now_ms = 0;
    var lifecycle: Message.AutomationRequestLifecycle = .init(100, automationTestNow);
    try std.testing.expect(!lifecycle.claim());
    try std.testing.expectEqual(
        Message.AutomationRequestLifecycle.State.cancelled,
        lifecycle.load(),
    );
}

/// Mailbox is the way that other threads send the app thread messages.
pub const Mailbox = struct {
    /// The type used for sending messages to the app thread.
    pub const Queue = BlockingQueue(Message, 64);

    rt_app: *apprt.App,
    mailbox: *Queue,

    /// Send a message to the surface.
    pub fn push(self: Mailbox, msg: Message, timeout: Queue.Timeout) Queue.Size {
        const result = self.mailbox.push(global.io(), msg, timeout);

        // Wake up our app loop
        self.rt_app.wakeup();

        return result;
    }
};

// Wasm API.
pub const Wasm = if (!builtin.target.isWasm()) struct {} else struct {
    const wasm = @import("os/wasm.zig");
    const alloc = wasm.alloc;

    // export fn app_new(config: *Config) ?*App {
    //     return app_new_(config) catch |err| { log.err("error initializing app err={}", .{err});
    //         return null;
    //     };
    // }
    //
    // fn app_new_(config: *Config) !*App {
    //     const app = try App.create(alloc, config);
    //     errdefer app.destroy();
    //
    //     const result = try alloc.create(App);
    //     result.* = app;
    //     return result;
    // }
    //
    // export fn app_free(ptr: ?*App) void {
    //     if (ptr) |v| {
    //         v.destroy();
    //         alloc.destroy(v);
    //     }
    // }
};
