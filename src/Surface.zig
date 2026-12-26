//! Surface represents a single terminal "surface". A terminal surface is
//! a minimal "widget" where the terminal is drawn and responds to events
//! such as keyboard and mouse. Each surface also creates and owns its pty
//! session.
//!
//! The word "surface" is used because it is left to the higher level
//! application runtime to determine if the surface is a window, a tab,
//! a split, a preview pane in a larger window, etc. This struct doesn't care:
//! it just draws and responds to events. The events come from the application
//! runtime so the runtime can determine when and how those are delivered
//! (i.e. with focus, without focus, and so on).
const Surface = @This();

const apprt = @import("apprt.zig");
pub const Mailbox = apprt.surface.Mailbox;
pub const Message = apprt.surface.Message;

const std = @import("std");
const build_config = @import("build_config.zig");
const builtin = @import("builtin");
const assert = @import("quirks.zig").inlineAssert;
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const global = @import("global.zig");
const oni = @import("oniguruma");
const simd = @import("simd/main.zig");
const crash = @import("crash/main.zig");
const unicode = @import("unicode/main.zig");
const rendererpkg = @import("renderer.zig");
const thread_role = @import("sync/thread_role.zig");
const termio = @import("termio.zig");
const font = @import("font/main.zig");
const Command = @import("Command.zig");
const terminal = @import("terminal/main.zig");
const configpkg = @import("config.zig");
const configUrl = @import("config/url.zig");
const Duration = configpkg.Config.Duration;
const input = @import("input.zig");
const App = @import("App.zig");
const internal_os = @import("os/main.zig");
const inspectorpkg = @import("inspector/main.zig");
const SurfaceMouse = @import("surface_mouse.zig");
const ProcessInfo = @import("pty.zig").ProcessInfo;

const log = std.log.scoped(.surface);

// The renderer implementation to use.
const Renderer = rendererpkg.Renderer;

fn syncBenchmarkMemoryGeometry(self: *Surface) void {
    if (comptime @hasDecl(apprt.Surface, "setBenchmarkMemoryGeometry")) {
        const grid = self.size.grid();
        self.rt_surface.setBenchmarkMemoryGeometry(
            self.size.screen.width,
            self.size.screen.height,
            self.size.cell.width,
            self.size.cell.height,
            @intCast(grid.columns),
            @intCast(grid.rows),
        );
    }
}

pub fn noteBenchmarkIoReaderSpawned(self: *Surface) void {
    if (comptime @hasDecl(apprt.Surface, "noteBenchmarkIoReaderSpawned")) {
        self.rt_surface.noteBenchmarkIoReaderSpawned(self.id);
    }
}

/// Record IO-thread startup from the worker itself. Emitting these stages
/// after `spawn` returns on the parent can race the worker's reader-thread
/// stage and make the benchmark snapshots appear out of causal order.
pub fn noteBenchmarkIoThreadStarted(self: *Surface) void {
    if (comptime @hasDecl(apprt.Surface, "noteBenchmarkIoThreadSpawned")) {
        self.rt_surface.noteBenchmarkIoThreadSpawned(self.id);
    }
    if (comptime @hasDecl(apprt.Surface, "noteBenchmarkMemoryStage")) {
        self.rt_surface.noteBenchmarkMemoryStage(.threads_started, self.id);
    }
}

/// Minimum window size in cells. This is used to prevent the window from
/// being resized to a size that is too small to be useful. These defaults
/// are chosen to match the default size of Mac's Terminal.app, but is
/// otherwise somewhat arbitrary.
pub const min_window_width_cells: u32 = 10;
pub const min_window_height_cells: u32 = 4;

/// Minimum size in cells that the running program can resize the window
/// to (CSI 8 t). This is larger than the minimum window size so that a
/// program can't shrink the window to hide its output.
const min_resize_width_cells: u32 = 40;
const min_resize_height_cells: u32 = 10;

/// The maximum number of key tables that can be active at any
/// given time. `activate_key_table` calls after this are ignored.
const max_active_key_tables = 8;
const copy_mode_table_name = "copy_mode";

/// One entry on the active key-table stack.
const KeyTableEntry = struct {
    set: *const input.Binding.Set,
    once: bool,
};

/// Stable identity for one physical key across press/release modifier-state
/// changes. Live modifiers belong to binding lookup, not release pairing.
const KeyPressIdentity = struct {
    key: input.Key,
    unshifted_codepoint: u21,

    fn fromEvent(event: input.KeyEvent) KeyPressIdentity {
        return .{
            .key = event.key,
            .unshifted_codepoint = event.unshifted_codepoint,
        };
    }

    fn eql(self: KeyPressIdentity, other: KeyPressIdentity) bool {
        if (self.key != .unidentified or other.key != .unidentified) {
            return self.key == other.key;
        }
        return self.unshifted_codepoint == other.unshifted_codepoint;
    }
};

/// Unique ID used to identify this surface for IPC purposes. It is
/// exposed to the commands running in surfaces as the environment variable
/// GHOSTTY_SURFACE_ID. It must not be zero as zero is used to incicate a null
/// value when communicating an ID over DBus as DBus does not allow null/maybe
/// values.
id: u64,

/// Allocator
alloc: Allocator,

/// The app that this surface is attached to.
app: *App,

/// The windowing system surface and app.
rt_app: *apprt.runtime.App,
rt_surface: *apprt.runtime.Surface,

/// The font structures
font_grid_key: font.SharedGridSet.Key,
font_size: font.face.DesiredSize,
font_metrics: font.Metrics,

/// This keeps track of if the font size was ever modified. If it wasn't,
/// then config reloading will change the font. If it was manually adjusted,
/// we don't change it on config reload since we assume the user wants
/// a specific size.
font_size_adjusted: bool,

/// The renderer for this surface.
renderer: Renderer,

/// Both Win32 backends complete frames synchronously in the UI paint.
/// Keep the latest result here across backend switches and mailbox stalls.
renderer_health: rendererpkg.Health = .healthy,
renderer_health_pending: bool = false,

/// The render state
renderer_state: rendererpkg.State,

/// The renderer thread manager
renderer_thread: rendererpkg.Thread,

/// The actual thread
renderer_thr: std.Thread,

/// Mouse state.
mouse: Mouse,

/// Keyboard input state.
keyboard: Keyboard,

/// A currently pressed key. This is used so that we can send a keyboard
/// release event when the surface is unfocused. Note that when the surface
/// is refocused, a key press event may not be sent again -- this depends
/// on the apprt (UI framework) in use, but we want to consistently send
/// a release.
///
/// This is only sent when a keypress event results in a key event being
/// sent to the pty. If it is consumed by a keybinding or other action,
/// this is not set.
///
/// Also note the utf8 value is not valid for this event so some unfocused
/// release events may not send exactly the right data within Kitty keyboard
/// events. This seems unspecified in the spec so for now I'm okay with
/// this. Plus, its only for release events where the key text is far
/// less important.
pressed_key: ?input.KeyEvent = null,

/// The hash value of the last keybinding trigger that we performed. This
/// is only set if the last key input matched a keybinding, consumed it,
/// and performed it. This is used to prevent sending release/repeat events
/// for handled bindings.
last_binding_trigger: u64 = 0,

/// The terminal IO handler.
io: termio.Termio,
io_thread: termio.Thread,
io_thr: std.Thread,
terminal_output_transport: apprt.surface.TerminalOutputTransport = .{},

/// Terminal inspector
inspector: ?*inspectorpkg.Inspector = null,

/// All our sizing information.
size: rendererpkg.Size,

/// Holds the terminal's resizes while the apprt changes the font and the
/// size together. See `beginResizeBatch`.
resize_batch: ResizeBatch = .{},

/// The configuration derived from the main config. We "derive" it so that
/// we don't have a shared pointer hanging around that we need to worry about
/// the lifetime of. This makes updating config at runtime easier.
config: DerivedConfig,

/// The conditional state of the configuration. This can affect
/// how certain configurations take effect such as light/dark mode.
/// This is managed completely by Ghostty core but an apprt action
/// is sent whenever this changes.
config_conditional_state: configpkg.ConditionalState,

/// This is set to true if our IO thread notifies us our child exited.
/// This is used to determine if we need to confirm, hold open, etc.
child_exited: bool = false,

/// We maintain our focus state and assume we're focused by default.
/// If we're not initially focused then apprts can call focusCallback
/// to let us know.
focused: bool = true,

/// Tracks whether the surface is currently visible or fully occluded.
visible: bool = true,

/// Used to determine whether to continuously scroll.
selection_scroll_active: bool = false,

/// True while the built-in copy-mode key table owns keyboard input and
/// the terminal selection is acting as its cursor/anchor.
copy_mode_active: bool = false,

/// Screen whose selection currently anchors copy mode. Terminal output can
/// switch between the primary and alternate screens while the modal key table
/// remains active, so selection actions use this to re-anchor on the new one.
copy_mode_screen: ?terminal.ScreenSet.Key = null,

/// True if the surface is in read-only mode. When read-only, no input
/// is sent to the PTY but terminal-level operations like selections,
/// (native) scrolling, and copy keybinds still work. Warn before quit is
/// always enabled in this state.
readonly: bool = false,

/// Used to send notifications that long running commands have finished.
/// Requires that shell integration be active. Should represent a nanosecond
/// precision timestamp. It does not necessarily need to correspond to the
/// actual time, but we must be able to compare two subsequent timestamps to get
/// the wall clock time that has elapsed between timestamps.
command_timer: ?std.Io.Timestamp = null,

/// Last terminal progress report, retained so re-enabling progress-style
/// can restore the current native progress surface without waiting for
/// another OSC 9;4 update.
last_progress_report: ?terminal.osc.Command.ProgressReport = null,

/// Search state
search: ?Search = null,
search_generation: std.atomic.Value(u64) = .init(0),
search_query_options: terminal.search.QueryOptions = .{},

/// Used to rate limit BEL handling.
last_bell_time: ?std.Io.Timestamp = null,

/// The effect of an input event. This can be used by callers to take
/// the appropriate action after an input event. For example, key
/// input can be forwarded to the OS for further processing if it
/// wasn't handled in any way by Ghostty.
pub const InputEffect = enum {
    /// The input was not handled in any way by Ghostty and should be
    /// forwarded to other subsystems (i.e. the OS) for further
    /// processing.
    ignored,

    /// The input was handled and consumed by Ghostty.
    consumed,

    /// The input resulted in a close event for this surface so
    /// the surface, runtime surface, etc. pointers may all be
    /// unsafe to use so exit immediately.
    closed,
};

/// The search state for the surface.
const Search = struct {
    surface: *Surface,
    state: terminal.search.Thread,
    thread: std.Thread,

    /// Set before the search thread is told to stop. The app thread joins
    /// that thread in `deinit` and cannot drain the app mailbox meanwhile,
    /// so once this is set the search thread sends nothing more, and a push
    /// already waiting for room gives up (see `pushSearchMessage`).
    stopping: std.atomic.Value(bool) = .init(false),

    pub fn deinit(self: *Search) void {
        self.stopping.store(true, .release);

        // Notify the thread to stop
        self.state.stop.notify() catch |err| log.err(
            "error notifying search thread to stop, may stall err={}",
            .{err},
        );

        // Wait for the OS thread to quit
        self.thread.join();

        // Now it is safe to deinit the state
        self.state.deinit();
    }
};

test "Surface: ending a search does not wait for room in a full app mailbox" {
    // The app thread joins the search thread when a search ends and cannot
    // drain the app mailbox meanwhile, so a search thread waiting for room
    // in it would never finish. This drives `Search.deinit`, which
    // `endSearch`, `setSearchQuery("")` and `deinit` all end with.
    const testing = std.testing;
    const alloc = testing.allocator;
    const io = testing.io;

    // The test thread is the app thread that owns the search (PLAN.md §2.7
    // RQ8); the search thread's threadMain enters .search itself.
    const role = thread_role.fixture(.ui);
    defer role.exit();

    var t: terminal.Terminal = try .init(io, alloc, .{ .cols = 20, .rows = 4 });
    defer t.deinit(alloc);
    {
        var stream = t.vtStream();
        defer stream.deinit();
        stream.nextSlice("needle\r\nneedle\r\nneedle");
    }
    var mutex: rendererpkg.StateMutex = .{};

    // Only the fields that starting a search, its event callback and the
    // app wakeup read are set; the rest is zeroed so that a new read of an
    // unset pointer faults instead of reading garbage.
    const app = try alloc.create(App);
    defer alloc.destroy(app);
    @memset(std.mem.asBytes(app), 0);
    app.mailbox = .{};
    // No UI thread: waking the app returns without reading other fields.
    const rt_app = try alloc.create(apprt.runtime.App);
    defer alloc.destroy(rt_app);
    @memset(std.mem.asBytes(rt_app), 0);
    rt_app.ui_thread_id = 0;

    const surface = try alloc.create(Surface);
    defer alloc.destroy(surface);
    @memset(std.mem.asBytes(surface), 0);
    surface.alloc = alloc;
    surface.app = app;
    surface.rt_app = rt_app;
    surface.renderer_state.mutex = &mutex;
    surface.renderer_state.terminal = &t;
    surface.visible = true;
    surface.focused = true;
    surface.search = null;
    surface.search_generation = .init(0);
    surface.search_query_options = .{};

    // Fill the app mailbox but for one slot, as a stalled app thread with
    // busy panes would. The search's first event (the total) takes it, and
    // the next, the viewport matches with their arena, waits for room; the
    // testing allocator then checks that dropping it freed the arena.
    while (app.mailbox.push(io, .quit, .instant) > 0) {}
    app.mailbox.pop(io).?.deinit(alloc);
    defer while (app.mailbox.pop(io)) |message| message.deinit(alloc);

    // Start a search; its first results wait for room in the mailbox.
    try testing.expect(try surface.setSearchQuery("needle", .{}));
    var search_waited = false;
    const waiting: std.Io.Timestamp = .now(io, .awake);
    while (waiting.untilNow(io, .awake).toNanoseconds() < 10 * std.time.ns_per_s) {
        app.mailbox.mutex.lockUncancelable(io);
        search_waited = app.mailbox.not_full_waiters > 0;
        app.mailbox.mutex.unlock(io);
        if (search_waited) break;
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }

    // End the search on another thread, as the app thread would.
    const Ender = struct {
        fn run(search: *Search, done: *std.Io.Event) void {
            // As the app thread: the search's deinit stops its QuerySearch,
            // which locks (PLAN.md §2.7 RQ9, §19.5).
            const app_thread = thread_role.enter(.ui);
            defer app_thread.exit();
            search.deinit();
            done.set(std.testing.io);
        }
    };
    var done: std.Io.Event = .unset;
    const ender = std.Thread.spawn(.{}, Ender.run, .{ &surface.search.?, &done }) catch |err| {
        while (app.mailbox.pop(io)) |message| message.deinit(alloc);
        surface.search.?.deinit();
        surface.search = null;
        return err;
    };
    const ended = if (done.waitTimeout(io, .{ .duration = .{
        .raw = .fromSeconds(10),
        .clock = .awake,
    } })) |_| true else |_| false;
    if (!ended) {
        // Make room so the search thread, and with it the join, can finish.
        while (true) {
            while (app.mailbox.pop(io)) |message| message.deinit(alloc);
            done.waitTimeout(io, .{ .duration = .{
                .raw = .fromMilliseconds(1),
                .clock = .awake,
            } }) catch continue;
            break;
        }
    }
    ender.join();
    surface.search = null;
    try testing.expect(search_waited);
    try testing.expect(ended);
}

/// Mouse state for the surface.
const Mouse = struct {
    /// The last tracked mouse button state by button, indexed by the
    /// button's enum value. `max` is the largest value, not a count, so
    /// the array needs one more slot than that to hold every button.
    click_state: [input.MouseButton.max + 1]input.MouseButtonState = @splat(.release),

    /// The last mods state when the last mouse button (whatever it was) was
    /// pressed or release.
    mods: input.Mods = .{},

    /// The point at which the left mouse click happened. This is in screen
    /// coordinates so that scrolling preserves the location.
    ///
    /// The pin lives in the PageList of `left_click_screen`, and RIS destroys
    /// the alternate screen with every pin it tracks, so read it only through
    /// `activeLeftClickPin` and `leftClickPageList`, which also check the
    /// screen's generation.
    left_click_pin: ?*terminal.Pin = null,
    left_click_screen: terminal.ScreenSet.Key = .primary,
    left_click_screen_generation: usize = 0,

    /// The starting xpos/ypos of the left click. Note that if scrolling occurs,
    /// these will point to different "cells", but the xpos/ypos will stay
    /// stable during scrolling relative to the surface.
    left_click_xpos: f64 = 0,
    left_click_ypos: f64 = 0,

    /// The count of clicks to count double and triple clicks and so on.
    /// The left click time was the last time the left click was done. This
    /// is always set on the first left click.
    left_click_count: u8 = 0,
    left_click_time: std.Io.Timestamp = undefined,

    /// The last x/y sent for mouse reports.
    event_point: ?terminal.point.Coordinate = null,

    /// The pressure stage for the mouse. This should always be none if
    /// the mouse is not pressed.
    pressure_stage: input.MousePressureStage = .none,

    /// Pending scroll amounts for high-precision scrolls
    pending_scroll_x: f64 = 0,
    pending_scroll_y: f64 = 0,

    /// True if the mouse is hidden
    hidden: bool = false,

    /// True if the mouse position is currently over a link.
    over_link: bool = false,

    /// The last x/y in the cursor position for links. We use this to
    /// only process link hover events when the mouse actually moves cells.
    link_point: ?terminal.point.Coordinate = null,

    /// Return the PageList that owns the left-click pin, or null if the screen
    /// has been removed/reinitialized since the pin was tracked.
    fn leftClickPageList(self: *const Mouse, screens: *const terminal.ScreenSet) ?*terminal.PageList {
        if (screens.generation(self.left_click_screen) != self.left_click_screen_generation) return null;
        const screen = screens.get(self.left_click_screen) orelse return null;
        return &screen.pages;
    }

    /// Return the left-click pin only if it still belongs to the active screen.
    pub fn activeLeftClickPin(self: *const Mouse, screens: *const terminal.ScreenSet) ?*terminal.Pin {
        const pin = self.left_click_pin orelse return null;
        if (self.left_click_screen != screens.active_key) return null;
        _ = self.leftClickPageList(screens) orelse return null;
        return pin;
    }
};

test "Surface: a left-click pin does not outlive its screen" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var t: terminal.Terminal = try .init(testing.io, alloc, .{ .cols = 10, .rows = 5 });
    defer t.deinit(alloc);

    // Click on the alternate screen.
    _ = try t.switchScreen(.alternate);
    const pages = &t.screens.active.pages;
    const pin = try pages.trackPin(pages.pin(.{ .viewport = .{} }).?);
    const mouse: Mouse = .{
        .left_click_pin = pin,
        .left_click_screen = .alternate,
        .left_click_screen_generation = t.screens.generation(.alternate),
    };
    try testing.expectEqual(pin, mouse.activeLeftClickPin(&t.screens).?);

    // An ordinary switch away and back keeps the pin, so a selection can
    // continue once its screen is active again.
    _ = try t.switchScreen(.primary);
    try testing.expect(mouse.activeLeftClickPin(&t.screens) == null);
    try testing.expectEqual(pages, mouse.leftClickPageList(&t.screens).?);
    _ = try t.switchScreen(.alternate);
    try testing.expectEqual(pin, mouse.activeLeftClickPin(&t.screens).?);

    // RIS destroys the alternate screen and the pin with it. Re-entering the
    // alternate screen creates a new one under the same key, which must not
    // resolve the pin, or untrack it from a PageList it never belonged to.
    t.fullReset();
    _ = try t.switchScreen(.alternate);
    try testing.expect(mouse.activeLeftClickPin(&t.screens) == null);
    try testing.expect(mouse.leftClickPageList(&t.screens) == null);
}

/// Keyboard state for the surface.
pub const Keyboard = struct {
    /// The currently active key sequence for the surface. If this is null
    /// then we're not currently in a key sequence.
    sequence_set: ?*const input.Binding.Set = null,

    /// The queued keys when we're in the middle of a sequenced binding.
    /// These are flushed when the sequence is completed and unconsumed or
    /// invalid.
    ///
    /// This is naturally bounded due to the configuration maximum
    /// length of a sequence.
    sequence_queued: std.ArrayListUnmanaged(termio.Message.WriteReq) = .empty,

    /// The stack of tables that is currently active. The first value
    /// in this is the first activated table (NOT the default keybinding set).
    ///
    /// This is bounded by `max_active_key_tables`.
    table_stack: std.ArrayListUnmanaged(KeyTableEntry) = .empty,

    /// The most recently released handled key. This retains the duplicate-
    /// release fallback after its entry leaves `consumed_presses`.
    last_trigger: ?KeyPressIdentity = null,

    /// Presses consumed by bindings and therefore requiring their matching
    /// release to be consumed too. Unlike `last_trigger`, this handles
    /// overlapping keys in modal tables without swallowing releases for
    /// presses that were forwarded to the terminal.
    consumed_presses: std.ArrayListUnmanaged(KeyPressIdentity) = .empty,

    fn rememberConsumedPress(
        self: *Keyboard,
        alloc: Allocator,
        identity: KeyPressIdentity,
    ) Allocator.Error!void {
        for (self.consumed_presses.items) |existing| {
            if (existing.eql(identity)) return;
        }
        try self.consumed_presses.append(alloc, identity);
    }

    fn takeConsumedPress(self: *Keyboard, identity: KeyPressIdentity) bool {
        for (self.consumed_presses.items, 0..) |existing, index| {
            if (!existing.eql(identity)) continue;
            _ = self.consumed_presses.swapRemove(index);
            return true;
        }
        return false;
    }

    /// Continue a key sequence with the leader's `set`, queueing `req`, the
    /// encoded leader key, so it can be replayed if the sequence turns out
    /// invalid. Takes ownership of `req`: if queueing it fails, it is freed
    /// and the previous sequence state is kept.
    fn enterSequence(
        self: *Keyboard,
        alloc: Allocator,
        set: *const input.Binding.Set,
        req: ?termio.Message.WriteReq,
    ) Allocator.Error!void {
        if (req) |r| self.sequence_queued.append(alloc, r) catch |err| {
            r.deinit();
            return err;
        };
        self.sequence_set = set;
    }
};

test "keyboard keeps its sequence state when a leader key cannot be queued" {
    const testing = std.testing;
    const set: input.Binding.Set = .{};
    var keyboard: Keyboard = .{};
    defer {
        for (keyboard.sequence_queued.items) |req| req.deinit();
        keyboard.sequence_queued.deinit(testing.allocator);
    }

    // The request outgrows the inline buffer, so it owns an allocation.
    const req = try termio.Message.WriteReq.init(testing.allocator, &@as([64]u8, @splat('x')));
    try testing.expect(req == .alloc);
    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
    try testing.expectError(
        error.OutOfMemory,
        keyboard.enterSequence(failing.allocator(), &set, req),
    );
    try testing.expect(keyboard.sequence_set == null);
    try testing.expectEqual(@as(usize, 0), keyboard.sequence_queued.items.len);

    try keyboard.enterSequence(
        testing.allocator,
        &set,
        try termio.Message.WriteReq.init(testing.allocator, &@as([64]u8, @splat('y'))),
    );
    try testing.expectEqual(&set, keyboard.sequence_set.?);
    try testing.expectEqual(@as(usize, 1), keyboard.sequence_queued.items.len);
}

test "keyboard tracks overlapping consumed presses independently" {
    const testing = std.testing;
    var keyboard: Keyboard = .{};
    defer keyboard.consumed_presses.deinit(testing.allocator);
    const left: KeyPressIdentity = .{ .key = .arrow_left, .unshifted_codepoint = 0 };
    const right: KeyPressIdentity = .{ .key = .arrow_right, .unshifted_codepoint = 0 };
    try keyboard.rememberConsumedPress(testing.allocator, left);
    try keyboard.rememberConsumedPress(testing.allocator, right);
    try keyboard.rememberConsumedPress(testing.allocator, left);
    try testing.expectEqual(@as(usize, 2), keyboard.consumed_presses.items.len);
    try testing.expect(keyboard.takeConsumedPress(left));
    try testing.expect(!keyboard.takeConsumedPress(left));
    try testing.expect(keyboard.takeConsumedPress(right));
    try testing.expectEqual(@as(usize, 0), keyboard.consumed_presses.items.len);
}

test "keyboard retains more than 64 overlapping consumed presses" {
    const testing = std.testing;
    var keyboard: Keyboard = .{};
    defer keyboard.consumed_presses.deinit(testing.allocator);

    for (1..66) |codepoint| try keyboard.rememberConsumedPress(
        testing.allocator,
        .{ .key = .unidentified, .unshifted_codepoint = @intCast(codepoint) },
    );
    try testing.expectEqual(@as(usize, 65), keyboard.consumed_presses.items.len);
    for (1..66) |codepoint| try testing.expect(keyboard.takeConsumedPress(.{
        .key = .unidentified,
        .unshifted_codepoint = @intCast(codepoint),
    }));
    try testing.expectEqual(@as(usize, 0), keyboard.consumed_presses.items.len);
}

test "consumed press identity ignores changing modifier state" {
    const pressed = KeyPressIdentity.fromEvent(.{
        .key = .shift_left,
        .mods = .{ .shift = true },
    });
    const released = KeyPressIdentity.fromEvent(.{
        .action = .release,
        .key = .shift_left,
    });
    try std.testing.expectEqual(pressed, released);
}

/// The configuration that a surface has, this is copied from the main
/// Config struct usually to prevent sharing a single value.
const DerivedConfig = struct {
    arena: ArenaAllocator,

    /// For docs for these, see the associated config they are derived from.
    original_font_size: f32,
    keybind: configpkg.Keybinds,
    abnormal_command_exit_runtime_ms: u32,
    clipboard_read: configpkg.ClipboardAccess,
    clipboard_write: configpkg.ClipboardAccess,
    clipboard_trim_trailing_spaces: bool,
    clipboard_paste_protection: bool,
    clipboard_paste_bracketed_safe: bool,
    clipboard_codepoint_map: configpkg.Config.RepeatableClipboardCodepointMap,
    app_notifications: configpkg.Config.AppNotifications,
    copy_on_select: configpkg.CopyOnSelect,
    right_click_action: configpkg.RightClickAction,
    middle_click_action: configpkg.MiddleClickAction,
    confirm_close_surface: configpkg.ConfirmCloseSurface,
    cursor_click_to_move: bool,
    desktop_notifications: bool,
    bell_features: configpkg.Config.BellFeatures,
    bell_audio_path: ?configpkg.Path,
    bell_audio_volume: f64,
    font: font.SharedGridSet.DerivedConfig,
    mouse_interval: u64,
    mouse_hide_while_typing: bool,
    mouse_reporting: bool,
    mouse_scroll_multiplier: configpkg.MouseScrollMultiplier,
    mouse_shift_capture: configpkg.MouseShiftCapture,
    fullscreen: configpkg.Fullscreen,
    selection_clear_on_copy: bool,
    selection_clear_on_typing: bool,
    selection_word_chars: []const u21,
    vt_kam_allowed: bool,
    wait_after_command: bool,
    window_padding_top: u32,
    window_padding_bottom: u32,
    window_padding_left: u32,
    window_padding_right: u32,
    window_padding_balance: configpkg.Config.WindowPaddingBalance,
    window_height: u32,
    window_width: u32,
    title: ?[:0]const u8,
    title_report: bool,
    vt_window_resize_allowed: bool,
    links: []DerivedConfig.Link,
    link_osc8: bool,
    link_previews: configpkg.LinkPreviews,
    scroll_to_bottom: configpkg.Config.ScrollToBottom,
    progress_style: bool,
    notify_on_command_finish: configpkg.Config.NotifyOnCommandFinish,
    notify_on_command_finish_action: configpkg.Config.NotifyOnCommandFinishAction,
    notify_on_command_finish_after: Duration,
    key_remaps: input.KeyRemapSet,

    const Link = struct {
        regex: oni.Regex,
        action: input.Link.Action,
        highlight: input.Link.Highlight,
    };

    pub fn init(alloc_gpa: Allocator, config: *const configpkg.Config) !DerivedConfig {
        var arena = ArenaAllocator.init(alloc_gpa);
        errdefer arena.deinit();
        const alloc = arena.allocator();

        const links = try buildLinks(alloc, config);
        errdefer {
            for (links) |*link| link.regex.deinit();
            alloc.free(links);
        }

        return .{
            .original_font_size = config.@"font-size",
            .keybind = try config.keybind.clone(alloc),
            .abnormal_command_exit_runtime_ms = config.@"abnormal-command-exit-runtime",
            .clipboard_read = config.@"clipboard-read",
            .clipboard_write = config.@"clipboard-write",
            .clipboard_trim_trailing_spaces = config.@"clipboard-trim-trailing-spaces",
            .clipboard_paste_protection = config.@"clipboard-paste-protection",
            .clipboard_paste_bracketed_safe = config.@"clipboard-paste-bracketed-safe",
            .clipboard_codepoint_map = try config.@"clipboard-codepoint-map".clone(alloc),
            .app_notifications = config.@"app-notifications",
            .copy_on_select = config.@"copy-on-select",
            .right_click_action = config.@"right-click-action",
            .middle_click_action = config.@"middle-click-action",
            .confirm_close_surface = config.@"confirm-close-surface",
            .cursor_click_to_move = config.@"cursor-click-to-move",
            .desktop_notifications = config.@"desktop-notifications",
            .bell_features = config.@"bell-features",
            .bell_audio_path = if (config.@"bell-audio-path") |path| try path.clone(alloc) else null,
            .bell_audio_volume = config.@"bell-audio-volume",
            .font = try font.SharedGridSet.DerivedConfig.init(alloc, config),
            .mouse_interval = config.@"click-repeat-interval" * 1_000_000, // 500ms
            .mouse_hide_while_typing = config.@"mouse-hide-while-typing",
            .mouse_reporting = config.@"mouse-reporting",
            .mouse_scroll_multiplier = config.@"mouse-scroll-multiplier",
            .mouse_shift_capture = config.@"mouse-shift-capture",
            .fullscreen = config.fullscreen,
            .selection_clear_on_copy = config.@"selection-clear-on-copy",
            .selection_clear_on_typing = config.@"selection-clear-on-typing",
            .selection_word_chars = try alloc.dupe(u21, config.@"selection-word-chars".codepoints),
            .vt_kam_allowed = config.@"vt-kam-allowed",
            .wait_after_command = config.@"wait-after-command",
            .window_padding_top = config.@"window-padding-y".top_left,
            .window_padding_bottom = config.@"window-padding-y".bottom_right,
            .window_padding_left = config.@"window-padding-x".top_left,
            .window_padding_right = config.@"window-padding-x".bottom_right,
            .window_padding_balance = config.@"window-padding-balance",
            .window_height = config.@"window-height",
            .window_width = config.@"window-width",
            // Copied: `config` is not owned past this call. It is a
            // conditional-state clone, or a reload config the caller frees.
            .title = if (config.title) |title| try alloc.dupeSentinel(u8, title, 0) else null,
            .title_report = config.@"title-report",
            .vt_window_resize_allowed = config.@"vt-window-resize-allowed",
            .links = links,
            .link_osc8 = config.@"link-osc8",
            .link_previews = config.@"link-previews",
            .scroll_to_bottom = config.@"scroll-to-bottom",
            .progress_style = config.@"progress-style",
            .notify_on_command_finish = config.@"notify-on-command-finish",
            .notify_on_command_finish_action = config.@"notify-on-command-finish-action",
            .notify_on_command_finish_after = config.@"notify-on-command-finish-after",
            .key_remaps = try config.@"key-remap".clone(alloc),

            // Assignments happen sequentially so we have to do this last
            // so that the memory is captured from allocs above.
            .arena = arena,
        };
    }

    pub fn deinit(self: *DerivedConfig) void {
        for (self.links) |*link| link.regex.deinit();
        self.arena.deinit();
    }

    fn buildLinks(alloc: Allocator, config: *const configpkg.Config) ![]DerivedConfig.Link {
        var links: std.ArrayList(DerivedConfig.Link) = .empty;
        defer links.deinit(alloc);
        errdefer for (links.items) |*link| link.regex.deinit();

        try links.ensureTotalCapacity(alloc, config.link.links.items.len + @intFromBool(config.@"link-url"));

        for (config.link.links.items) |link| {
            const regex = try link.oniRegex();
            links.appendAssumeCapacity(.{
                .regex = regex,
                .action = link.action,
                .highlight = link.highlight,
            });
        }

        if (config.@"link-url") {
            const regex = try oni.Regex.init(
                configUrl.regex,
                .{},
                oni.Encoding.utf8,
                oni.Syntax.default,
                null,
            );
            links.appendAssumeCapacity(.{
                .regex = regex,
                .action = .{ .open = {} },
                .highlight = .{ .hover_mods = input.ctrlOrSuper(.{}) },
            });
        }

        return try links.toOwnedSlice(alloc);
    }

    test "DerivedConfig init keeps custom links ahead of builtin URL matcher" {
        const testing = std.testing;

        var config = try configpkg.Config.default(testing.allocator);
        defer config.deinit();
        config.@"link-url" = true;

        const alloc = config._arena.?.allocator();
        try config.link.links.append(alloc, .{
            .regex = try alloc.dupe(u8, "^foo://bar$"),
            .action = .{ .open = {} },
            .highlight = .hover,
        });

        var derived = try DerivedConfig.init(testing.allocator, &config);
        defer derived.deinit();

        try testing.expectEqual(@as(usize, 2), derived.links.len);
        try testing.expectEqual(input.Link.Highlight.hover, derived.links[0].highlight);
        try testing.expectEqualDeep(
            input.Link.Highlight{ .hover_mods = input.ctrlOrSuper(.{}) },
            derived.links[1].highlight,
        );
    }

    test "DerivedConfig owns its title" {
        const testing = std.testing;

        // The config a DerivedConfig is built from dies first: the
        // conditional-state clone at the end of Surface.init and
        // updateConfig, or the reload config App.updateConfig's caller
        // frees. So the derived title must not borrow the source's bytes.
        var source = try configpkg.Config.default(testing.allocator);
        var source_alive = true;
        defer if (source_alive) source.deinit();
        const title = try source._arena.?.allocator().dupeSentinel(u8, "pinned title", 0);
        source.title = title;

        var derived = try DerivedConfig.init(testing.allocator, &source);
        defer derived.deinit();

        // Stands in for the freed source's memory being reused.
        @memset(title, 'x');
        try testing.expectEqualStrings("pinned title", derived.title.?);

        source.deinit();
        source_alive = false;
        try testing.expectEqualStrings("pinned title", derived.title.?);
    }

    fn scaledPadding(self: *const DerivedConfig, x_dpi: f32, y_dpi: f32) rendererpkg.Padding {
        const padding_top: u32 = padding_top: {
            const padding_top: f32 = @floatFromInt(self.window_padding_top);
            break :padding_top @intFromFloat(@floor(padding_top * y_dpi / 72));
        };
        const padding_bottom: u32 = padding_bottom: {
            const padding_bottom: f32 = @floatFromInt(self.window_padding_bottom);
            break :padding_bottom @intFromFloat(@floor(padding_bottom * y_dpi / 72));
        };
        const padding_left: u32 = padding_left: {
            const padding_left: f32 = @floatFromInt(self.window_padding_left);
            break :padding_left @intFromFloat(@floor(padding_left * x_dpi / 72));
        };
        const padding_right: u32 = padding_right: {
            const padding_right: f32 = @floatFromInt(self.window_padding_right);
            break :padding_right @intFromFloat(@floor(padding_right * x_dpi / 72));
        };

        return .{
            .top = padding_top,
            .bottom = padding_bottom,
            .left = padding_left,
            .right = padding_right,
        };
    }
};

/// Create a new surface. This must be called from the main thread. The
/// pointer to the memory for the surface must be provided and must be
/// stable due to interfacing with various callbacks.
pub fn init(
    self: *Surface,
    alloc: Allocator,
    config_original: *const configpkg.Config,
    app: *App,
    rt_app: *apprt.runtime.App,
    rt_surface: *apprt.runtime.Surface,
) !void {
    // Apply our conditional state. If we fail to apply the conditional state
    // then we log and attempt to move forward with the old config.
    var config_: ?configpkg.Config = config_original.changeConditionalState(
        app.config_conditional_state,
    ) catch |err| err: {
        log.warn("failed to apply conditional state to config err={}", .{err});
        break :err null;
    };
    defer if (config_) |*c| c.deinit();

    // We want a config pointer for everything so we get that either
    // based on our conditional state or the original config.
    const config: *const configpkg.Config = if (config_) |*c| config: {
        // We want to preserve our original working directory. We
        // don't need to dupe memory here because termio will derive
        // it. We preserve this so directory inheritance works.
        c.@"working-directory" = config_original.@"working-directory";
        break :config c;
    } else config_original;

    // Get our configuration
    var derived_config = try DerivedConfig.init(alloc, config);
    errdefer derived_config.deinit();

    if (comptime !build_config.d3d11 and apprt.runtime == apprt.win32) {
        if (config.renderer != .opengl) rt_surface.showRendererNotice("OpenGL: this build omits the D3D11 beta backend.") catch {};
    }

    // Initialize our renderer with our initialized surface.
    try Renderer.surfaceInit(rt_surface);
    if (comptime @hasDecl(apprt.Surface, "noteBenchmarkMemoryStage")) {
        if (!build_config.d3d11 or rt_surface.renderer_gl_prepared)
            rt_surface.noteBenchmarkMemoryStage(.opengl_functions_loaded, null);
    }

    // Determine our DPI configurations so we can properly configure
    // font points to pixels and handle other high-DPI scaling factors.
    const content_scale = try rt_surface.getContentScale();
    const x_dpi = content_scale.x * font.face.default_dpi;
    const y_dpi = content_scale.y * font.face.default_dpi;
    log.debug("xscale={} yscale={} xdpi={} ydpi={}", .{
        content_scale.x,
        content_scale.y,
        x_dpi,
        y_dpi,
    });

    // The font size we desire along with the DPI determined for the surface
    const font_size: font.face.DesiredSize = .{
        .points = config.@"font-size",
        .xdpi = @intFromFloat(@round(x_dpi)),
        .ydpi = @intFromFloat(@round(y_dpi)),
    };

    // Setup our font group. This will reuse an existing font group if
    // it was already loaded.
    const font_grid_key, const font_grid = try app.font_grid_set.ref(
        &derived_config.font,
        font_size,
    );
    errdefer app.font_grid_set.deref(font_grid_key);

    // Build our size struct which has all the sizes we need.
    const size: rendererpkg.Size = size: {
        var size: rendererpkg.Size = .{
            .screen = screen: {
                const surface_size = try rt_surface.getSize();
                break :screen .{
                    .width = surface_size.width,
                    .height = surface_size.height,
                };
            },

            .cell = font_grid.cellSize(),
            .padding = .{},
        };

        const explicit: rendererpkg.Padding = derived_config.scaledPadding(
            x_dpi,
            y_dpi,
        );
        if (derived_config.window_padding_balance != .false) {
            size.balancePadding(explicit, derived_config.window_padding_balance);
        } else {
            size.padding = explicit;
        }

        break :size size;
    };

    // Initialize the render device if it hasn't been initialized already
    const render_device = app.device orelse device: {
        const device_options = try rt_surface.renderDeviceOptions();
        const device: *rendererpkg.Device = try .init(alloc, device_options);
        app.device = device;
        break :device device;
    };

    // Create our terminal grid with the initial size
    const app_mailbox: App.Mailbox = .{ .rt_app = rt_app, .mailbox = &app.mailbox };
    var renderer_impl = renderer: {
        // Renderer.init takes ownership of the config only on success, after
        // which the errdefer below frees it, so this errdefer must end here.
        var renderer_config = try Renderer.DerivedConfig.init(alloc, config);
        errdefer renderer_config.deinit();

        break :renderer try Renderer.init(alloc, .{
            .device = render_device,
            .config = renderer_config,
            .font_grid = font_grid,
            .size = size,
            .surface_mailbox = .{ .surface = self, .app = app_mailbox },
            .rt_surface = rt_surface,
            .thread = &self.renderer_thread,
        });
    };
    // The renderer's GL objects belong to this surface's context, which a
    // later step (`finalizeSurfaceInit`, the renderer thread) can leave
    // un-current. Rebind it before deleting them, and abandon them to the
    // context's deletion if that fails, as `deinit` does: deletes without it
    // would hit another pane's objects or no context at all. The renderer's
    // memory is freed either way.
    errdefer if (renderer_impl.prepareSurfaceDeinit(rt_surface)) |_| {
        renderer_impl.deinit();
    } else |err| {
        log.err("abandoning renderer GPU objects to the context's deletion after a failed surface init err={}", .{err});
        renderer_impl.deinitAbandoningGpuObjects();
    };
    if (comptime @hasDecl(apprt.Surface, "noteBenchmarkMemoryStage")) {
        rt_surface.noteBenchmarkMemoryStage(.renderer_initialized, null);
    }

    // The mutex used to protect our renderer state.
    const mutex = try alloc.create(rendererpkg.StateMutex);
    mutex.* = .{};
    errdefer alloc.destroy(mutex);

    // Create the renderer thread
    var render_thread = try rendererpkg.Thread.init(
        alloc,
        config,
        rt_surface,
        &self.renderer,
        &self.renderer_state,
        app_mailbox,
        &self.search_generation,
    );
    errdefer render_thread.deinit();

    // Create the IO thread
    var io_thread = try termio.Thread.init(alloc);
    errdefer io_thread.deinit();

    self.* = .{
        .id = id: {
            while (true) {
                const candidate = candidate: {
                    const rng_impl: std.Random.IoSource = .{ .io = global.io() };
                    const rng = rng_impl.interface();
                    break :candidate rng.int(u64);
                };
                if (candidate == 0) continue;
                break :id candidate;
            }
        },
        .alloc = alloc,
        .app = app,
        .rt_app = rt_app,
        .rt_surface = rt_surface,
        .font_grid_key = font_grid_key,
        .font_size = font_size,
        .font_size_adjusted = false,
        .font_metrics = font_grid.metrics,
        .renderer = renderer_impl,
        .renderer_thread = render_thread,
        .renderer_state = .{
            .mutex = mutex,
            .terminal = &self.io.terminal,
        },
        .renderer_thr = undefined,
        .mouse = .{},
        .keyboard = .{},
        .io = undefined,
        .io_thread = io_thread,
        .io_thr = undefined,
        .size = size,
        .config = derived_config,

        // Our conditional state is initialized to the app state. This
        // lets us get the most likely correct color theme and so on.
        .config_conditional_state = app.config_conditional_state,
    };
    if (comptime @hasDecl(apprt.Surface, "publishBenchmarkMemorySurfaceId")) {
        rt_surface.publishBenchmarkMemorySurfaceId(self.id);
    }

    // The command we're going to execute
    const command: ?configpkg.Command = command: {
        if (app.first) {
            if (config.@"initial-command") |command| {
                break :command command;
            }
        }
        break :command config.command;
    };

    // Start our IO implementation
    // This separate block ({}) is important because our errdefers must
    // be scoped here to be valid.
    {
        // Exec.init takes ownership of the env even if it fails, so the
        // errdefer for it must not reach past the call.
        var env = termio_env: {
            var env = rt_surface.defaultTermioEnv() catch |err| env: {
                // If an error occurs, we don't want to block surface startup.
                log.warn("error getting env map for surface err={}", .{err});
                break :env global.environMap() catch std.process.Environ.Map.init(alloc);
            };
            errdefer env.deinit();

            // don't leak GHOSTTY_LOG to any subprocesses
            _ = env.orderedRemove("GHOSTTY_LOG");

            var buf: [18]u8 = undefined;
            try env.put(
                "GHOSTTY_SURFACE_ID",
                std.mem.print(&buf, "0x{x:0>16}", .{self.id}) catch unreachable,
            );

            break :termio_env env;
        };
        // `Exec.init` takes `env`, also when it fails, and its `deinit`
        // frees it, so this errdefer must not outlive the hand-off.
        var env_owned = true;
        errdefer if (env_owned) env.deinit();

        // Initialize our IO backend
        const exec_config: termio.Exec.Config = .{
            .command = command,
            // A user profile's command line, which Exec runs as written when
            // `command` still is its split (never for an `initial-command`).
            .command_line = if (builtin.os.tag == .windows)
                rt_surface.launchCommandLine()
            else
                null,
            .env = env,
            .env_override = config.env,
            .inject_pwd = config.@"inject-pwd",
            .shell_integration = config.@"shell-integration",
            .shell_integration_features = config.@"shell-integration-features",
            .utf8_console = config.@"utf8-console",
            .pty_options = .{
                .text_measurement = switch (config.@"grapheme-width-method") {
                    .unicode => .graphemes,
                    .legacy => .wcswidth,
                },
                .console_owner = if (builtin.os.tag == .windows)
                    rt_surface.consoleOwner()
                else
                    null,
            },
            .cursor_blink = config.@"cursor-style-blink",
            .working_directory = if (config.@"working-directory") |wd| wd.value() else null,
            .working_directory_home = if (config.@"working-directory") |wd| wd == .home else false,
            .resources_dir = global.resourcesDir().host(),
            .term = config.term,
            .rt_pre_exec_info = .init(config),
            .rt_post_fork_info = .init(config),
            .windows_job_object_plan = if (builtin.os.tag == .windows)
                apprt.win32_job_object.configPlan(config) catch |err| {
                    log.warn("invalid windows job object config err={}", .{err});
                    return err;
                }
            else {},
            .adopted_session = if (builtin.os.tag == .windows)
                rt_surface.takeAdoptedSession()
            else {},
        };
        env_owned = false;
        var io_exec = try termio.Exec.init(alloc, exec_config);
        errdefer io_exec.deinit();

        // Initialize our IO mailbox
        var io_mailbox = try termio.Mailbox.initSPSC(alloc);
        errdefer io_mailbox.deinit(alloc);

        // Termio.init takes ownership of the config only on success.
        var io_config = try termio.Termio.DerivedConfig.init(
            alloc,
            config,
            app.config_conditional_state,
        );
        errdefer io_config.deinit();

        try termio.Termio.init(&self.io, alloc, .{
            .size = size,
            .full_config = config,
            .config = io_config,
            .backend = .{ .exec = io_exec },
            .mailbox = io_mailbox,
            .renderer_state = &self.renderer_state,
            .renderer_wakeup = &self.renderer_thread.wakeup,
            .renderer_mailbox = render_thread.mailbox,
            .surface_mailbox = .{ .surface = self, .app = app_mailbox },
            .terminal_output_transport = &self.terminal_output_transport,
        });
    }
    if (comptime @hasDecl(apprt.Surface, "noteBenchmarkMemoryStage")) {
        self.syncBenchmarkMemoryGeometry();
        rt_surface.noteBenchmarkMemoryStage(.terminal_initialized, self.id);
    }
    // Outside the block, IO has now taken ownership of our temporary state
    // so we can just defer this and not the subcomponents.
    errdefer self.io.deinit();

    // Report initial cell size on surface creation
    _ = try rt_app.performAction(
        .{ .surface = self },
        .cell_size,
        .{ .width = size.cell.width, .height = size.cell.height },
    );

    _ = try rt_app.performAction(
        .{ .surface = self },
        .size_limit,
        .{
            .min_width = size.cell.width * min_window_width_cells,
            .min_height = size.cell.height * min_window_height_cells,
            // No max:
            .max_width = 0,
            .max_height = 0,
        },
    );

    // Call our size callback which handles all our retina setup
    // Note: this shouldn't be necessary and when we clean up the surface
    // init stuff we should get rid of this. But this is required because
    // sizeCallback does retina-aware stuff we don't do here and don't want
    // to duplicate.
    try self.resizeBeforeIoThreadStart(self.size.screen);

    // Give the renderer one more opportunity to finalize any surface
    // setup on the main thread prior to spinning up the rendering thread.
    try renderer_impl.finalizeSurfaceInit(rt_surface);

    // Determine our initial window size if configured. We need to do this
    // quite late in the process because our height/width are in grid dimensions,
    // so we need to know our cell sizes first.
    //
    // This must happen before the IO thread starts. The exec backend opens the
    // PTY at thread startup, and TUI applications can query the size
    // immediately after launch.
    self.recomputeInitialSize(.skip, true) catch |err| {
        // We don't treat this as a fatal error because not setting
        // an initial size shouldn't stop our terminal from working.
        log.warn("unable to set initial window size: {}", .{err});
    };
    self.io.resizeBeforeThreadStart(self.size) catch |err| {
        log.warn("unable to synchronize initial terminal size before IO thread start: {}", .{err});
    };
    self.syncBenchmarkMemoryGeometry();

    // Start our renderer thread
    self.renderer_thr = try std.Thread.spawn(
        internal_os.surfaceThreadSpawnConfig(),
        rendererpkg.Thread.threadMain,
        .{&self.renderer_thread},
    );
    self.renderer_thr.setName(global.io(), "renderer") catch {};
    if (comptime @hasDecl(apprt.Surface, "noteBenchmarkRendererThreadSpawned")) {
        rt_surface.noteBenchmarkRendererThreadSpawned(self.id);
    }
    // The errdefers above free state this thread uses, so a failure from
    // here on must stop it first, as `deinit` does. They free the copies
    // taken before it started, so hand them what it allocated since.
    errdefer {
        self.renderer_thread.stop.notify() catch |err|
            log.err("error notifying renderer thread to stop, may stall err={}", .{err});
        self.renderer_thr.join();
        renderer_impl = self.renderer;
        render_thread = self.renderer_thread;
    }

    // Start our IO thread
    self.io_thr = try std.Thread.spawn(
        internal_os.surfaceThreadSpawnConfig(),
        termio.Thread.threadMain,
        .{ &self.io_thread, &self.io },
    );
    self.io_thr.setName(global.io(), "io") catch {};

    // Both threads are running and only `deinit` stops them in order, so
    // nothing below may fail. A title the runtime cannot take is not worth
    // the terminal.
    if (config.title) |title| {
        _ = rt_app.performAction(
            .{ .surface = self },
            .set_title,
            .{ .title = title },
        ) catch |err| log.warn("unable to set initial title err={}", .{err});
    } else if (command) |cmd| switch (cmd) {
        // If a user specifies a command it is appropriate to set the title as argv[0]
        // we know in the case of a direct command it has been supplied by the user
        .direct => |cmd_str| if (cmd_str.len != 0) {
            _ = rt_app.performAction(
                .{ .surface = self },
                .set_title,
                .{ .title = cmd_str[0] },
            ) catch |err| log.warn("unable to set initial title err={}", .{err});
        },

        // We won't set the title in the case the shell expands the command
        // as that should typically be used to launch a shell which should
        // set its own titles
        .shell => {},
    };

    // We are no longer the first surface
    app.first = false;
}

pub fn deinit(self: *Surface) void {
    // This thread drains the surface mailbox and is about to wait for the IO
    // thread, so the IO thread and its pty reader must not wait on it. The
    // surface has already left the app, so what they would send is moot.
    self.io.stopping.store(true, .release);

    // Stop search thread
    if (self.search) |*s| s.deinit();

    // Stop the IO producer while the renderer can still drain its mailbox.
    {
        self.io_thread.stop.notify() catch |err|
            log.err("error notifying io thread to stop, may stall err={}", .{err});
        self.io_thr.join();
    }

    var renderer_deinit_safe = true;

    // Stop rendering thread
    {
        self.renderer_thread.stop.notify() catch |err|
            log.err("error notifying renderer thread to stop, may stall err={}", .{err});
        self.renderer_thr.join();

        // We need to become the active rendering thread again
        self.renderer.threadEnter(self.rt_surface) catch unreachable;
        // Renderer resources belong to this runtime surface's graphics
        // context. Teardown is back on the app thread now, so restore that
        // context before deleting any graphics objects.
        self.renderer.prepareSurfaceDeinit(self.rt_surface) catch |err| {
            log.err("error preparing renderer surface deinit err={}", .{err});
            // Deleting GL resources with no current context (or another
            // pane's context) is unsafe. Keep the rest of Surface teardown
            // running, and leave the renderer's GL objects to the WGL
            // context's deletion (the apprt's `releaseGL`, after this),
            // which frees them since no context shares its objects. The
            // renderer's memory is still freed.
            renderer_deinit_safe = false;
        };
    }

    // We need to deinit AFTER everything is stopped, since there are
    // shared values between the two threads.
    self.renderer_thread.deinit();
    if (renderer_deinit_safe) {
        self.renderer.deinit();
    } else {
        log.err("abandoning renderer GPU objects to the context's deletion after surface context rebind failure", .{});
        self.renderer.deinitAbandoningGpuObjects();
    }
    self.io_thread.deinit();
    self.io.deinit();

    if (self.inspector) |v| {
        v.deinit(self.alloc);
        self.alloc.destroy(v);
    }

    // Clean up our keyboard state
    for (self.keyboard.sequence_queued.items) |req| req.deinit();
    self.keyboard.sequence_queued.deinit(self.alloc);
    self.keyboard.table_stack.deinit(self.alloc);
    self.keyboard.consumed_presses.deinit(self.alloc);

    // Clean up our font grid
    self.app.font_grid_set.deref(self.font_grid_key);

    // Clean up our render state
    if (self.renderer_state.preedit) |p| self.alloc.free(p.codepoints);
    self.alloc.destroy(self.renderer_state.mutex);
    self.config.deinit();

    log.info("surface closed id={x}", .{self.id});
}

/// Close this surface. This will trigger the runtime to start the
/// close process, which should ultimately deinitialize this surface.
pub fn close(self: *Surface) void {
    self.rt_surface.close(self.needsConfirmQuit());
}

/// Returns a mailbox that can be used to send messages to this surface.
inline fn surfaceMailbox(self: *Surface) Mailbox {
    return .{
        .surface = self,
        .app = .{ .rt_app = self.rt_app, .mailbox = &self.app.mailbox },
    };
}

pub fn setTerminalOutputInterested(self: *Surface, interested: bool) void {
    self.terminal_output_transport.setInterested(interested);
}

pub fn drainTerminalOutput(
    self: *Surface,
    ctx: *anyopaque,
    callback: apprt.surface.TerminalOutputTransport.DrainCallback,
) void {
    self.terminal_output_transport.drain(ctx, callback);
}

/// Queue a message for the IO thread, taking ownership of `msg`.
///
/// We centralize all our logic into this spot so we can intercept
/// messages for example in readonly mode.
fn queueIo(
    self: *Surface,
    msg: termio.Message,
    mutex: termio.Termio.MutexState,
) void {
    // In readonly mode, we don't allow any writes through to the pty.
    if (self.readonly) {
        switch (msg) {
            .write_small,
            .write_stable,
            .write_alloc,
            => {
                msg.deinit();
                return;
            },

            else => {},
        }
    }

    // Every byte noctty writes to the pty passes through here, so this is
    // the one place to notice that we just submitted a line.
    switch (msg) {
        .write_small => |v| self.noteSubmittedInput(v.data[0..v.len], mutex),
        .write_stable => |v| self.noteSubmittedInput(v, mutex),
        .write_alloc => |v| self.noteSubmittedInput(v.data, mutex),
        else => {},
    }

    self.io.queueMessage(msg, mutex);
}

/// The relock tests' surface (PLAN.md §2.7 acceptance test 7, §19.6): only
/// what `queueIo`, the termio mailbox and the IO thread's drain read is set,
/// the rest zeroed. Its termio mailbox is full, with a `.focused` message
/// ahead, whose handler (`Termio.focusGained`) takes the renderer-state mutex
/// on its first line. Each test starts the IO thread itself, a thread of
/// its own that enters `.termio` and runs `drain` (PLAN.md §2.7 RQ9: the
/// role is entered in test code, and the spawn is test code, no thread entry).
const RelockSurface = struct {
    surface: *Surface,
    term: terminal.Terminal,
    mutex: rendererpkg.StateMutex = .{},
    hook: termio.Thread.DrainHook = .{},
    io_thread: ?std.Thread = null,
    io_error: ?anyerror = null,

    /// `self` holds pointers into itself, so it must not move after this.
    fn init(self: *RelockSurface, alloc: Allocator) !void {
        const surface = try alloc.create(Surface);
        errdefer alloc.destroy(surface);
        @memset(std.mem.asBytes(surface), 0);
        self.* = .{ .surface = surface, .term = try .init(std.testing.io, alloc, .{ .cols = 10, .rows = 4 }) };
        errdefer self.term.deinit(alloc);
        surface.renderer_state.mutex = &self.mutex;
        surface.renderer_state.terminal = &self.term;
        surface.io.renderer_state = &surface.renderer_state;
        surface.io.mailbox = try termio.Mailbox.initSPSC(alloc);
        const queue = surface.io.mailbox.spsc.queue;
        _ = queue.push(std.testing.io, .{ .focused = true }, .{ .instant = {} });
        while (queue.push(std.testing.io, .{ .linefeed_mode = false }, .{ .instant = {} }) > 0) {}
    }

    fn deinit(self: *RelockSurface, alloc: Allocator) void {
        if (self.io_thread) |thread| thread.join();
        self.surface.io.mailbox.deinit(alloc);
        self.term.deinit(alloc);
        alloc.destroy(self.surface);
    }

    fn joinIoThread(self: *RelockSurface) !void {
        if (self.io_thread) |thread| thread.join();
        self.io_thread = null;
        if (self.io_error) |err| return err;
    }

    /// The IO thread's drain, on a thread that has entered `.termio`. Its
    /// hook waits for the mutex until a sender drops it, so the test holds
    /// the mutex before it starts the thread.
    fn drain(self: *RelockSurface) void {
        termio.Thread.drainForTest(&self.surface.io.mailbox, &self.surface.renderer_state, &self.hook) catch |err| {
            self.io_error = err;
            // Make room, so a waiting sender does not wait forever.
            const queue = self.surface.io.mailbox.spsc.queue;
            while (queue.pop(std.testing.io)) |message| message.deinit();
        };
    }
};

/// A pair the relock test expects in this process's recorder: its key as
/// the compare gives it (the file under the source root and the function's
/// bare name) and its role.
const RecordedPair = struct {
    key: []const u8,
    role: thread_role.Role,
};

/// Fails unless this process's recorder holds each of `pairs` (PLAN.md §2.7
/// acceptance test 7): a recorded site named against this exe's own PDB as
/// `symbolise.zig` names a dump's (the function holding the call, by its
/// file and bare name), with the pair's role. A build whose tests check no
/// names (RQ16, `symbolise.names_checked`: an architecture outside
/// `symbolise.names_attributed`'s) checks each role alone.
/// With the layer off nothing is recorded, so nothing is checked.
fn expectRecordedPairs(pairs: []const RecordedPair) !void {
    if (comptime thread_role.layer == .off) return;
    const recorder = @import("sync/recorder.zig");
    const symbolise = @import("sync/symbolise.zig");
    const dump = @import("sync/dump.zig");
    const alloc = std.testing.allocator;

    var session: ?symbolise.Session = null;
    defer if (session) |*s| s.close();
    var root: []u8 = &.{};
    defer alloc.free(root);
    if (symbolise.names_checked) {
        const own = dump.selfModule() orelse return error.NoModule;
        const pdb = own.pdb orelse return error.SkipZigTest; // a stripped build has no PDB
        session = try symbolise.Session.openSelf(alloc);
        const loaded = session.?.loaded() orelse return error.PdbNotLoaded;
        if (!loaded.matches(pdb)) return error.PdbNotLoaded;
        root = try session.?.sourceRoot(alloc);
    }

    for (pairs) |pair| {
        const tag = @backingInt(std.meta.activeTag(pair.role));
        const held = for (recorder.process.slots) |*slot| {
            switch (slot.state.load(.acquire)) {
                .ready, .written => {},
                else => continue,
            }
            if (slot.tag != tag) continue;
            const s = if (session) |*s| s else break true;
            // The call instruction, as the symbolise mode names a site.
            const location = (try s.locateSite(alloc, slot.site - 1, symbolise.wrapper_skip)) orelse continue;
            defer location.deinit(alloc);
            const file = try symbolise.keyFile(alloc, location.file, root);
            defer alloc.free(file);
            if (pair.key.len == file.len + 1 + location.name.len and
                std.mem.startsWith(u8, pair.key, file) and pair.key[file.len] == ':' and
                std.mem.endsWith(u8, pair.key, location.name)) break true;
        } else false;
        if (!held) {
            std.debug.print("relock test: the recorder holds no ({s}, {f})\n", .{ pair.key, pair.role });
            return error.PairNotRecorded;
        }
    }
}

test "Surface: queueIo(.locked) into a full termio mailbox lets the IO thread take the lock and takes it back (UI relock test)" {
    // PLAN.md §2.7 acceptance test 7 and RQ3, §19.6. The test holds the
    // renderer-state mutex itself and queues one message more than the
    // mailbox holds, as a `.locked` caller of queueIo does (the lead's 1A.2
    // decision 10: maybePromptClick locks for itself at the fork head and
    // asserts its caller's lock on stone-1a, so neither tree's test goes
    // through it). send drops the mutex, waits for room and takes it back;
    // the IO thread's drain takes the mutex inside that window (its hook),
    // and focusGained takes it for the `.focused` message ahead.
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;

    // queueIo runs on the app thread (PLAN.md §2.7 RQ8).
    const role = thread_role.fixture(.ui);
    defer role.exit();

    var f: RelockSurface = undefined;
    try f.init(alloc);
    defer f.deinit(alloc);

    const IoThread = struct {
        fn main(relock: *RelockSurface) void {
            // The IO thread's role, as its `threadMain` enters it (RQ9).
            const io_role = thread_role.enter(.termio);
            defer io_role.exit();
            relock.drain();
        }
    };

    f.mutex.lockUncancelable();
    f.io_thread = std.Thread.spawn(.{}, IoThread.main, .{&f}) catch |err| {
        f.mutex.unlock();
        return err;
    };
    f.surface.queueIo(.{ .linefeed_mode = false }, .locked);
    // send's relock took the mutex back through the wrapper (PN2).
    f.mutex.assertHeld();
    const drains = f.hook.count.load(.acquire);
    f.mutex.unlock();
    try f.joinIoThread();
    try std.testing.expect(drains >= 1);

    try expectRecordedPairs(&.{
        .{ .key = "src/termio/mailbox.zig:send", .role = .ui },
        .{ .key = "src/termio/Thread.zig:drainMailbox", .role = .termio },
        .{ .key = "src/termio/Termio.zig:focusGained", .role = .termio },
    });
}

test "isolated: a raw relock in place of send's leaves assertHeld() to panic with PN2 (UI relock test)" {
    // The UI relock test's negative variant (PLAN.md §2.7 acceptance test 7,
    // RQ15, §19.6), in an isolated child: the same surface and IO thread,
    // and send's full-queue path written out (termio/mailbox.zig) with its
    // relock raw, the inner mutex taken past the wrapper's owner, so
    // assertHeld() must panic.
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;
    if (thread_role.layer == .off) return error.SkipZigTest;
    const isolated = @import("sync/isolated.zig");
    if (isolated.inChild()) {
        const alloc = std.testing.allocator;
        const role = thread_role.fixture(.ui);
        defer role.exit();
        var f: RelockSurface = undefined;
        try f.init(alloc);
        defer f.deinit(alloc);
        const queue = f.surface.io.mailbox.spsc.queue;
        const raw: *std.Io.Mutex = &f.mutex.inner;
        const IoThread = struct {
            fn main(relock: *RelockSurface) void {
                const io_role = thread_role.enter(.termio);
                defer io_role.exit();
                relock.drain();
            }
        };

        f.mutex.lockUncancelable();
        f.io_thread = std.Thread.spawn(.{}, IoThread.main, .{&f}) catch |err| {
            f.mutex.unlock();
            return err;
        };
        const msg: termio.Message = .{ .linefeed_mode = false };
        const full = queue.push(std.testing.io, msg, .{ .instant = {} }) == 0;
        f.mutex.unlock();
        if (full) _ = queue.push(std.testing.io, msg, .{ .forever = {} });
        raw.lockUncancelable(std.testing.io);
        f.mutex.assertHeld();
        // Not reached when assertHeld panics; otherwise the IO thread's
        // focusGained must get the mutex before the deinit's join.
        raw.unlock(std.testing.io);
        if (!full) return error.MailboxNotFull;
        return;
    }
    try isolated.expectPanic(@src(), "thread-role layer: PN2 assertHeld() on a thread that does not hold " ++
        "the renderer-state mutex (role ui)");
}

/// Whether a key event that wrote to the pty counts as typing for the
/// viewport, which scrolls to the bottom and drops the selection. A press or
/// repeat of a key other than a modifier does. A release does not, even when
/// it writes (a Win32 input record, a Kitty release event): the key typed on
/// its press, and text selected or a viewport scrolled while the key was
/// held must survive letting go of it.
fn keyWriteIsTyping(event: input.KeyEvent) bool {
    return event.action != .release and !event.key.modifier();
}

test "Surface: a key release that writes is not typing" {
    const testing = std.testing;
    try testing.expect(keyWriteIsTyping(.{ .action = .press, .key = .key_a }));
    try testing.expect(keyWriteIsTyping(.{ .action = .repeat, .key = .key_a }));
    try testing.expect(keyWriteIsTyping(.{ .action = .press, .key = .enter }));
    try testing.expect(!keyWriteIsTyping(.{ .action = .release, .key = .key_a }));
    try testing.expect(!keyWriteIsTyping(.{ .action = .release, .key = .enter }));
    try testing.expect(!keyWriteIsTyping(.{ .action = .press, .key = .shift_left }));
    try testing.expect(!keyWriteIsTyping(.{ .action = .release, .key = .control_left }));
}

/// Whether a key press has to record its own submission. Enter submits the
/// line whatever its encoding. The legacy encoding is a CR, which `queueIo`
/// already recorded from the bytes; the Kitty keyboard protocol sends
/// `CSI 13 u`, which carries no line terminator, so that one is recorded
/// here. A Win32 input record is counted from the bytes too (`records` is
/// true): only an unmodified Enter's record submits, since a line editor
/// reading records continues the line on Shift+Enter (see
/// `key_encode.win32RecordSubmissions`). One key press must record
/// exactly one submission: the terminal counts a second one, made after the
/// first has closed the prompt, as a line typed ahead for the next prompt
/// (`SemanticCommand.consumeInput`).
fn keySubmitsSeparately(
    action: input.Action,
    key: input.Key,
    bytes_submit: bool,
    records: bool,
) bool {
    if (action == .release or bytes_submit or records) return false;
    return key == .enter or key == .numpad_enter;
}

/// How many lines `data`, about to be written to the pty, submits: one per CR.
/// A CR is the legacy encoding of Enter, and it ends a text binding, an IME
/// commit, and every line of a non-bracketed paste, which turns each newline
/// into a CR. A bare LF submits nothing: the console host turns it into
/// Ctrl+Enter, which cmd and PowerShell do not run. The Kitty keyboard
/// protocol encodes Enter as `CSI 13 u` instead, which is handled at the key
/// level in `keyCallback`. A run of Win32 input records carries the CR inside
/// the record (`key_encode.win32RecordSubmissions`).
fn submissionsInBytes(data: []const u8) u32 {
    if (input.key_encode.win32RecordSubmissions(data)) |records| return records;
    return @intCast(@min(std.mem.count(u8, data, "\r"), std.math.maxInt(u32)));
}

/// Consume the OSC 133;B input mark if `data` submits the line. See
/// `SemanticCommand.consumeInput` for why: the mark is the shell's claim that
/// it is reading input, and once we have sent the terminator that claim is
/// stale until the shell renews it. `mutex` follows the `queueIo` contract.
fn noteSubmittedInput(
    self: *Surface,
    data: []const u8,
    mutex: termio.Termio.MutexState,
) void {
    const lines = submissionsInBytes(data);
    if (lines == 0) return;
    self.markInputSubmitted(mutex, lines);
}

fn markInputSubmitted(self: *Surface, mutex: termio.Termio.MutexState, lines: u32) void {
    if (mutex == .unlocked) self.renderer_state.lockDemand();
    defer if (mutex == .unlocked) self.renderer_state.unlockDemand();
    self.io.terminal.screens.active.semanticPromptLinesSubmitted(lines);
}

test "Surface: an Enter key press records one submission" {
    const testing = std.testing;

    // Legacy Enter: the CR in the bytes already counted it.
    try testing.expect(!keySubmitsSeparately(.press, .enter, true, false));
    try testing.expect(!keySubmitsSeparately(.repeat, .numpad_enter, true, false));

    // Kitty keyboard protocol Enter, `CSI 13 u`: no terminator in the bytes.
    try testing.expect(keySubmitsSeparately(.press, .enter, false, false));
    try testing.expect(keySubmitsSeparately(.press, .numpad_enter, false, false));

    // A Win32 input record: the bytes decide (Ctrl+Enter's record carries
    // 10 and submits nothing).
    try testing.expect(!keySubmitsSeparately(.press, .enter, true, true));
    try testing.expect(!keySubmitsSeparately(.press, .enter, false, true));

    try testing.expect(!keySubmitsSeparately(.release, .enter, false, false));
    try testing.expect(!keySubmitsSeparately(.press, .key_a, false, false));
}

test "Surface: submissionsInBytes counts the lines a write submits" {
    const testing = std.testing;
    try testing.expectEqual(@as(u32, 1), submissionsInBytes("\r"));
    try testing.expectEqual(@as(u32, 1), submissionsInBytes("ls\r\n"));
    // A non-bracketed paste of two lines: each newline became a CR.
    try testing.expectEqual(@as(u32, 2), submissionsInBytes("cd x\rnu\r"));
    // Under ConPTY a bare LF is Ctrl+Enter, which runs nothing.
    try testing.expectEqual(@as(u32, 0), submissionsInBytes("\n"));
    try testing.expectEqual(@as(u32, 0), submissionsInBytes("one\ntwo"));
    try testing.expectEqual(@as(u32, 0), submissionsInBytes(""));
    try testing.expectEqual(@as(u32, 0), submissionsInBytes("ls -la"));
    try testing.expectEqual(@as(u32, 0), submissionsInBytes("\x1b[A"));
    try testing.expectEqual(@as(u32, 0), submissionsInBytes("\x1b[<0;10;20M"));
    // Win32 input records: Enter submits; Shift+Enter (a PSReadLine
    // continuation line) and Ctrl+Enter (10) keep the shell's input mark.
    try testing.expectEqual(@as(u32, 1), submissionsInBytes("\x1b[13;28;13;1;0;1_\x1b[13;28;13;0;0;1_"));
    try testing.expectEqual(@as(u32, 0), submissionsInBytes("\x1b[13;28;13;1;16;1_\x1b[13;28;13;0;16;1_"));
    try testing.expectEqual(@as(u32, 0), submissionsInBytes("\x1b[13;28;10;1;8;1_"));
    try testing.expectEqual(@as(u32, 0), submissionsInBytes("\x1b[65;30;97;1;0;1_"));
}

/// Forces the surface to render. This is useful for when the surface
/// is in the middle of animation (such as a resize, etc.) or when
/// the render timer is managed manually by the apprt.
pub fn draw(self: *Surface) !void {
    // Renderers are required to support `drawFrame` being called from
    // the main thread, so that they can update contents during resize.
    try self.renderer.drawFrame(true);
}

/// Activate the inspector. This will begin collecting inspection data.
/// This will not affect the GUI. The GUI must use performAction to
/// show/hide the inspector UI.
pub fn activateInspector(self: *Surface) !void {
    if (self.inspector != null) return;

    // Setup the inspector
    const ptr = try self.alloc.create(inspectorpkg.Inspector);
    errdefer self.alloc.destroy(ptr);
    ptr.* = try inspectorpkg.Inspector.init(self.alloc);
    errdefer ptr.deinit(self.alloc);
    self.inspector = ptr;
    errdefer self.inspector = null;

    // Put the inspector onto the render state
    {
        self.renderer_state.mutex.lockUncancelable();
        defer self.renderer_state.mutex.unlock();
        assert(self.renderer_state.inspector == null);
        self.renderer_state.inspector = self.inspector;
    }

    // Notify our components we have an inspector active
    self.renderer_thread.send(.{ .inspector = true });
    self.queueIo(.{ .inspector = true }, .unlocked);
}

/// Report to the renderer how well the apprt can present the frames
/// the renderer exports. See `renderer.Health` and the renderer's
/// `presentation_health` state for the semantics.
pub fn reportPresentationHealth(self: *Surface, health: rendererpkg.Health) void {
    _ = self.renderer_thread.mailbox.push(
        global.io(),
        .{ .presentation_health = health },
        .forever,
    );
    self.renderer_thread.wakeup.notify() catch |err|
        log.warn("failed to wake up renderer err={}", .{err});
}

/// Deactivate the inspector and stop collecting any information.
pub fn deactivateInspector(self: *Surface) void {
    const insp = self.inspector orelse return;

    // Remove the inspector from the render state
    {
        self.renderer_state.mutex.lockUncancelable();
        defer self.renderer_state.mutex.unlock();
        assert(self.renderer_state.inspector != null);
        self.renderer_state.inspector = null;
    }

    // Notify our components we have deactivated inspector
    self.renderer_thread.send(.{ .inspector = false });
    self.queueIo(.{ .inspector = false }, .unlocked);

    // Deinit the inspector
    insp.deinit(self.alloc);
    self.alloc.destroy(insp);
    self.inspector = null;
}

/// True if the surface requires confirmation to quit. This should be called
/// by apprt to determine if the surface should confirm before quitting.
pub fn needsConfirmQuit(self: *Surface) bool {
    return self.confirmQuitAnswer(true).?;
}

/// `needsConfirmQuit` for a caller that must not wait for the renderer
/// mutex: null when another holder has it. The holder can be the calling
/// thread itself, below a sent message (the copy path holds it across
/// `EmptyClipboard`, which dispatches incoming sent messages), and the mutex
/// is not recursive. Treat null as needing confirmation.
pub fn needsConfirmQuitNoWait(self: *Surface) ?bool {
    return self.confirmQuitAnswer(false);
}

fn confirmQuitAnswer(self: *Surface, comptime wait: bool) ?bool {
    // If the surface is in read-only mode, always require confirmation
    if (self.readonly) return true;

    // If the child has exited, then our process is certainly not alive.
    // We check this first to avoid the locking overhead below.
    if (self.child_exited) return false;

    // Check the configuration for confirming close behavior.
    return switch (self.config.confirm_close_surface) {
        .always => true,
        .false => false,
        .true => true: {
            if (wait) {
                self.renderer_state.mutex.lockUncancelable();
            } else if (!self.renderer_state.mutex.tryLock()) return null;
            defer self.renderer_state.mutex.unlock();
            break :true !self.io.terminal.cursorIsAtPrompt();
        },
    };
}

/// A core surface that holds only what `hasSelection` and
/// `confirmQuitAnswer` read, for the thread-role layer's isolated children:
/// the rest is zeroed, so a read of an unset pointer faults instead of
/// reading garbage.
const RoleSiteSurface = struct {
    surface: *Surface,
    mutex: rendererpkg.StateMutex = .{},

    fn init(self: *RoleSiteSurface) !void {
        const alloc = std.testing.allocator;
        self.surface = try alloc.create(Surface);
        errdefer alloc.destroy(self.surface);
        @memset(std.mem.asBytes(self.surface), 0);
        self.surface.io.terminal = try .init(std.testing.io, alloc, .{ .cols = 10, .rows = 3 });
        self.surface.renderer_state.mutex = &self.mutex;
        self.surface.renderer_state.terminal = &self.surface.io.terminal;
    }

    fn deinit(self: *RoleSiteSurface) void {
        const alloc = std.testing.allocator;
        self.surface.io.terminal.deinit(alloc);
        alloc.destroy(self.surface);
    }
};

fn expectKeyDemandPairs(
    src: std.builtin.SourceLocation,
    expected: []const struct { key: []const u8, count: usize },
) !void {
    const testing = std.testing;
    const isolated = @import("sync/isolated.zig");
    var child = try isolated.run(src, .own);
    defer child.deinit();
    try testing.expect(!child.timed_out);
    try testing.expectEqual(isolated.exit_passed, child.exit_code);

    const raw = try child.dir.?.read();
    defer testing.allocator.free(raw);
    var lines = std.mem.tokenizeScalar(u8, raw, '\n');
    _ = lines.next(); // header
    var count: usize = 0;
    while (lines.next()) |line| : (count += 1) {
        try testing.expect(std.mem.endsWith(u8, line, " demand ui"));
    }
    var total: usize = 0;
    for (expected) |site| total += site.count;
    try testing.expectEqual(total, count);

    if (@import("sync/symbolise.zig").names_checked) {
        var result = try isolated.compareChild(&child);
        defer result.deinit();
        try testing.expect(result.report.passed());
        try testing.expectEqual(@as(usize, 1), result.dumps.len);
        for (expected) |site| {
            try testing.expectEqual(site.count, std.mem.count(u8, result.dumps[0].text, site.key));
        }
    }
}

test "isolated: surface key demand records every key callback acquisition from .ui" {
    if (thread_role.layer == .off) return error.SkipZigTest;
    if (@import("sync/isolated.zig").inChild()) {
        const role = thread_role.fixture(.ui);
        defer role.exit();
        var fixture: RoleSiteSurface = .{ .surface = undefined };
        try fixture.init();
        defer fixture.deinit();
        const surface = fixture.surface;
        var runtime: apprt.runtime.Surface = .{ .app = undefined, .cursor_pos = .{ .x = -1, .y = -1 } };
        surface.rt_surface = &runtime;
        surface.alloc = std.testing.allocator;
        surface.config.keybind = .{};
        surface.config.key_remaps = .empty;
        surface.config.vt_kam_allowed = true;
        surface.size = .{
            .screen = .{ .width = 100, .height = 30 },
            .cell = .{ .width = 10, .height = 10 },
            .padding = .{},
        };
        // Exercise the KAM read, modifier and hover update, encoder read
        // and post-encode typing path without writing to a child process.
        surface.readonly = true;
        try std.testing.expectEqual(.consumed, try surface.keyCallback(.{
            .key = .key_a,
            .mods = .{ .shift = true },
            .utf8 = "A",
        }));
        try std.testing.expectEqual(@as(u32, 5), surface.renderer_state.handoff_gen.load(.monotonic));
        return;
    }
    try expectKeyDemandPairs(@src(), &.{
        .{ .key = "src/Surface.zig:keyCallback ui\n", .count = 3 },
        .{ .key = "src/Surface.zig:encodeKeyOpts ui\n", .count = 1 },
        .{ .key = "src/Surface.zig:modsChanged ui\n", .count = 1 },
    });
}

test "isolated: surface key demand records preedit, IME position and input submissions from .ui" {
    if (thread_role.layer == .off) return error.SkipZigTest;
    if (@import("sync/isolated.zig").inChild()) {
        const role = thread_role.fixture(.ui);
        defer role.exit();
        var fixture: RoleSiteSurface = .{ .surface = undefined };
        try fixture.init();
        defer fixture.deinit();
        const surface = fixture.surface;
        var runtime: apprt.runtime.Surface = .{ .app = undefined };
        surface.rt_surface = &runtime;
        surface.renderer_thread.wakeup = try @TypeOf(surface.renderer_thread.wakeup).init();
        defer surface.renderer_thread.wakeup.deinit();

        try surface.preeditCaretCallback(null, null, null);
        _ = surface.imePoint();
        surface.markInputSubmitted(.unlocked, 1);
        try std.testing.expectEqual(@as(u32, 3), surface.renderer_state.handoff_gen.load(.monotonic));
        return;
    }
    try expectKeyDemandPairs(@src(), &.{
        .{ .key = "src/Surface.zig:preeditCaretCallback ui\n", .count = 1 },
        .{ .key = "src/Surface.zig:imePoint ui\n", .count = 1 },
        .{ .key = "src/Surface.zig:markInputSubmitted ui\n", .count = 1 },
    });
}

test "isolated: a UI-only site driven from a .termio thread is recorded, and its compare fails one PAIR-OUTSIDE-TABLE (acceptance test 4)" {
    if (thread_role.layer == .off) return error.SkipZigTest;
    const isolated = @import("sync/isolated.zig");
    if (isolated.inChild()) {
        var fixture: RoleSiteSurface = .{ .surface = undefined };
        try fixture.init();
        defer fixture.deinit();
        const TermioThread = struct {
            selected: bool = true,

            /// The termio thread, which hasSelection's row (UI only) does
            /// not list, asks a UI-only question.
            fn askSelection(self: *@This(), surface: *const Surface) void {
                const role = thread_role.enter(.termio);
                defer role.exit();
                self.selected = surface.hasSelection();
            }
        };
        var termio_thread: TermioThread = .{};
        const thread = try std.Thread.spawn(.{}, TermioThread.askSelection, .{ &termio_thread, fixture.surface });
        thread.join();
        try std.testing.expect(!termio_thread.selected);
        return;
    }
    // The site is a production function, so the pair is in its row's file.
    try isolated.expectOffTable(@src(), .{ .function = "src/Surface.zig:hasSelection", .role = "termio" });
}

test "isolated: the compare names both instantiations of confirmQuitAnswer (acceptance test 10)" {
    if (thread_role.layer == .off) return error.SkipZigTest;
    const isolated = @import("sync/isolated.zig");
    // RQ16: names only (see isolated.zig's site-shape test).
    if (!@import("sync/symbolise.zig").names_checked) return error.SkipZigTest;
    if (isolated.inChild()) {
        // The app thread asks whether a close needs confirming.
        const role = thread_role.fixture(.ui);
        defer role.exit();
        var fixture: RoleSiteSurface = .{ .surface = undefined };
        try fixture.init();
        defer fixture.deinit();
        fixture.surface.config.confirm_close_surface = .true;
        // The waiting form locks; the no-wait form tries, and gets it.
        _ = fixture.surface.needsConfirmQuit();
        try std.testing.expect(fixture.surface.needsConfirmQuitNoWait() != null);
        return;
    }
    // Each instantiation is its own symbol (`confirmQuitAnswer__anon_N`),
    // which the compare matches to the row with the suffix stripped.
    try isolated.expectShapes(@src(), "src/Surface.zig:", &.{
        .{ .name = "confirmQuitAnswer", .lines = 2, .instantiated = true },
    }, "ui");
}

/// Called from the app thread to handle mailbox messages to our specific
/// surface.
pub fn handleMessage(self: *Surface, msg: Message) !void {
    switch (msg) {
        .change_config => |config| try self.updateConfig(config),

        .window_visibility => |visible| {
            if (comptime @hasDecl(apprt.Surface, "requestWindowVisibility")) {
                self.rt_surface.requestWindowVisibility(visible);
            }
        },

        .set_title => |*v| {
            // We ignore the message in case the title was set via config.
            if (self.config.title != null) {
                log.debug("ignoring title change request since static title is set via config", .{});
                return;
            }

            // The ptrCast just gets sliceTo to return the proper type.
            // We know that our title should end in 0.
            const slice = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(v)), 0);
            log.debug("changing title \"{s}\"", .{slice});
            _ = try self.rt_app.performAction(
                .{ .surface = self },
                .set_title,
                .{ .title = slice },
            );
        },

        .report_title => |style| report_title: {
            if (!self.config.title_report) {
                log.info("report_title requested, but disabled via config", .{});
                break :report_title;
            }

            const title: ?[:0]const u8 = self.rt_surface.getTitle();
            const data = switch (style) {
                .csi_21_t => try self.alloc.print(
                    "\x1b]l{s}\x1b\\",
                    .{title orelse ""},
                ),
            };

            // We always use an allocating message because we don't know
            // the length of the title and this isn't a performance critical
            // path.
            self.queueIo(.{
                .write_alloc = .{
                    .alloc = self.alloc,
                    .data = data,
                },
            }, .unlocked);
        },

        .resize_window => |size| try self.resizeWindow(size),

        .color_change => |change| color_change: {
            // Notify our apprt, but don't send a mode 2031 DSR report
            // because VT sequences were used to change the color.
            _ = try self.rt_app.performAction(
                .{ .surface = self },
                .color_change,
                .{
                    .kind = switch (change.target) {
                        .palette => |v| @fromBackingInt(v),
                        .dynamic => |dyn| switch (dyn) {
                            .foreground => .foreground,
                            .background => .background,
                            .cursor => .cursor,
                            // Unsupported dynamic color change notification type
                            else => break :color_change,
                        },
                        // Special colors aren't supported for change notification
                        .special => break :color_change,
                    },
                    .r = change.color.r,
                    .g = change.color.g,
                    .b = change.color.b,
                },
            );
        },

        .set_mouse_shape => |shape| {
            log.debug("changing mouse shape: {}", .{shape});
            _ = try self.rt_app.performAction(
                .{ .surface = self },
                .mouse_shape,
                shape,
            );
        },

        .clipboard_read => |clipboard| {
            if (self.config.clipboard_read == .deny) {
                log.info("application attempted to read clipboard, but 'clipboard-read' is set to deny", .{});
                return;
            }

            _ = try self.startClipboardRequest(.standard, .{ .osc_52_read = clipboard });
        },

        .kitty_clipboard_read => |req| try self.kittyClipboardRead(req),

        .kitty_clipboard_write => |req| try self.kittyClipboardWrite(req),

        .clipboard_write => |w| switch (w.req) {
            .small => |v| try self.clipboardWrite(v.data[0..v.len], w.clipboard_type),
            .stable => |v| try self.clipboardWrite(v, w.clipboard_type),
            .alloc => |v| {
                defer v.alloc.free(v.data);
                try self.clipboardWrite(v.data, w.clipboard_type);
            },
        },

        .pwd_change => |w| {
            defer w.deinit();

            var stack_buf: [256]u8 = undefined;
            var stack: std.heap.BufferFirstAllocator = .init(&stack_buf, self.alloc);
            const alloc = stack.allocator();
            const str = try alloc.dupeSentinel(u8, w.slice(), 0);
            defer alloc.free(str);

            _ = try self.rt_app.performAction(
                .{ .surface = self },
                .pwd,
                .{ .pwd = str },
            );
        },

        .close => self.close(),

        .child_exited => |v| self.childExited(v),

        .desktop_notification => |notification| {
            if (!self.config.desktop_notifications) {
                log.info("application attempted to display a desktop notification, but 'desktop-notifications' is disabled", .{});
                return;
            }

            const title = std.mem.sliceTo(&notification.title, 0);
            const body = std.mem.sliceTo(&notification.body, 0);
            try self.showDesktopNotification(title, body);
        },

        .redraw => self.redraw(),

        .renderer_health => |health| self.updateRendererHealth(health),

        .scrollbar => |scrollbar| self.updateScrollbar(scrollbar),

        .present_surface => try self.presentSurface(),

        .password_input => |v| try self.passwordInput(v),

        .ring_bell => bell: {
            const now: std.Io.Timestamp = .now(global.io(), .awake);
            if (self.last_bell_time) |last| {
                if (last.durationTo(now).toMilliseconds() < 100) break :bell;
            }
            self.last_bell_time = now;
            _ = self.rt_app.performAction(
                .{ .surface = self },
                .ring_bell,
                {},
            ) catch |err| {
                log.warn("apprt failed to ring bell={}", .{err});
            };
        },

        .program_status => |event| switch (event) {
            .report => |report| {
                defer report.data.deinit();
                self.programStatus(.{ .report = .{
                    .state = report.state,
                    .data = report.data.slice(),
                } });
            },
            .prompt => self.programStatus(.program_ended),
            .reset => self.programStatus(.reset),
        },

        .progress_report => |v| self.progressReport(v),

        .selection_scroll_tick => |active| {
            self.selection_scroll_active = active;
            try self.selectionScrollTick();
        },

        .start_command => {
            self.command_timer = .now(global.io(), .awake);
        },

        .stop_command => |v| timer: {
            const end: std.Io.Timestamp = .now(global.io(), .awake);
            const start = self.command_timer orelse break :timer;
            self.command_timer = null;
            const duration_raw = start.durationTo(end).nanoseconds;
            assert(duration_raw >= 0 and duration_raw <= std.math.maxInt(u64));

            const duration: Duration = .{
                .duration = @as(
                    u64,
                    @intCast(std.math.clamp(start.durationTo(end).nanoseconds, 0, std.math.maxInt(u64))),
                ),
            };
            log.debug("command took {f}", .{duration});

            _ = self.rt_app.performAction(
                .{ .surface = self },
                .command_finished,
                .{
                    .exit_code = v,
                    .duration = duration,
                },
            ) catch |err| {
                log.warn("apprt failed to notify command finish={}", .{err});
            };
        },

        .search_viewport_matches => |v| {
            var payload = v;
            if (!self.shouldAcceptSearchGeneration(payload.generation)) {
                payload.deinit();
                return;
            }

            self.renderer_thread.send(
                .{ .search_viewport_matches = payload },
            );
        },

        .search_selected_match => |v| {
            var payload = v;
            if (!self.shouldAcceptSearchGeneration(payload.generation)) {
                payload.deinit();
                return;
            }

            self.renderer_thread.send(
                .{ .search_selected_match = payload },
            );
        },

        .search_total => |v| {
            if (!self.shouldAcceptSearchGeneration(v.generation)) return;
            _ = try self.rt_app.performAction(
                .{ .surface = self },
                .search_total,
                .{ .total = v.total, .invalid = v.invalid },
            );
        },

        .search_selected => |v| {
            if (!self.shouldAcceptSearchGeneration(v.generation)) return;
            _ = try self.rt_app.performAction(
                .{ .surface = self },
                .search_selected,
                .{ .selected = v.selected },
            );
        },

        .search_match_rows => |rows| {
            defer rows.deinit();
            if (!self.shouldAcceptSearchGeneration(rows.generation)) return;
            _ = try self.rt_app.performAction(
                .{ .surface = self },
                .search_match_rows,
                .{ .rows = rows.rows.slice() },
            );
        },

        .search_clear => |v| {
            if (!self.shouldAcceptSearchGeneration(v.generation)) return;
            try self.syncClearSearchState(v.generation);
        },
    }
}

/// The rows an autoscroll tick moves the viewport while a selection drag
/// holds the pointer at `y`: up at the top edge, down at the bottom edge, or
/// null in between, where there is no autoscroll. We allow for a 1 pixel
/// buffer at the top and bottom to detect scroll even in full screen windows.
fn selectionScrollDelta(self: *const Surface, y: f32) ?isize {
    const max_y: f32 = @floatFromInt(self.size.screen.height);
    if (y <= 1) return -1;
    if (y >= max_y - 1) return 1;
    return null;
}

fn selectionScrollTick(self: *Surface) !void {
    const pos = try self.rt_surface.getCursorPos();
    const pos_vp = self.posToViewport(pos.x, pos.y);
    const dragging = self.mouse.click_state[@backingInt(input.MouseButton.left)] == .press and
        self.mouse.left_click_count > 0;
    const delta_: ?isize = if (dragging) self.selectionScrollDelta(pos.y) else null;

    // A drag that ended or came back inside before the first tick found the
    // scroll not active yet and left the timer running, so stop it here.
    const delta = delta_ orelse {
        if (self.selection_scroll_active) self.queueIo(
            .{ .selection_scroll = false },
            .unlocked,
        );
        return;
    };

    // We need our locked state for the remainder
    self.renderer_state.mutex.lockUncancelable();
    defer self.renderer_state.mutex.unlock();
    const t: *terminal.Terminal = self.renderer_state.terminal;

    // If our left-click pin no longer belongs to the active screen, we stop
    // our selection scroll.
    if (self.mouse.activeLeftClickPin(&t.screens) == null) {
        if (self.selection_scroll_active) self.queueIo(
            .{ .selection_scroll = false },
            .locked,
        );
        return;
    }

    // This was the timer's last tick. The drag that stopped it came back to
    // the edge too soon to start it again, so do that here.
    if (!self.selection_scroll_active) {
        self.queueIo(.{ .selection_scroll = true }, .locked);
        return;
    }

    // Scroll the viewport as required
    t.scrollViewport(.{ .delta = delta });

    // Next, trigger our drag behavior
    const pin = t.screens.active.pages.pin(.{
        .viewport = .{
            .x = pos_vp.x,
            .y = pos_vp.y,
        },
    }) orelse {
        if (comptime std.debug.runtime_safety) unreachable;
        return;
    };
    try self.dragLeftClick(pin, pos.x);

    // We modified our viewport and selection so we need to queue
    // a render.
    try self.queueRender();
}

fn childExited(self: *Surface, info: apprt.surface.Message.ChildExited) void {
    // Mark our flag that we exited immediately
    self.child_exited = true;

    // From here on any key press that encodes something closes the terminal
    // (`keyCallback`), so normal keyboard encoding has to be on whichever
    // way the exit is shown below: with a keyboard protocol or Win32 input
    // mode still set, a modifier press or a key release would encode and
    // close it. The program that asked for them is gone.
    {
        self.renderer_state.mutex.lockUncancelable();
        defer self.renderer_state.mutex.unlock();
        const t: *terminal.Terminal = self.renderer_state.terminal;
        t.modes.set(.disable_keyboard, false);
        t.modes.set(.win32_input, false);
        t.screens.active.kitty_keyboard.set(.set, .disabled);
    }

    // Program status records that describe running work end with the
    // process, whatever happens to the surface next.
    self.programStatus(.program_ended);

    // If our runtime was below some threshold then we assume that this
    // was an abnormal exit and we show an error message.
    if (info.runtime_ms <= self.config.abnormal_command_exit_runtime_ms) runtime: {
        // If the exit code is 0 then it was a good exit.
        if (info.exit_code == 0) break :runtime;

        log.warn("abnormal process exit detected, showing error message", .{});

        // Win32 banners are transient and omit the command and close
        // instructions, so this fork also writes the actionable report in the
        // terminal on Windows. Other apprts retain the native-or-terminal
        // fallback contract.
        if (self.rt_app.performAction(
            .{ .surface = self },
            .show_child_exited,
            info,
        ) catch |err| gui: {
            log.err("error trying to show native child exited GUI err={}", .{err});
            break :gui false;
        }) {
            if (comptime builtin.os.tag != .windows) return;
        }

        self.childExitedAbnormally(info) catch |err| {
            log.err("error handling abnormal child exit err={}", .{err});
            return;
        };
        if (comptime builtin.os.tag == .windows) {
            self.queueRender() catch |err| {
                log.warn("failed to notify renderer of abnormal child exit err={}", .{err});
            };
        }

        return;
    }

    // We output a message so that the user knows what's going on and
    // doesn't think their terminal just froze. We show this unconditionally
    // on close even if `wait_after_command` is false and the surface closes
    // immediately because if a user does an `undo` to restore a closed
    // surface then they will see this message and know the process has
    // completed.
    terminal: {
        // First try and show a native GUI message.
        if (self.rt_app.performAction(
            .{ .surface = self },
            .show_child_exited,
            info,
        ) catch |err| gui: {
            log.err("error trying to show native child exited GUI err={}", .{err});
            break :gui false;
        }) break :terminal;

        // If the native GUI can't be shown, display a text message in the
        // terminal.
        self.renderer_state.mutex.lockUncancelable();
        defer self.renderer_state.mutex.unlock();
        const t: *terminal.Terminal = self.renderer_state.terminal;
        t.carriageReturn();
        t.linefeed() catch break :terminal;
        t.printString("Process exited. Press any key to close the terminal.") catch
            break :terminal;
        t.modes.set(.cursor_visible, false);
    }

    // Waiting after command we stop here. The terminal is updated, our
    // state is updated, and now its up to the user to decide what to do.
    if (self.config.wait_after_command) return;

    // If we aren't waiting after the command, then we exit immediately
    // with no confirmation.
    self.close();
}

/// Hand a program status event (OSC 7501) to the apprt, which keeps the
/// records.
fn programStatus(self: *Surface, event: apprt.action.ProgramStatus) void {
    _ = self.rt_app.performAction(
        .{ .surface = self },
        .program_status,
        event,
    ) catch |err| {
        log.warn("apprt failed to apply program status err={}", .{err});
    };
}

/// Hand a progress report (OSC 9;4) to the apprt.
fn progressReport(self: *Surface, report: terminal.osc.Command.ProgressReport) void {
    self.last_progress_report = report;
    if (!self.config.progress_style) return;
    _ = self.rt_app.performAction(
        .{ .surface = self },
        .progress_report,
        report,
    ) catch |err| {
        log.warn("apprt failed to report progress err={}", .{err});
    };
}

/// Called when the child process exited abnormally.
fn childExitedAbnormally(
    self: *Surface,
    info: apprt.surface.Message.ChildExited,
) !void {
    var arena = ArenaAllocator.init(self.alloc);
    defer arena.deinit();
    const alloc = arena.allocator();

    // Build up our command for the error message
    const command = try std.mem.join(alloc, " ", switch (self.io.backend) {
        .exec => |*exec| exec.subprocess.args,
    });
    const runtime_str = try alloc.print("{d} ms", .{info.runtime_ms});

    self.renderer_state.mutex.lockUncancelable();
    defer self.renderer_state.mutex.unlock();
    const t: *terminal.Terminal = self.renderer_state.terminal;

    // No matter what move the cursor back to the column 0.
    t.carriageReturn();

    // Reset styles
    try t.setAttribute(.{ .unset = {} });

    // If there is data in the viewport, we want to scroll down
    // a little bit and write a horizontal rule before writing
    // our message. This lets the use see the error message the
    // command may have output.
    const viewport_str = try t.plainString(alloc);
    if (viewport_str.len > 0) {
        try t.linefeed();
        for (0..t.cols) |_| try t.print(0x2501);
        t.carriageReturn();
        try t.linefeed();
        try t.linefeed();
    }

    // Output our error message
    try t.setAttribute(.{ .@"8_fg" = .bright_red });
    try t.setAttribute(.{ .bold = {} });
    try t.printString("noctty failed to launch the requested command:");
    try t.setAttribute(.{ .unset = {} });

    t.carriageReturn();
    try t.linefeed();
    try t.linefeed();
    try t.printString(command);
    try t.setAttribute(.{ .unset = {} });

    t.carriageReturn();
    try t.linefeed();
    try t.linefeed();
    try t.printString("Runtime: ");
    try t.setAttribute(.{ .@"8_fg" = .red });
    try t.printString(runtime_str);
    try t.setAttribute(.{ .unset = {} });

    const exit_code_str = try std.fmt.allocPrint(alloc, "{d}", .{info.exit_code});
    t.carriageReturn();
    try t.linefeed();
    try t.printString("Exit Code: ");
    try t.setAttribute(.{ .@"8_fg" = .red });
    try t.printString(exit_code_str);
    try t.setAttribute(.{ .unset = {} });

    t.carriageReturn();
    try t.linefeed();
    try t.linefeed();
    try t.printString("Press any key to close the window.");

    // Hide the cursor
    t.modes.set(.cursor_visible, false);
}

/// Called when the terminal detects there is a password input prompt.
fn passwordInput(self: *Surface, v: bool) !void {
    {
        self.renderer_state.mutex.lockUncancelable();
        defer self.renderer_state.mutex.unlock();

        // If our password input state is unchanged then we don't
        // waste time doing anything more.
        const old = self.io.terminal.flags.password_input;
        if (old == v) return;

        self.io.terminal.flags.password_input = v;
    }

    // Notify our apprt so it can do whatever it wants.
    _ = self.rt_app.performAction(
        .{ .surface = self },
        .secure_input,
        if (v) .on else .off,
    ) catch |err| {
        // We ignore this error because we don't want to fail this
        // entire operation just because the apprt failed to set
        // the secure input state.
        log.warn("apprt failed to set secure input state err={}", .{err});
    };

    try self.queueRender();
}

fn searchCallback(
    event: terminal.search.Thread.Event,
    generation: u64,
    ud: ?*anyopaque,
) void {
    // IMPORTANT: This function is run on the SEARCH THREAD! It is NOT SAFE
    // to access anything other than values that never change on the surface.
    // The surface is guaranteed to be valid for the lifetime of the search
    // thread.
    const search: *Search = @ptrCast(@alignCast(ud.?));

    // An ending search sends nothing more (see `pushSearchMessage`), so do
    // not copy what it would have sent.
    if (search.stopping.load(.acquire)) return;

    const self = search.surface;
    const current_generation = self.search_generation.load(.acquire);
    const event_tag = std.meta.activeTag(event);
    if (event_tag != .quit and
        !shouldAcceptSearchEvent(current_generation, generation)) return;

    // Shutdown clears must win over stale queued query generations. A fast
    // type-then-close can stop the search thread before it drains the newest
    // query message, so tag quit with the surface's current generation.
    const accepted_generation = if (event_tag == .quit) current_generation else generation;
    self.searchCallback_(&search.stopping, event, accepted_generation) catch |err| {
        log.warn("error in search callback err={}", .{err});
    };
}

fn apprtSearchSelectedIndex(idx: usize) usize {
    return idx + 1;
}

fn shouldAcceptSearchEvent(current_generation: u64, event_generation: u64) bool {
    return current_generation == event_generation;
}

fn shouldAcceptSearchGeneration(self: *Surface, generation: u64) bool {
    return shouldAcceptSearchEvent(self.search_generation.load(.acquire), generation);
}

fn nextSearchGeneration(self: *Surface) u64 {
    return self.search_generation.fetchAdd(1, .acq_rel) + 1;
}

fn searchCallback_(
    self: *Surface,
    stopping: *const std.atomic.Value(bool),
    event: terminal.search.Thread.Event,
    generation: u64,
) !void {
    // NOTE: This runs on the search thread.

    switch (event) {
        .viewport_matches => |matches_unowned| {
            var arena: ArenaAllocator = .init(self.alloc);
            errdefer arena.deinit();
            const alloc = arena.allocator();

            const matches = try alloc.dupe(terminal.highlight.Flattened, matches_unowned);
            for (matches) |*m| m.* = try m.clone(alloc);

            self.pushSearchMessage(stopping, .{ .search_viewport_matches = .{
                .generation = generation,
                .arena = arena,
                .matches = matches,
            } });
        },

        .selected_match => |selected_| {
            if (selected_) |sel| {
                // Copy the flattened match.
                var arena: ArenaAllocator = .init(self.alloc);
                errdefer arena.deinit();
                const alloc = arena.allocator();
                const match = try sel.highlight.clone(alloc);

                self.pushSearchMessage(stopping, .{ .search_selected_match = .{
                    .generation = generation,
                    .match = .{
                        .arena = arena,
                        .match = match,
                    },
                } });

                // Send the selected index to the surface mailbox
                self.pushSearchMessage(stopping, .{ .search_selected = .{
                    .generation = generation,
                    .selected = apprtSearchSelectedIndex(sel.idx),
                } });
            } else {
                // Reset our selected match
                self.pushSearchMessage(stopping, .{ .search_selected_match = .{
                    .generation = generation,
                    .match = null,
                } });

                // Reset the selected index
                self.pushSearchMessage(stopping, .{ .search_selected = .{
                    .generation = generation,
                    .selected = null,
                } });
            }
        },

        .total_matches => |total| {
            self.pushSearchMessage(stopping, .{ .search_total = .{
                .generation = generation,
                .total = total,
            } });
        },

        .invalid_query => {
            self.pushSearchMessage(stopping, .{ .search_total = .{
                .generation = generation,
                .total = 0,
                .invalid = true,
            } });
        },

        .match_rows => |rows| {
            self.pushSearchMessage(stopping, .{ .search_match_rows = .{
                .generation = generation,
                .rows = try apprt.surface.Message.SearchRowsReq.init(
                    self.alloc,
                    rows,
                ),
            } });
        },

        // When we quit, tell our renderer to reset any search state.
        .quit => {
            self.pushSearchMessage(stopping, .{ .search_clear = .{ .generation = generation } });
        },

        // Unhandled, so far.
        .complete => {},
    }
}

/// Send a search event to the app thread. This runs on the search thread.
///
/// The app thread joins the search thread when a search ends
/// (`Search.deinit`) and cannot drain the app mailbox while it waits, so a
/// full mailbox would hang both threads. Once `stopping` is set, messages
/// are dropped, with what they own, and a push already waiting for room
/// gives up. Nothing is lost: ending a search clears the search state
/// itself (`endSearch`, `syncClearSearchState`) under a newer generation,
/// which rejects any message from the ended search, and a closing surface
/// has left the app.
fn pushSearchMessage(
    self: *Surface,
    stopping: *const std.atomic.Value(bool),
    msg: apprt.surface.Message,
) void {
    if (!stopping.load(.acquire) and
        self.surfaceMailbox().push(msg, .{ .forever_unless = stopping }) > 0) return;
    var dropped = msg;
    dropped.deinit();
}

/// Call this when modifiers change. This is safe to call even if modifiers
/// match the previous state.
///
/// This is not publicly exported because modifier changes happen implicitly
/// on mouse callbacks, key callbacks, etc.
///
/// The renderer state mutex MUST NOT be held.
fn modsChanged(self: *Surface, mods: input.Mods) void {
    // The only place we keep track of mods currently is on the mouse.
    if (mouseModsChanged(self.mouse.mods, mods)) {
        // The mouse mods only contain binding modifiers since we don't
        // want caps/num lock or sided modifiers to affect the mouse.
        self.mouse.mods = mods.binding();

        // We also need to update the renderer so it knows if it should
        // highlight links. Additionally, mark the screen as dirty so
        // that the highlight state of all links is properly updated.
        const links_redraw = links_redraw: {
            self.renderer_state.lockDemand();
            defer self.renderer_state.unlockDemand();
            self.renderer_state.mouse.mods = self.mouseModsWithCapture(self.mouse.mods);

            // A frame no link can change would present for every Shift or
            // Ctrl press, ahead of the character it types.
            if (!modsChangeIsDrawn(self.renderer_state.mouse.point, self.config.links)) {
                break :links_redraw false;
            }

            // We use the clear screen dirty flag to force a rebuild of all
            // rows because changing mouse mods can affect the highlight state
            // of a link.
            self.renderer_state.terminal.flags.dirty.clear = true;
            break :links_redraw true;
        };

        if (links_redraw) self.queueRender() catch |err| {
            // Not a big deal if this fails.
            log.warn("failed to notify renderer of mods change err={}", .{err});
        };
    }
}

/// Whether a change of the mouse mods can change a frame. They only decide
/// link highlighting: of the link under the pointer, for which
/// `mouseRefreshLinks` leaves the renderer's mouse `point` set (OSC 8 links,
/// `hover_mods`), and of `always_mods` links wherever the pointer is.
fn modsChangeIsDrawn(
    point: ?terminal.point.Coordinate,
    links: []const DerivedConfig.Link,
) bool {
    if (point != null) return true;
    for (links) |link| {
        if (link.highlight == .always_mods) return true;
    }
    return false;
}

/// Whether a mods update changes anything the mouse actually tracks.
///
/// `current` is always a `binding()` value, so `incoming` has to be reduced
/// the same way before the two are compared. Comparing the raw value made
/// this always report a change whenever a lock key was on — Num Lock is on by
/// default on most Windows keyboards — so every `WM_MOUSEMOVE` marked the
/// whole screen dirty and presented a frame identical to the one already on
/// screen. That is the unexplained idle repaint in #134: Windows delivers
/// mouse moves for foreground and z-order changes under a stationary cursor,
/// not only for real motion.
fn mouseModsChanged(current: input.Mods, incoming: input.Mods) bool {
    return !current.equal(incoming.binding());
}

/// Call this whenever the mouse moves or mods changed. The time
/// at which this is called may matter for the correctness of other
/// mouse events (see cursorPosCallback) but this is shared logic
/// for multiple events.
fn mouseRefreshLinks(
    self: *Surface,
    pos: apprt.CursorPos,
    pos_vp: terminal.point.Coordinate,
    over_link: bool,
) !void {
    // If the position is outside our viewport, do nothing
    if (pos.x < 0 or pos.y < 0) return;

    // Update the last point that we checked for links so we don't
    // recheck if the mouse moves some pixels to the same point.
    self.mouse.link_point = pos_vp;

    // We use an arena for everything below to make things easy to clean up.
    // In the case we don't do any allocs this is very cheap to setup
    // (effectively just struct init).
    var arena = ArenaAllocator.init(self.alloc);
    defer arena.deinit();
    const alloc = arena.allocator();

    // Get our link at the current position. This returns null if there
    // isn't a link OR if we shouldn't be showing links for some reason
    // (see further comments for cases).
    const link_: ?apprt.action.MouseOverLink, const preview: bool = link: {
        // If we clicked and our mouse moved cells then we never
        // highlight links until the mouse is unclicked. This follows
        // standard macOS and Linux behavior where a click and drag cancels
        // mouse actions.
        const left_idx = @backingInt(input.MouseButton.left);
        if (self.mouse.click_state[left_idx] == .press) click: {
            const pin = self.mouse.activeLeftClickPin(&self.io.terminal.screens) orelse break :click;
            const click_pt = self.io.terminal.screens.active.pages.pointFromPin(
                .viewport,
                pin.*,
            ) orelse break :click;

            if (!click_pt.coord().eql(pos_vp)) {
                log.debug("mouse moved while left click held, ignoring link hover", .{});
                break :link .{ null, false };
            }
        }

        const link = (try self.linkAtPos(pos)) orelse break :link .{ null, false };
        switch (link.action) {
            .open => {
                const str = try self.io.terminal.screens.active.selectionString(alloc, .{
                    .sel = link.selection,
                    .trim = false,
                });
                break :link .{
                    .{ .url = str },
                    self.config.link_previews == .true,
                };
            },

            ._open_osc8 => {
                // Show the URL in the status bar
                const pin = link.selection.start();
                const uri = self.osc8URI(pin) orelse {
                    log.warn("failed to get URI for OSC8 hyperlink", .{});
                    break :link .{ null, false };
                };
                break :link .{
                    .{ .url = try alloc.dupeSentinel(u8, uri, 0) },
                    self.config.link_previews != .false,
                };
            },
        }
    };

    // If we found a link, setup our internal state and notify the
    // apprt so it can highlight it.
    if (link_) |link| {
        self.renderer_state.mouse.point = pos_vp;
        self.mouse.over_link = true;
        self.renderer_state.terminal.screens.active.dirty.hyperlink_hover = true;
        _ = try self.rt_app.performAction(
            .{ .surface = self },
            .mouse_shape,
            .pointer,
        );

        if (preview) {
            _ = try self.rt_app.performAction(
                .{ .surface = self },
                .mouse_over_link,
                link,
            );
        }

        try self.queueRender();
        return;
    }

    // No link under the pointer for the renderer to light up either, so a
    // later modifier press need not redraw (`modsChangeIsDrawn`).
    self.renderer_state.mouse.point = null;

    // No link, if we're previously over a link then we need to clear
    // the over-link apprt state.
    if (over_link) {
        _ = try self.rt_app.performAction(
            .{ .surface = self },
            .mouse_shape,
            self.io.terminal.mouse_shape,
        );
        _ = try self.rt_app.performAction(
            .{ .surface = self },
            .mouse_over_link,
            .{ .url = "" },
        );
        try self.queueRender();
        return;
    }
}

/// The paint may hold renderer locks. Defer recovery to an app tick without
/// waiting for space in the queue that this same thread has to drain.
pub fn queueRendererHealth(self: *Surface, health: rendererpkg.Health) void {
    comptime assert(apprt.App.must_draw_from_app_thread);
    if (self.renderer_health == health) return;
    self.renderer_health = health;
    self.renderer_health_pending = true;
    self.app.renderer_health_pending = true;
    self.rt_app.wakeup();
}

/// Called when our renderer health state changes.
fn updateRendererHealth(self: *Surface, health: rendererpkg.Health) void {
    log.warn("renderer health status change status={}", .{health});
    _ = self.rt_app.performAction(
        .{ .surface = self },
        .renderer_health,
        health,
    ) catch |err| {
        log.warn("failed to notify app of renderer health change err={}", .{err});
    };
}

test "surface apprtSearchSelectedIndex converts to one-based display index" {
    try std.testing.expectEqual(@as(usize, 1), apprtSearchSelectedIndex(0));
    try std.testing.expectEqual(@as(usize, 8), apprtSearchSelectedIndex(7));
}

test "surface shouldAcceptSearchEvent rejects stale search generations" {
    try std.testing.expect(shouldAcceptSearchEvent(7, 7));
    try std.testing.expect(!shouldAcceptSearchEvent(8, 7));
}

/// Called when the scrollbar state changes.
fn updateScrollbar(self: *Surface, scrollbar: terminal.Scrollbar) void {
    _ = self.rt_app.performAction(
        .{ .surface = self },
        .scrollbar,
        scrollbar,
    ) catch |err| {
        log.warn("failed to notify app of scrollbar change err={}", .{err});
    };
}

/// Called when the render thread has pushed a new frame.
/// Notifies the apprt to redraw this surface.
fn redraw(self: *Surface) void {
    _ = self.rt_app.performAction(
        .{ .surface = self },
        .render,
        {},
    ) catch |err| {
        log.warn("failed to notify app of frame present err={}", .{err});
    };
}

/// This should be called anytime `config_conditional_state` changes
/// so that the apprt can reload the configuration.
fn notifyConfigConditionalState(self: *Surface) void {
    _ = self.rt_app.performAction(
        .{ .surface = self },
        .reload_config,
        .{ .soft = true },
    ) catch |err| {
        log.warn("failed to notify app of config state change err={}", .{err});
    };
}

/// Update our configuration at runtime. This can be called by the apprt
/// to set a surface-specific configuration that differs from the app
/// or other surfaces.
pub fn updateConfig(
    self: *Surface,
    original: *const configpkg.Config,
) !void {
    // Apply our conditional state. If we fail to apply the conditional state
    // then we log and attempt to move forward with the old config.
    var config_: ?configpkg.Config = original.changeConditionalState(
        self.config_conditional_state,
    ) catch |err| err: {
        log.warn("failed to apply conditional state to config err={}", .{err});
        break :err null;
    };
    defer if (config_) |*c| c.deinit();

    // We want a config pointer for everything so we get that either
    // based on our conditional state or the original config.
    const config: *const configpkg.Config = if (config_) |*c| c else original;

    // Update our new derived config immediately
    const had_progress_style = self.config.progress_style;
    const derived = DerivedConfig.init(self.alloc, config) catch |err| {
        // If the derivation fails then we just log and return. We don't
        // hard fail in this case because we don't want to error the surface
        // when config fails we just want to keep using the old config.
        log.err("error updating configuration err={}", .{err});
        return;
    };
    self.config.deinit();
    self.config = derived;

    if (progressReportForConfigTransition(
        had_progress_style,
        self.config.progress_style,
        self.last_progress_report,
    )) |report| {
        _ = self.rt_app.performAction(
            .{ .surface = self },
            .progress_report,
            report,
        ) catch |err| {
            log.warn("failed to sync progress after progress-style change err={}", .{err});
        };
    }

    // If our mouse is hidden but we disabled mouse hiding, then show it again.
    if (!self.config.mouse_hide_while_typing and self.mouse.hidden) {
        self.showMouse();
    }

    // If we are in the middle of a key sequence, clear it.
    self.endKeySequence(.drop, .free);

    // Deactivate all key tables since they may have changed. Importantly,
    // we store pointers into the config as part of our table stack so
    // we can't keep them active across config changes. But this behavior
    // also matches key sequences.
    _ = self.deactivateAllKeyTables() catch |err| {
        log.warn("failed to deactivate key tables err={}", .{err});
    };

    // Before sending any other config changes, we give the renderer a new font
    // grid. We could check to see if there was an actual change to the font,
    // but this is easier and pretty rare so it's not a performance concern.
    //
    // (Calling setFontSize builds and sends a new font grid to the renderer.)
    try self.setFontSize(font_size: {
        // If we have manually adjusted the font size, keep it that way.
        if (self.font_size_adjusted) {
            log.info("font size manually adjusted, preserving previous size on config reload", .{});
            break :font_size self.font_size;
        }

        // If we haven't, then we update to the configured font size.
        // This allows config changes to update the font size. We used to
        // never do this but it was a common source of confusion and people
        // assumed that Ghostty was broken! This logic makes more sense.
        var size = self.font_size;
        size.points = std.math.clamp(config.@"font-size", 1.0, 255.0);
        break :font_size size;
    }, .automatic);

    {
        // We need to store our configs in a heap-allocated pointer so that
        // our messages aren't huge.
        var renderer_message = try rendererpkg.Message.initChangeConfig(self.alloc, config);
        errdefer renderer_message.deinit();
        var termio_config_ptr = try self.alloc.create(termio.Termio.DerivedConfig);
        errdefer self.alloc.destroy(termio_config_ptr);
        termio_config_ptr.* = try termio.Termio.DerivedConfig.init(
            self.alloc,
            config,
            self.config_conditional_state,
        );
        errdefer termio_config_ptr.deinit();

        self.renderer_thread.send(renderer_message);
        self.queueIo(.{
            .change_config = .{
                .alloc = self.alloc,
                .ptr = termio_config_ptr,
            },
        }, .unlocked);
    }

    // With mailbox messages sent, we have to wake them up so they process it.
    self.queueRender() catch |err| {
        log.warn("failed to notify renderer of config change err={}", .{err});
    };

    // If we have a title set then we update our window to have the
    // newly configured title.
    if (config.title) |title| _ = try self.rt_app.performAction(
        .{ .surface = self },
        .set_title,
        .{ .title = title },
    );

    // Notify the window
    _ = try self.rt_app.performAction(
        .{ .surface = self },
        .config_change,
        .{ .config = config },
    );
}

fn progressReportForConfigTransition(
    had_progress_style: bool,
    has_progress_style: bool,
    last_report: ?terminal.osc.Command.ProgressReport,
) ?terminal.osc.Command.ProgressReport {
    if (had_progress_style and !has_progress_style) {
        return .{ .state = .remove };
    }

    if (!had_progress_style and has_progress_style) {
        return last_report;
    }

    return null;
}

test "progress-style disable clears native progress" {
    const report = progressReportForConfigTransition(
        true,
        false,
        .{ .state = .set, .progress = 50 },
    ).?;
    try std.testing.expectEqual(terminal.osc.Command.ProgressReport.State.remove, report.state);
    try std.testing.expect(report.progress == null);
}

test "progress-style enable replays retained progress report" {
    const report = progressReportForConfigTransition(
        false,
        true,
        .{ .state = .set, .progress = 50 },
    ).?;
    try std.testing.expectEqual(terminal.osc.Command.ProgressReport.State.set, report.state);
    try std.testing.expectEqual(@as(?u8, 50), report.progress);

    try std.testing.expect(progressReportForConfigTransition(false, true, null) == null);
    try std.testing.expect(progressReportForConfigTransition(true, true, .{ .state = .set }) == null);
}

const InitialSizeError = error{
    ContentScaleUnavailable,
    SurfaceSizeUnavailable,
    AppActionFailed,
};

/// Recalculate the initial size of the window based on the
/// configuration and invoke the apprt `initial_size` action if
/// necessary.
fn recomputeInitialSize(self: *Surface, io_mode: ResizeIoMode, resize_window: bool) InitialSizeError!void {
    // Both width and height must be set for this to work, as
    // documented on the config options.
    if (self.config.window_height <= 0 or
        self.config.window_width <= 0) return;

    const scale = self.rt_surface.getContentScale() catch
        return error.ContentScaleUnavailable;
    const height = @max(
        self.config.window_height,
        min_window_height_cells,
    ) * self.size.cell.height;
    const width = @max(
        self.config.window_width,
        min_window_width_cells,
    ) * self.size.cell.width;
    const width_f32: f32 = @floatFromInt(width);
    const height_f32: f32 = @floatFromInt(height);

    // The final values are affected by content scale and we need to
    // account for the padding so we get the exact correct grid size.
    const final_width: u32 =
        @as(u32, @intFromFloat(@ceil(width_f32 / scale.x))) +
        self.size.padding.left +
        self.size.padding.right;
    const final_height: u32 =
        @as(u32, @intFromFloat(@ceil(height_f32 / scale.y))) +
        self.size.padding.top +
        self.size.padding.bottom;

    _ = self.rt_app.performAction(
        .{ .surface = self },
        .initial_size,
        .{ .width = final_width, .height = final_height, .resize_window = resize_window },
    ) catch return error.AppActionFailed;
    if (!resize_window) return;

    const surface_size = self.rt_surface.getSize() catch
        return error.SurfaceSizeUnavailable;
    const screen_size: rendererpkg.ScreenSize = .{
        .width = surface_size.width,
        .height = surface_size.height,
    };
    if (!self.size.screen.equals(screen_size)) {
        self.resizeWithIoMode(screen_size, io_mode) catch return error.AppActionFailed;
    }
}

/// Handle a request from the running program (CSI 8 t) to resize the
/// window to the given grid size.
fn resizeWindow(
    self: *Surface,
    size: terminal.StreamAction.ResizeWindow,
) !void {
    if (!self.config.vt_window_resize_allowed) {
        log.info("resize_window requested, but disabled via config", .{});
        return;
    }

    // Our cell size and padding are in pixels but the apprt expects
    // points. We use the configured padding rather than the current
    // padding since balanced padding depends on the size.
    const scale = try self.rt_surface.getContentScale();
    const padding = self.config.scaledPadding(
        scale.x * font.face.default_dpi,
        scale.y * font.face.default_dpi,
    );
    const width: f32 = @floatFromInt(@max(size.columns, min_resize_width_cells) *
        self.size.cell.width + padding.left + padding.right);
    const height: f32 = @floatFromInt(@max(size.rows, min_resize_height_cells) *
        self.size.cell.height + padding.top + padding.bottom);

    // A zero dimension is passed through so the apprt keeps it as is.
    _ = try self.rt_app.performAction(
        .{ .surface = self },
        .resize_window,
        .{
            .width = if (size.columns > 0) @intFromFloat(@ceil(width / scale.x)) else 0,
            .height = if (size.rows > 0) @intFromFloat(@ceil(height / scale.y)) else 0,
        },
    );
}

/// Represents text read from the terminal and some metadata about it
/// that is often useful to apprts.
pub const Text = struct {
    /// The text that was read from the terminal.
    text: [:0]const u8,

    /// The viewport information about this text, if it is visible in
    /// the viewport.
    viewport: ?Viewport = null,

    pub const Viewport = struct {
        /// The top-left corner of the selection in pixels within the viewport.
        tl_px_x: f64,
        tl_px_y: f64,

        /// The linear offset of the start of the selection and the length.
        /// This is "linear" in the sense that it is the offset in the
        /// flattened viewport as a single array of text.
        ///
        /// Note: these values are currently wrong if there is a partially
        /// visible selection in the viewport (i.e. the top-left or
        /// bottom-right of the selection is outside the viewport). But the
        /// apprt usecase we have right now doesn't require these to be
        /// correct so... let's fix this later. The wrong values will always
        /// be within the text bounds so we aren't risking an overflow.
        offset_start: u32,
        offset_len: u32,
    };

    pub fn deinit(self: *Text, alloc: Allocator) void {
        alloc.free(self.text);
    }
};

/// Grab the value of text at the given selection point. Note that the
/// selection structure is used as a way to determine the area of the
/// screen to read from, it doesn't have to match the user's current
/// selection state.
///
/// The returned value contains allocated data and must be deinitialized.
pub fn dumpText(
    self: *Surface,
    alloc: Allocator,
    sel: terminal.Selection,
) !Text {
    self.renderer_state.mutex.lockUncancelable();
    defer self.renderer_state.mutex.unlock();
    return try self.dumpTextLocked(alloc, sel);
}

/// Same as `dumpText` but assumes the renderer state mutex is already
/// held.
pub fn dumpTextLocked(
    self: *Surface,
    alloc: Allocator,
    sel: terminal.Selection,
) !Text {
    // Read out the text
    const text = try self.io.terminal.screens.active.selectionString(alloc, .{
        .sel = sel,
        .trim = false,
    });
    errdefer alloc.free(text);

    // Calculate our viewport info if we can.
    const vp: ?Text.Viewport = viewport: {
        // If our bottom right pin is before the viewport, then we can't
        // possibly have this text be within the viewport.
        const vp_tl_pin = self.io.terminal.screens.active.pages.getTopLeft(.viewport);
        const br_pin = sel.bottomRight(self.io.terminal.screens.active);
        if (br_pin.before(vp_tl_pin)) break :viewport null;

        // If our top-left pin is after the viewport, then we can't possibly
        // have this text be within the viewport.
        const vp_br_pin = self.io.terminal.screens.active.pages.getBottomRight(.viewport) orelse {
            // I don't think this is possible but I don't want to crash on
            // that assertion so let's just break out...
            log.warn("viewport bottom-right pin not found, bug?", .{});
            break :viewport null;
        };
        const tl_pin = sel.topLeft(self.io.terminal.screens.active);
        if (vp_br_pin.before(tl_pin)) break :viewport null;

        // We established that our top-left somewhere before the viewport
        // bottom-right and that our bottom-right is somewhere after
        // the top-left. This means that at least some portion of our
        // selection is within the viewport.

        // Our top-left point. If it doesn't exist in the viewport it must
        // be before and we can return (0,0).
        const tl_pt: terminal.Point = self.io.terminal.screens.active.pages.pointFromPin(
            .viewport,
            tl_pin,
        ) orelse tl: {
            if (comptime std.debug.runtime_safety) {
                assert(tl_pin.before(vp_tl_pin));
            }

            break :tl .{ .viewport = .{} };
        };

        // Our bottom-right point. If it doesn't exist in the viewport
        // it must be the bottom-right of the viewport.
        const br_pt = self.io.terminal.screens.active.pages.pointFromPin(
            .viewport,
            br_pin,
        ) orelse br: {
            if (comptime std.debug.runtime_safety) {
                assert(vp_br_pin.before(br_pin));
            }

            break :br self.io.terminal.screens.active.pages.pointFromPin(
                .viewport,
                vp_br_pin,
            ).?;
        };

        const tl_coord = tl_pt.coord();
        const br_coord = br_pt.coord();

        // Our sizes are all scaled so we need to send the unscaled values back.
        const content_scale = self.rt_surface.getContentScale() catch .{ .x = 1, .y = 1 };
        const x: f64 = x: {
            // Simple x * cell width gives the left
            var x: f64 = @floatFromInt(tl_coord.x * self.size.cell.width);

            // Add padding
            x += @floatFromInt(self.size.padding.left);

            // Scale
            x /= content_scale.x;

            break :x x;
        };
        const y: f64 = y: {
            // Simple y * cell height gives the top
            var y: f64 = @floatFromInt(tl_coord.y * self.size.cell.height);

            // We want the text baseline
            y += @floatFromInt(self.size.cell.height);
            y -= @floatFromInt(self.font_metrics.cell_baseline);

            // Add padding
            y += @floatFromInt(self.size.padding.top);

            // Scale
            y /= content_scale.y;

            break :y y;
        };

        // Utilize viewport sizing to convert to offsets
        const start = tl_coord.y * self.io.terminal.screens.active.pages.cols + tl_coord.x;
        const end = br_coord.y * self.io.terminal.screens.active.pages.cols + br_coord.x;

        break :viewport .{
            .tl_px_x = x,
            .tl_px_y = y,
            .offset_start = start,
            .offset_len = end - start,
        };
    };

    return .{
        .text = text,
        .viewport = vp,
    };
}

/// The font families this surface's config names that no installed font
/// matched, so it shows the built-in font instead. Borrowed: valid until the
/// surface's font changes.
pub fn missingFontFamilies(self: *const Surface) []const [:0]const u8 {
    return self.app.font_grid_set.missingFamilies(self.font_grid_key);
}

/// Returns true if the terminal has a selection.
pub fn hasSelection(self: *const Surface) bool {
    self.renderer_state.mutex.lockUncancelable();
    defer self.renderer_state.mutex.unlock();
    return self.io.terminal.screens.active.selection != null;
}

/// Returns the selected text. This is allocated.
pub fn selectionString(self: *Surface, alloc: Allocator) !?[:0]const u8 {
    self.renderer_state.mutex.lockUncancelable();
    defer self.renderer_state.mutex.unlock();
    const sel = self.io.terminal.screens.active.selection orelse return null;
    return try self.io.terminal.screens.active.selectionString(alloc, .{
        .sel = sel,
        .trim = false,
    });
}

/// Returns the pwd of the terminal, if any. This is always copied because
/// the pwd can change at any point from termio. If we are calling from the IO
/// thread you should just check the terminal directly.
pub fn pwd(
    self: *const Surface,
    alloc: Allocator,
) Allocator.Error!?[]const u8 {
    self.renderer_state.mutex.lockUncancelable();
    defer self.renderer_state.mutex.unlock();
    const terminal_pwd = self.io.terminal.getPwd() orelse return null;
    return try alloc.dupe(u8, terminal_pwd);
}

/// Opens the text of a link or a path the user picked. A file the text names
/// is opened by its resolved path, with the line and column the text named
/// after it (`apprt.action.OpenUrl.location`); anything else goes to the
/// opener as written, which refuses what it must.
///
/// Must be called without the renderer state mutex held (see
/// `resolvePathForOpening`).
pub fn openLinkText(self: *Surface, text: []const u8) !void {
    const link = try self.resolvePathForOpening(text);
    defer if (link) |found| found.deinit(self.alloc);
    try self.openUrl(.{
        .kind = .unknown,
        .url = if (link) |found| found.path else text,
        .location = if (link) |found| found.location else null,
    });
}

/// The path to open for link text, when that is not the text itself
/// (`internal_os.local_path.linkTarget` on Windows). Takes the terminal's pwd
/// for a relative path.
///
/// Must be called without the renderer state mutex held: it takes the mutex
/// to copy the pwd, then checks the filesystem without it.
fn resolvePathForOpening(
    self: *Surface,
    path: []const u8,
) Allocator.Error!?internal_os.local_path.Link {
    const terminal_pwd: ?[]const u8 = if (std.fs.path.isAbsolute(path))
        null
    else
        try self.pwd(self.alloc) orelse return null;
    defer if (terminal_pwd) |p| self.alloc.free(p);
    if (comptime builtin.os.tag == .windows) return internal_os.local_path.linkTarget(
        self.alloc,
        path,
        .{ .dir = terminal_pwd, .wsl = self.launchesWsl() },
    );

    const base = terminal_pwd orelse return null;
    const resolved = try std.fs.path.resolve(self.alloc, &.{ base, path });
    std.Io.Dir.accessAbsolute(global.io(), resolved, .{}) catch {
        self.alloc.free(resolved);
        return null;
    };
    return .{ .path = resolved };
}

/// Whether this pane runs WSL, as its launch command says
/// (`termio.Exec.launchesWsl`).
pub fn launchesWsl(self: *const Surface) bool {
    return switch (self.io.backend) {
        .exec => |*exec| exec.launchesWsl(),
    };
}

/// The distribution named by `-d`/`--distribution` in this pane's `wsl.exe`
/// launch command, or null when the pane is not WSL or its distribution is
/// implicit (`termio.Exec.wslDistro`).
pub fn wslDistro(self: *const Surface) ?[]const u8 {
    return switch (self.io.backend) {
        .exec => |*exec| exec.wslDistro(),
    };
}

test "only a pane that is not WSL reads /c/x as C:\\x (#514)" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.txt", .data = "" });
    const file = try tmp.dir.realPathFileAlloc(std.testing.io, "a.txt", alloc);
    defer alloc.free(file);
    if (!configpkg.windows_shell.isDriveAbsolutePath(file)) return error.SkipZigTest;
    const text = try internal_os.local_path.testMsysPath(alloc, "", file);
    defer alloc.free(text);

    // An absolute path never reads the pwd, so the surface needs only its
    // allocator and its launch.
    const surface = try alloc.create(Surface);
    defer alloc.destroy(surface);
    surface.alloc = alloc;
    surface.io.backend = .{ .exec = undefined };

    surface.io.backend.exec.subprocess.wsl_launch = false;
    const got = try surface.resolvePathForOpening(text) orelse return error.TestExpectedLink;
    defer got.deinit(alloc);
    try std.testing.expect(std.ascii.eqlIgnoreCase(file, got.path));

    // In WSL `/c/x` is a Linux path: left to the opener as written, as before.
    surface.io.backend.exec.subprocess.wsl_launch = true;
    try std.testing.expect(try surface.resolvePathForOpening(text) == null);
}

test "link text hands the opener the file and the line and column it named" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "main.zig", .data = "" });
    const file = try tmp.dir.realPathFileAlloc(std.testing.io, "main.zig", alloc);
    defer alloc.free(file);
    if (!configpkg.windows_shell.isDriveAbsolutePath(file)) return error.SkipZigTest;

    const Hook = struct {
        var url_buf: [1024]u8 = undefined;
        var url_len: usize = 0;
        var location: ?internal_os.local_path.Location = null;
        var count: usize = 0;

        fn open(_: *Surface, action: apprt.action.OpenUrl) anyerror!void {
            count += 1;
            if (action.url.len > url_buf.len) return error.TestUrlTooLong;
            @memcpy(url_buf[0..action.url.len], action.url);
            url_len = action.url.len;
            location = action.location;
        }
    };
    Hook.count = 0;
    test_open_url = &Hook.open;
    defer test_open_url = null;

    // Absolute text never reads the pwd, so the surface needs only its
    // allocator and its launch.
    const surface = try alloc.create(Surface);
    defer alloc.destroy(surface);
    surface.alloc = alloc;
    surface.io.backend = .{ .exec = undefined };
    surface.io.backend.exec.subprocess.wsl_launch = false;

    const located = try std.fmt.allocPrint(alloc, "{s}:142:9", .{file});
    defer alloc.free(located);
    try surface.openLinkText(located);
    try std.testing.expectEqual(@as(usize, 1), Hook.count);
    try std.testing.expectEqualStrings(file, Hook.url_buf[0..Hook.url_len]);
    try std.testing.expectEqualDeep(@as(?internal_os.local_path.Location, .{ .line = 142, .col = 9 }), Hook.location);

    // Text with no location, or that names no file, carries none.
    const missing = try std.fmt.allocPrint(alloc, "{s}.missing:3", .{file});
    defer alloc.free(missing);
    for ([_][]const u8{ file, missing }) |text| {
        try surface.openLinkText(text);
        try std.testing.expectEqualStrings(text, Hook.url_buf[0..Hook.url_len]);
        try std.testing.expect(Hook.location == null);
    }
    try std.testing.expectEqual(@as(usize, 3), Hook.count);
}

/// Returns the x/y coordinate of where the IME (Input Method Editor)
/// keyboard should be rendered.
pub fn imePoint(self: *Surface) apprt.IMEPos {
    // Our sizes are all scaled so we need to send the unscaled values back.
    const content_scale = self.rt_surface.getContentScale() catch .{ .x = 1, .y = 1 };

    self.renderer_state.lockDemand();
    defer self.renderer_state.unlockDemand();
    // TODO: need to handle when scrolling and the cursor is not
    // in the visible portion of the screen.
    const cursor = self.renderer_state.terminal.screens.active.cursor;
    return imePosAt(
        self.size,
        content_scale,
        cursor.x,
        cursor.y,
        self.renderer_state.terminal.cols,
        if (self.renderer_state.preedit) |*preedit| preedit else null,
    );
}

/// Where the IME's windows go for the terminal cursor at cell (`cursor_x`,
/// `cursor_y`) on a grid `cols` wide: the bottom middle of the first cell
/// the preedit is drawn on, which is the cursor's cell unless the preedit
/// had to move left of it to fit.
pub fn imePosAt(
    size: rendererpkg.Size,
    content_scale: apprt.ContentScale,
    cursor_x: terminal.size.CellCountInt,
    cursor_y: terminal.size.CellCountInt,
    cols: terminal.size.CellCountInt,
    preedit: ?*const rendererpkg.State.Preedit,
) apprt.IMEPos {
    // The cells the preedit is drawn on.
    const start: usize, const cells: usize = if (preedit) |p| cells: {
        if (p.codepoints.len == 0 or cols == 0) break :cells .{ cursor_x, 0 };
        const placed = p.layout(cursor_x, cols - 1);
        break :cells .{ placed.start, @as(usize, placed.end - placed.start) + 1 };
    } else .{ cursor_x, 0 };

    const x: f64 = x: {
        // Simple x * cell width gives the top-left corner, then add padding offset
        var x: f64 = @floatFromInt(start * size.cell.width + size.padding.left);

        // We want the midpoint
        x += @as(f64, @floatFromInt(size.cell.width)) / 2;

        // And scale it
        x /= content_scale.x;

        break :x x;
    };

    const y: f64 = y: {
        // Simple y * cell height gives the top-left corner, then add padding offset
        var y: f64 = @floatFromInt(@as(usize, cursor_y) * size.cell.height + size.padding.top);

        // We want the bottom
        y += @floatFromInt(size.cell.height);

        // And scale it
        y /= content_scale.y;

        break :y y;
    };

    // Our height for now is always just the cell height because our preedit
    // rendering only renders in a single line.
    const height: f64 = height: {
        var height: f64 = @floatFromInt(size.cell.height);
        height /= content_scale.y;
        break :height height;
    };

    // The width the preedit is drawn with; it never wraps and never goes
    // past the last column.
    //
    // Note: we don't apply content scale here because it looks like
    // for some reason in macOS its already scaled. I'm not sure why
    // that is so I'm going to just leave this comment here so its known
    // that I left this out on purpose pending more investigation.
    const width: f64 = @floatFromInt(cells * size.cell.width);

    return .{
        .x = x,
        .y = y,
        .width = width,
        .height = height,
    };
}

test "IME windows go to the first cell the preedit is drawn on" {
    const testing = std.testing;
    const Preedit = rendererpkg.State.Preedit;
    // 96 DPI: 10 x 20 cells, 4 px padding, 10 columns.
    const size: rendererpkg.Size = .{
        .screen = .{ .width = 108, .height = 248 },
        .cell = .{ .width = 10, .height = 20 },
        .padding = .{ .top = 4, .bottom = 4, .left = 4, .right = 4 },
    };
    const one: apprt.ContentScale = .{ .x = 1, .y = 1 };

    // No preedit: the cursor's cell.
    try testing.expectEqual(apprt.IMEPos{ .x = 79, .y = 64, .width = 0, .height = 20 }, imePosAt(size, one, 7, 2, 10, null));

    // A preedit that fits starts at the cursor.
    const narrow: Preedit = .{ .codepoints = &.{ .{ .codepoint = 'a' }, .{ .codepoint = 'b' } } };
    try testing.expectEqual(apprt.IMEPos{ .x = 79, .y = 64, .width = 20, .height = 20 }, imePosAt(size, one, 7, 2, 10, &narrow));

    // A wide codepoint in the last column moves one cell left, and so do
    // the windows.
    const wide: Preedit = .{ .codepoints = &.{.{ .codepoint = 0xAC00, .wide = true }} };
    try testing.expectEqual(apprt.IMEPos{ .x = 89, .y = 64, .width = 20, .height = 20 }, imePosAt(size, one, 9, 2, 10, &wide));

    // From the last column, a caret after the text keeps a cell of its
    // own: "b" is drawn one cell left, and "a" is cut.
    const end_caret: Preedit = .{ .codepoints = &.{ .{ .codepoint = 'a' }, .{ .codepoint = 'b' } }, .caret = 2 };
    try testing.expectEqual(apprt.IMEPos{ .x = 89, .y = 64, .width = 10, .height = 20 }, imePosAt(size, one, 9, 2, 10, &end_caret));

    // A preedit too long for the row is cut, never moved: the cursor's
    // cell, and the width of the cells left.
    const long_cps: [15]Preedit.Codepoint = @splat(.{ .codepoint = 'a' });
    const long: Preedit = .{ .codepoints = &long_cps };
    try testing.expectEqual(apprt.IMEPos{ .x = 59, .y = 64, .width = 50, .height = 20 }, imePosAt(size, one, 5, 2, 10, &long));

    // 144 DPI: device pixels scaled by 1.5 come back unscaled.
    const scaled: rendererpkg.Size = .{
        .screen = .{ .width = 162, .height = 372 },
        .cell = .{ .width = 15, .height = 30 },
        .padding = .{ .top = 6, .bottom = 6, .left = 6, .right = 6 },
    };
    const pos = imePosAt(scaled, .{ .x = 1.5, .y = 1.5 }, 9, 2, 10, &wide);
    try testing.expectApproxEqAbs(@as(f64, (8 * 15 + 6 + 7.5) / 1.5), pos.x, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, (2 * 30 + 6 + 30) / 1.5), pos.y, 1e-9);
}

fn clipboardWrite(self: *const Surface, data: []const u8, loc: apprt.Clipboard) !void {
    if (self.config.clipboard_write == .deny) {
        log.info("application attempted to write clipboard, but 'clipboard-write' is set to deny", .{});
        return;
    }

    // Decode with the SIMD decoder, strict per the Kitty clipboard
    // spec that also governs OSC 52 base64 handling: a request with
    // characters outside the base64 alphabet is discarded entirely
    // (never partially decoded), while a missing-padding tail is
    // tolerated since OSC 52 has no way to report errors.
    var buf = try self.alloc.allocSentinel(u8, simd.base64.maxLen(data), 0);
    defer self.alloc.free(buf);
    const decoded = simd.base64.decodeStrict(data, buf, .optional) catch {
        log.info("application sent invalid base64 data for OSC 52", .{});
        return;
    };
    buf[decoded.len] = 0;

    // When clipboard-write is "ask" a prompt is displayed to the user asking
    // them to confirm the clipboard access. Each app runtime handles this
    // differently.
    const confirm = self.config.clipboard_write == .ask;
    const backing = self.osc52ClipboardBacking(loc);
    self.rt_surface.setClipboard(backing, &.{.{
        .mime = "text/plain",
        .data = buf[0..decoded.len :0],
    }}, confirm) catch |err| {
        log.err("error setting clipboard string err={}", .{err});
        return;
    };
}

/// Returns whether a clipboard took the selection. The caller tells the user
/// with `notifyCopied` once it has released the renderer mutex.
///
/// This must be called with the renderer mutex held.
fn copySelectionToClipboards(
    self: *Surface,
    sel: terminal.Selection,
    clipboards: []const apprt.Clipboard,
    format: input.Binding.Action.CopyToClipboard,
) !bool {
    // Create an arena to simplify memory management here.
    var arena = ArenaAllocator.init(self.alloc);
    defer arena.deinit();
    const alloc = arena.allocator();

    // The options we'll use for all formatting. We'll just override the
    // emit format.
    const opts: terminal.formatter.Options = .{
        .emit = .plain, // We'll override this below
        .unwrap = true,
        .trim = self.config.clipboard_trim_trailing_spaces,
        .codepoint_map = self.config.clipboard_codepoint_map.map.list,
        .background = self.io.terminal.colors.background.get(),
        .foreground = self.io.terminal.colors.foreground.get(),
        .palette = &self.io.terminal.colors.palette.current,
    };

    const ScreenFormatter = terminal.formatter.ScreenFormatter;
    var aw: std.Io.Writer.Allocating = .init(alloc);
    var contents_buf: [2]apprt.ClipboardContent = undefined;
    var contents: std.ArrayList(apprt.ClipboardContent) = .initBuffer(&contents_buf);
    switch (format) {
        .plain => {
            var formatter: ScreenFormatter = .init(self.io.terminal.screens.active, opts);
            formatter.content = .{ .selection = sel };
            try formatter.format(&aw.writer);
            contents.appendAssumeCapacity(.{
                .mime = "text/plain",
                .data = try aw.toOwnedSliceSentinel(0),
            });
        },

        .vt => {
            var formatter: ScreenFormatter = .init(self.io.terminal.screens.active, opts: {
                var copy = opts;
                copy.emit = .vt;
                break :opts copy;
            });
            formatter.content = .{ .selection = sel };
            try formatter.format(&aw.writer);

            // Codepoint mappings affect terminal cell text; formatter-generated
            // VT escape sequences are preserved as-is.
            contents.appendAssumeCapacity(.{
                .mime = "text/plain",
                .data = try aw.toOwnedSliceSentinel(0),
            });
        },

        .html => {
            var formatter: ScreenFormatter = .init(self.io.terminal.screens.active, opts: {
                var copy = opts;
                copy.emit = .html;
                break :opts copy;
            });
            formatter.content = .{ .selection = sel };
            try formatter.format(&aw.writer);

            // Codepoint mappings are applied before HTML encoding.
            contents.appendAssumeCapacity(.{
                .mime = "text/html",
                .data = try aw.toOwnedSliceSentinel(0),
            });
        },

        .mixed => {
            // First, generate plain text with codepoint mappings applied
            var formatter: ScreenFormatter = .init(self.io.terminal.screens.active, opts);
            formatter.content = .{ .selection = sel };
            try formatter.format(&aw.writer);
            contents.appendAssumeCapacity(.{
                .mime = "text/plain",
                .data = try aw.toOwnedSliceSentinel(0),
            });

            assert(aw.written().len == 0);
            // Second, generate HTML with the same codepoint mappings.
            formatter = .init(self.io.terminal.screens.active, opts: {
                var copy = opts;
                copy.emit = .html;

                // We purposely don't emit background/foreground for mixed
                // mode because the HTML contents is often used for rich text
                // input and with trimmed spaces it looks pretty bad.
                copy.background = null;
                copy.foreground = null;

                break :opts copy;
            });
            formatter.content = .{ .selection = sel };
            try formatter.format(&aw.writer);

            contents.appendAssumeCapacity(.{
                .mime = "text/html",
                .data = try aw.toOwnedSliceSentinel(0),
            });
        },
    }

    assert(contents.items.len > 0);
    var copied = false;
    for (clipboards) |clipboard| {
        // The runtime ignores a write to a clipboard it does not have.
        if (!self.rt_surface.supportsClipboard(clipboard)) continue;
        self.rt_surface.setClipboard(
            clipboard,
            contents.items,
            false,
        ) catch |err| {
            log.err(
                "error setting clipboard string clipboard={} err={}",
                .{ clipboard, err },
            );
            continue;
        };
        copied = true;
    }
    return copied;
}

/// Tell the user about a finished copy, unless they turned that off.
///
/// This must be called without the renderer mutex: showing a notification
/// can pump messages, and a focus change among them takes the mutex.
fn notifyCopied(self: *Surface, body: [:0]const u8) void {
    if (!self.config.app_notifications.@"clipboard-copy") return;
    self.showAppNotification("noctty", body) catch |err| {
        // Clipboard delivery is the requested action; a secondary desktop
        // notification failure must not turn a successful copy into a
        // failure or strand copy mode after the clipboard was updated.
        log.warn("failed to show clipboard copy notification err={}", .{err});
    };
}

/// Set the active selection and notify the apprt on a genuine state
/// transition. All selection mutations route through here rather than
/// `screen.select` directly so the notification fires consistently. To
/// also copy per `copy_on_select`, use `setSelectionAndCopy`.
///
/// This must be called with the renderer mutex held.
fn setSelection(self: *Surface, sel_: ?terminal.Selection) !void {
    // Compute the transition before `select` below, which untracks (frees)
    // the previous selection's tracked pins; reading them after would be a
    // use-after-free.
    const prev_ = self.io.terminal.screens.active.selection;
    const changed = changed: {
        const prev = prev_ orelse break :changed sel_ != null;
        const sel = sel_ orelse break :changed true;
        break :changed !sel.eql(prev);
    };

    try self.io.terminal.screens.active.select(sel_);

    if (changed) {
        _ = self.rt_app.performAction(
            .{ .surface = self },
            .selection_changed,
            {},
        ) catch |err| {
            log.warn("apprt failed selection_changed notification err={}", .{err});
        };
    }
}

/// Set a selection and, per `copy_on_select`, copy it to the clipboard.
/// For committing selection gestures (mouse release, select-all binding).
/// Returns whether it was copied, as `copySelectionToClipboards` does.
///
/// This must be called with the renderer mutex held.
fn setSelectionAndCopy(self: *Surface, sel: terminal.Selection) !bool {
    try self.setSelection(sel);

    switch (self.config.copy_on_select) {
        .none => return false,

        // The selection clipboard is set if supported, otherwise nothing is copied.
        .primary => {
            return try self.copySelectionToClipboards(
                sel,
                &.{.selection},
                .mixed,
            );
        },

        // Only the standard clipboard is set.
        .clipboard => {
            return try self.copySelectionToClipboards(
                sel,
                &.{.standard},
                .mixed,
            );
        },

        // Both standard and selection clipboards are set.
        .both => {
            return try self.copySelectionToClipboards(
                sel,
                &.{ .standard, .selection },
                .mixed,
            );
        },
    }
}

/// Drop the selection before input that goes to the child (a typed key, a
/// reported click or wheel tick, or alternate scroll), redrawing only if
/// there was one: the pty write that follows does not wake the renderer.
///
/// Precondition: the render_state mutex must be held.
fn clearSelectionForChildInput(self: *Surface) !void {
    if (self.io.terminal.screens.active.selection == null) return;
    try self.setSelection(null);
    try self.queueRender();
}

/// Drop the selection (always on Escape) and scroll to the bottom for a key
/// that types, as configured. Neither redraws unless it changed the screen.
/// What the key typed shows when the child echoes it, and that output wakes
/// the renderer on its own; a frame of the unchanged screen drawn first
/// takes the display's next refresh, and the echo shows one refresh later.
///
/// Precondition: the render_state mutex must be held.
fn dropSelectionAndScrollForTyping(self: *Surface, escape: bool) !void {
    if (self.config.selection_clear_on_typing or escape) {
        try self.clearSelectionForChildInput();
    }
    if (self.config.scroll_to_bottom.keystroke) try self.scrollToBottom();
}

test "Surface: typing redraws only what it changed on screen" {
    const testing = std.testing;
    const alloc = testing.allocator;

    // Typing runs on the app thread (PLAN.md §2.7 RQ8).
    const role = thread_role.fixture(.ui);
    defer role.exit();

    // Only what dropping the selection, scrolling, a mods change and queueing
    // a render read is set; the rest is zeroed so that a new read of an unset
    // pointer faults instead of reading garbage.
    const surface = try alloc.create(Surface);
    defer alloc.destroy(surface);
    @memset(std.mem.asBytes(surface), 0);
    const rt_surface = try alloc.create(apprt.runtime.Surface);
    defer alloc.destroy(rt_surface);
    @memset(std.mem.asBytes(rt_surface), 0);
    surface.rt_surface = rt_surface;
    surface.config.copy_on_select = .none;
    surface.config.selection_clear_on_typing = true;
    surface.config.scroll_to_bottom = .{ .keystroke = true };
    surface.renderer_thread.wakeup = try @TypeOf(surface.renderer_thread.wakeup).init();
    defer surface.renderer_thread.wakeup.deinit();
    surface.io.terminal = try .init(std.testing.io, alloc, .{ .cols = 10, .rows = 3 });
    defer surface.io.terminal.deinit(alloc);
    var mutex: rendererpkg.StateMutex = .{};
    surface.renderer_state.mutex = &mutex;
    surface.renderer_state.terminal = &surface.io.terminal;
    const t = &surface.io.terminal;
    {
        var stream = t.vtStream();
        defer stream.deinit();
        stream.nextSlice("1\r\n2\r\n3\r\n4\r\n5");
    }
    const Probe = struct {
        fn rendered(s: *Surface) bool {
            const core = rendererpkg.State.WakeSource.core_surface.bit();
            return s.renderer_state.takeWakeSources() & core != 0;
        }
        fn select(s: *Surface) !void {
            const screen = s.io.terminal.screens.active;
            const pin = screen.pages.pin(.{ .active = .{} }).?;
            try screen.select(terminal.Selection.init(pin, pin, false));
        }
    };

    // At the bottom with nothing selected, a typed key changes nothing on
    // screen and must not draw the unchanged frame ahead of its echo.
    try surface.dropSelectionAndScrollForTyping(false);
    try testing.expect(!Probe.rendered(surface));
    try surface.dropSelectionAndScrollForTyping(true);
    try testing.expect(!Probe.rendered(surface));

    // Dropping a selection is shown before the echo.
    try Probe.select(surface);
    try surface.dropSelectionAndScrollForTyping(false);
    try testing.expect(t.screens.active.selection == null);
    try testing.expect(Probe.rendered(surface));

    // So is the jump back to the bottom.
    t.scrollViewport(.{ .delta = -1 });
    try testing.expect(!t.screens.active.viewportIsBottom());
    try surface.dropSelectionAndScrollForTyping(false);
    try testing.expect(t.screens.active.viewportIsBottom());
    try testing.expect(Probe.rendered(surface));

    // Escape drops the selection even when typing does not; with both
    // options off, typing leaves the screen and the renderer alone.
    surface.config.selection_clear_on_typing = false;
    surface.config.scroll_to_bottom = .{ .keystroke = false };
    try Probe.select(surface);
    t.scrollViewport(.{ .delta = -1 });
    try surface.dropSelectionAndScrollForTyping(false);
    try testing.expect(t.screens.active.selection != null);
    try testing.expect(!t.screens.active.viewportIsBottom());
    try testing.expect(!Probe.rendered(surface));
    try surface.dropSelectionAndScrollForTyping(true);
    try testing.expect(t.screens.active.selection == null);
    try testing.expect(!t.screens.active.viewportIsBottom());
    try testing.expect(Probe.rendered(surface));

    // Shift around a capital letter changes nothing on screen either, and
    // a lock key is no mouse modifier at all.
    t.flags.dirty = .{};
    surface.modsChanged(.{ .shift = true });
    surface.modsChanged(.{ .shift = true, .num_lock = true });
    surface.modsChanged(.{});
    try testing.expect(!t.flags.dirty.clear);
    try testing.expect(!Probe.rendered(surface));

    // A modifier redraws when it can light up or turn off a link: the one
    // under the pointer, or `always_mods` links anywhere.
    surface.renderer_state.mouse.point = .{ .x = 0, .y = 0 };
    surface.modsChanged(.{ .ctrl = true });
    try testing.expect(t.flags.dirty.clear);
    try testing.expect(Probe.rendered(surface));
    surface.renderer_state.mouse.point = null;
    t.flags.dirty.clear = false;
    var links = [_]DerivedConfig.Link{.{
        .regex = undefined,
        .action = .{ .open = {} },
        .highlight = .{ .always_mods = .{ .ctrl = true } },
    }};
    surface.config.links = &links;
    surface.modsChanged(.{});
    try testing.expect(t.flags.dirty.clear);
    try testing.expect(Probe.rendered(surface));
}

/// Nesting count and pending flag for `beginResizeBatch`.
const ResizeBatch = struct {
    depth: u8 = 0,
    pending: bool = false,

    fn begin(self: *ResizeBatch) void {
        self.depth += 1;
    }

    /// Whether a resize must wait for the batch to end.
    fn hold(self: *ResizeBatch) bool {
        if (self.depth == 0) return false;
        self.pending = true;
        return true;
    }

    /// Whether ending one level closes the batch with a resize to send.
    fn end(self: *ResizeBatch) bool {
        if (self.depth == 0) return false;
        self.depth -= 1;
        if (self.depth > 0 or !self.pending) return false;
        self.pending = false;
        return true;
    }
};

test "Surface: a resize batch sends one resize when its last level ends" {
    const testing = std.testing;
    var batch: ResizeBatch = .{};
    try testing.expect(!batch.hold());
    batch.begin();
    batch.begin();
    try testing.expect(batch.hold());
    try testing.expect(batch.hold());
    try testing.expect(!batch.end());
    try testing.expect(batch.end());
    try testing.expect(!batch.end());
    batch.begin();
    try testing.expect(!batch.end());
}

test "Surface: resizes inside a batch reach termio once, with the final size and cells" {
    const testing = std.testing;
    const alloc = testing.allocator;
    // Only what resizeWithIoMode and queueIo read is set; the rest is zeroed.
    const surface = try alloc.create(Surface);
    defer alloc.destroy(surface);
    @memset(std.mem.asBytes(surface), 0);
    const rt_surface = try alloc.create(apprt.runtime.Surface);
    defer alloc.destroy(rt_surface);
    @memset(std.mem.asBytes(rt_surface), 0);
    surface.rt_surface = rt_surface;
    surface.config.window_padding_balance = .false;
    surface.size.cell = .{ .width = 10, .height = 20 };
    surface.io.mailbox = try termio.Mailbox.initSPSC(alloc);
    defer surface.io.mailbox.deinit(alloc);
    const queue = surface.io.mailbox.spsc.queue;

    // Outside a batch a resize goes straight to termio.
    try surface.resizeWithIoMode(.{ .width = 300, .height = 200 }, .queue);
    try testing.expectEqual(@as(u32, 300), queue.pop(testing.io).?.resize.screen.width);
    try testing.expect(queue.pop(testing.io) == null);

    // A DPI change: the size in the old cells, the new cells, the new size.
    surface.beginResizeBatch();
    surface.beginResizeBatch();
    try surface.resizeWithIoMode(.{ .width = 400, .height = 200 }, .queue);
    surface.size.cell = .{ .width = 14, .height = 31 };
    try surface.resizeWithIoMode(.{ .width = 500, .height = 310 }, .queue);
    surface.endResizeBatch();
    try testing.expect(queue.pop(testing.io) == null);
    surface.endResizeBatch();
    const size = queue.pop(testing.io).?.resize;
    try testing.expectEqual(@as(u32, 500), size.screen.width);
    try testing.expectEqual(@as(u32, 310), size.screen.height);
    try testing.expectEqual(@as(u32, 14), size.cell.width);
    try testing.expect(queue.pop(testing.io) == null);
}

/// Hold the terminal's resizes until `endResizeBatch`, which sends one with
/// the size as it is then. A DPI change sets the font and then the size,
/// and each sends a resize; on its own the first is the old pixel size in
/// the new cells, a grid neither monitor uses, which can wrap lines into
/// scrollback if termio applies it before the second arrives.
pub fn beginResizeBatch(self: *Surface) void {
    self.resize_batch.begin();
}

pub fn endResizeBatch(self: *Surface) void {
    if (self.resize_batch.end()) self.queueIo(.{ .resize = self.size }, .unlocked);
}

fn queueResize(self: *Surface) void {
    if (self.resize_batch.hold()) return;
    self.queueIo(.{ .resize = self.size }, .unlocked);
}

/// Change the cell size for the terminal grid. This can happen as
/// a result of changing the font size at runtime.
fn setCellSize(self: *Surface, next: rendererpkg.Size, resize_window: bool) void {
    self.size = next;
    self.syncBenchmarkMemoryGeometry();

    // Notify the terminal
    self.queueResize();

    // Update our terminal default size if necessary.
    self.recomputeInitialSize(.queue, resize_window) catch |err| {
        // We don't treat this as a fatal error because not setting
        // an initial size shouldn't stop our terminal from working.
        log.warn("unable to recompute initial window size: {}", .{err});
    };

    // Notify the window. The grid above has already changed, so a failure
    // here must not fail the font change halfway through it.
    _ = self.rt_app.performAction(
        .{ .surface = self },
        .cell_size,
        .{ .width = next.cell.width, .height = next.cell.height },
    ) catch |err| {
        log.warn("unable to notify the window of the new cell size: {}", .{err});
    };
}

const FontChange = enum { automatic, zoom, reset };

/// After a resize at 430,686 cells, input to a WSL pane took up to
/// 47 seconds. Budget 256K cells for interactive zoom. Smaller panes
/// can still reach 1 pt and an already oversized grid can shrink.
fn exceedsZoomLimit(current: rendererpkg.GridSize, next: rendererpkg.GridSize) bool {
    const cells = @as(u64, next.columns) * next.rows;
    return cells > 256 * 1024 and cells > @as(u64, current.columns) * current.rows;
}

/// This can only be called from the main thread.
fn setFontSize(self: *Surface, size: font.face.DesiredSize, change: FontChange) !void {
    log.debug("set font size size={}", .{size.points});

    // We need to build up a new font stack for this font size.
    const font_grid_key, const font_grid = try self.app.font_grid_set.ref(
        &self.config.font,
        size,
    );
    errdefer self.app.font_grid_set.deref(font_grid_key);

    var next = self.size;
    next.cell = .{
        .width = font_grid.metrics.cell_width,
        .height = font_grid.metrics.cell_height,
    };
    self.balancePaddingIfNeeded(&next);
    if (change != .automatic and exceedsZoomLimit(self.size.grid(), next.grid())) {
        self.app.font_grid_set.deref(font_grid_key);
        return;
    }

    // Manual changes update the reset target without reapplying startup
    // dimensions to a window the user may have resized.
    self.setCellSize(next, change == .automatic);
    if (change != .automatic) self.font_size_adjusted = change == .zoom;

    // Only record the new DPI once the fallible font update succeeds.
    // Otherwise contentScaleCallback would skip a retry after a failure.
    self.font_size = size;

    // Notify our render thread of the new font stack. The renderer
    // MUST accept the new font grid and deref the old.
    self.renderer_thread.send(.{
        .font_grid = .{
            .grid = font_grid,
            .set = &self.app.font_grid_set,
            .old_key = self.font_grid_key,
            .new_key = font_grid_key,
        },
    });

    // Once we've sent the key we can replace our key
    self.font_grid_key = font_grid_key;
    self.font_metrics = font_grid.metrics;

    // Schedule render which also drains our mailbox
    self.queueRender() catch unreachable;
}

/// This queues a render operation with the renderer thread. The render
/// isn't guaranteed to happen immediately but it will happen as soon as
/// practical.
fn queueRender(self: *Surface) !void {
    self.renderer_state.noteRenderWakeupNotify();
    self.renderer_state.noteWakeSource(.core_surface);
    if (comptime @hasDecl(apprt.Surface, "noteRendererCoreWakeupNotify")) {
        self.rt_surface.noteRendererCoreWakeupNotify();
    }
    try self.renderer_thread.wakeup.notify();
}

/// Called by the apprt when the surface's display is realized.
/// Notifies the renderer so it can begin rendering.
/// Safe to call from the main thread.
pub fn displayRealized(self: *Surface) !void {
    try self.renderer.displayRealized();
}

/// Called by the apprt when the surface's display is unrealized (the surface
/// is being destroyed or reparented). Safe to call from the main thread.
pub fn displayUnrealized(self: *Surface) void {
    self.renderer.displayUnrealized();

    // Wake the render thread so it notices `display_realized` is now false
    // and releases GPU resources (swap chain and shaders).
    self.renderer_thread.wakeup.notify() catch |err| {
        log.warn("failed to notify renderer thread of unrealize err={}", .{err});
    };
}

pub fn sizeCallback(self: *Surface, size: apprt.SurfaceSize) !void {
    // Crash metadata in case we crash in here
    crash.sentry.thread_state = self.crashThreadState();
    defer crash.sentry.thread_state = null;

    const new_screen_size: rendererpkg.ScreenSize = .{
        .width = size.width,
        .height = size.height,
    };

    // Update our screen size, but only if it actually changed. And if
    // the screen size didn't change, then our grid size could not have
    // changed, so we just return.
    if (self.size.screen.equals(new_screen_size)) return;

    try self.resize(new_screen_size);
}

fn resize(self: *Surface, size: rendererpkg.ScreenSize) !void {
    try self.resizeWithIoMode(size, .queue);
}

fn resizeBeforeIoThreadStart(self: *Surface, size: rendererpkg.ScreenSize) !void {
    try self.resizeWithIoMode(size, .skip);
}

const ResizeIoMode = enum {
    queue,
    skip,
};

fn resizeWithIoMode(self: *Surface, size: rendererpkg.ScreenSize, io_mode: ResizeIoMode) !void {
    // Save our screen size
    self.size.screen = size;
    self.balancePaddingIfNeeded(&self.size);
    self.syncBenchmarkMemoryGeometry();

    // Recalculate our grid size. Because Ghostty supports fluid resizing,
    // its possible the grid doesn't change at all even if the screen size changes.
    // We have to update the IO thread no matter what because we send
    // pixel-level sizing to the subprocess.
    const grid_size = self.size.grid();
    if (grid_size.columns < 5 and (self.size.padding.left > 0 or self.size.padding.right > 0)) {
        log.warn("WARNING: very small terminal grid detected with padding " ++
            "set. Is your padding reasonable?", .{});
    }
    if (grid_size.rows < 2 and (self.size.padding.top > 0 or self.size.padding.bottom > 0)) {
        log.warn("WARNING: very small terminal grid detected with padding " ++
            "set. Is your padding reasonable?", .{});
    }

    if (io_mode == .queue) {
        self.queueResize();
    }
}

/// Recalculate the balanced padding if needed.
fn balancePaddingIfNeeded(self: *Surface, size: *rendererpkg.Size) void {
    if (self.config.window_padding_balance == .false) return;
    const content_scale = try self.rt_surface.getContentScale();
    const x_dpi = content_scale.x * font.face.default_dpi;
    const y_dpi = content_scale.y * font.face.default_dpi;
    size.balancePadding(self.config.scaledPadding(x_dpi, y_dpi), self.config.window_padding_balance);
}

/// Called to set the preedit state for character input. Preedit is used
/// with dead key states, for example, when typing an accent character.
/// This should be called with null to reset the preedit state.
///
/// The core surface will NOT reset the preedit state on charCallback or
/// keyCallback and we rely completely on the apprt implementation to track
/// the preedit state correctly.
///
/// The preedit input must be UTF-8 encoded.
pub fn preeditCallback(self: *Surface, preedit_: ?[]const u8) !void {
    try self.preeditCaretCallback(preedit_, null, null);
}

/// A clause of a preedit as a codepoint range, `start` up to, not including,
/// `end`.
pub const PreeditTarget = rendererpkg.State.Preedit.Target;

/// `preeditCallback` with the input method's composition caret: `caret` is
/// a codepoint index into `preedit_` (0 is before the first codepoint), or
/// null when the input method reports none. `target` is the clause the
/// input method is converting, as a codepoint range of `preedit_`, or null.
/// Any change, the caret or the target alone included, redraws the preedit.
pub fn preeditCaretCallback(
    self: *Surface,
    preedit_: ?[]const u8,
    caret: ?usize,
    target: ?PreeditTarget,
) !void {
    // log.debug("text preeditCallback value={any}", .{preedit_});

    // Crash metadata in case we crash in here
    crash.sentry.thread_state = self.crashThreadState();
    defer crash.sentry.thread_state = null;

    self.renderer_state.lockDemand();
    defer self.renderer_state.unlockDemand();

    // We clear our selection when ANY OF:
    // 1. We have an existing preedit
    // 2. We have preedit text
    if (self.renderer_state.preedit != null or
        preedit_ != null)
    {
        if (self.config.selection_clear_on_typing and !self.copy_mode_active) {
            self.setSelection(null) catch {};
        }
    }

    // We always clear our prior preedit
    if (self.renderer_state.preedit) |p| {
        self.alloc.free(p.codepoints);
        self.renderer_state.preedit = null;
    }

    // Mark preedit dirty flag
    self.io.terminal.flags.dirty.preedit = true;

    // With no text, or none that takes a cell, we're done. We queue a
    // render in case we cleared a prior preedit (likely).
    if (preedit_) |text| {
        self.renderer_state.preedit = try preeditFromText(self.alloc, text, caret, target);
    }
    try self.queueRender();
}

/// The preedit the renderer draws for UTF-8 `text`, or null when no
/// codepoint in it takes a cell. Codepoints with no width are dropped (I've
/// never seen a preedit text with a zero-width character; in theory it's
/// possible but we can't really handle it right now), so `caret`, a
/// codepoint index into `text`, becomes the number of kept codepoints
/// before it, and so does each end of `target`. A target with no kept
/// codepoint is dropped.
fn preeditFromText(
    alloc: Allocator,
    text: []const u8,
    caret: ?usize,
    target: ?PreeditTarget,
) !?rendererpkg.State.Preedit {
    const view = try std.unicode.Utf8View.init(text);
    var it = view.iterator();

    const Codepoint = rendererpkg.State.Preedit.Codepoint;
    var codepoints: std.ArrayListUnmanaged(Codepoint) = .empty;
    defer codepoints.deinit(alloc);
    // Kept codepoints before the caret and before each end of the target.
    var kept_before_caret: usize = 0;
    var kept_before_start: usize = 0;
    var kept_before_end: usize = 0;
    var source: usize = 0;
    while (it.nextCodepoint()) |cp| : (source += 1) {
        const width: usize = @intCast(unicode.table.get(cp).width);
        if (width <= 0) continue;
        if (caret) |c| {
            if (source < c) kept_before_caret += 1;
        }
        if (target) |t| {
            if (source < t.start) kept_before_start += 1;
            if (source < t.end) kept_before_end += 1;
        }
        try codepoints.append(alloc, .{ .codepoint = cp, .wide = width >= 2 });
    }
    if (codepoints.items.len == 0) return null;

    return .{
        .codepoints = try codepoints.toOwnedSlice(alloc),
        .caret = if (caret != null) kept_before_caret else null,
        .target = if (kept_before_start < kept_before_end)
            .{ .start = kept_before_start, .end = kept_before_end }
        else
            null,
    };
}

test "preedit caret maps onto the codepoints that take a cell" {
    const testing = std.testing;
    const alloc = testing.allocator;

    {
        // U+0301 has no width and is dropped, so a caret after it counts
        // only the codepoints that are drawn.
        const p = (try preeditFromText(alloc, "e\u{0301}x", 2, null)).?;
        defer p.deinit(alloc);
        try testing.expectEqual(@as(usize, 2), p.codepoints.len);
        try testing.expectEqual(@as(?usize, 1), p.caret);
    }
    {
        const p = (try preeditFromText(alloc, "e\u{0301}x", 3, null)).?;
        defer p.deinit(alloc);
        try testing.expectEqual(@as(?usize, 2), p.caret);
    }
    {
        // Past the end clamps to the end.
        const p = (try preeditFromText(alloc, "\u{4E2D}\u{56FD}", 9, null)).?;
        defer p.deinit(alloc);
        try testing.expectEqual(@as(?usize, 2), p.caret);
        try testing.expect(p.codepoints[0].wide);
    }
    {
        const p = (try preeditFromText(alloc, "ab", 0, null)).?;
        defer p.deinit(alloc);
        try testing.expectEqual(@as(?usize, 0), p.caret);
    }
    {
        // No caret stays none.
        const p = (try preeditFromText(alloc, "ab", null, null)).?;
        defer p.deinit(alloc);
        try testing.expectEqual(@as(?usize, null), p.caret);
    }
    try testing.expect((try preeditFromText(alloc, "", 0, null)) == null);
    try testing.expect((try preeditFromText(alloc, "\u{0301}", 1, null)) == null);
}

test "preedit target maps onto the codepoints that take a cell" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const Target = rendererpkg.State.Preedit.Target;

    {
        // Codepoint 1 (U+0301) is dropped, so the target 2..4 of the text
        // is 1..3 of what is drawn.
        const p = (try preeditFromText(alloc, "e\u{0301}xyz", 4, .{ .start = 2, .end = 4 })).?;
        defer p.deinit(alloc);
        try testing.expectEqual(@as(usize, 4), p.codepoints.len);
        try testing.expectEqual(@as(?Target, .{ .start = 1, .end = 3 }), p.target);
        try testing.expectEqual(@as(?usize, 3), p.caret);
    }
    {
        // A target that starts on the dropped codepoint keeps the rest.
        const p = (try preeditFromText(alloc, "e\u{0301}xyz", null, .{ .start = 1, .end = 3 })).?;
        defer p.deinit(alloc);
        try testing.expectEqual(@as(?Target, .{ .start = 1, .end = 2 }), p.target);
    }
    {
        // A target past the end is cut at the end.
        const p = (try preeditFromText(alloc, "\u{304B}\u{306A}\u{6F22}\u{5B57}", null, .{ .start = 2, .end = 9 })).?;
        defer p.deinit(alloc);
        try testing.expectEqual(@as(?Target, .{ .start = 2, .end = 4 }), p.target);
    }
    {
        // Nothing of it is drawn: no target.
        const p = (try preeditFromText(alloc, "e\u{0301}x", null, .{ .start = 1, .end = 2 })).?;
        defer p.deinit(alloc);
        try testing.expectEqual(@as(?Target, null), p.target);
    }
    {
        const p = (try preeditFromText(alloc, "ab", 1, null)).?;
        defer p.deinit(alloc);
        try testing.expectEqual(@as(?Target, null), p.target);
    }
}

fn applyKeyRemaps(
    remaps: *const input.KeyRemapSet,
    event_orig: input.KeyEvent,
) input.KeyEvent {
    var event = event_orig;
    event.mods = remaps.apply(event_orig.mods);
    if (event_orig.binding_mods) |binding_mods| {
        event.binding_mods = remaps.apply(binding_mods);
    }
    // A Win32 input record reports the modifiers a console application
    // reads, so a remap that changed them has to reach its bits too. The
    // physical modifiers with their sides are the binding mods: the encoded
    // mods have an AltGr pair collapsed, which the record keeps.
    if (event.win32) |*record| {
        if (!event.bindingMods().equal(event_orig.bindingMods())) {
            record.setModifiers(event.bindingMods());
        }
    }
    return event;
}

test "key remaps reach the Win32 input record's modifier bits" {
    const testing = std.testing;
    const cs = input.KeyEvent.Win32Record.ControlKeyState;

    var remaps: input.KeyRemapSet = .empty;
    defer remaps.deinit(testing.allocator);
    try remaps.parse(testing.allocator, "left_ctrl=alt");
    remaps.finalize();

    // Ctrl+A with left Ctrl held: the record now says left Alt, and keeps
    // the lock and ENHANCED_KEY bits it had.
    const ctrl_a = applyKeyRemaps(&remaps, .{
        .key = .key_a,
        .mods = .{ .ctrl = true, .sides = .{ .ctrl = .left } },
        .unshifted_codepoint = 'a',
        .win32 = .{
            .vk = 'A',
            .scan_code = 30,
            .control_key_state = cs.left_ctrl | cs.capslock_on | cs.enhanced_key,
            .repeat_count = 1,
        },
    });
    try testing.expect(ctrl_a.mods.alt and !ctrl_a.mods.ctrl);
    try testing.expectEqual(cs.left_alt | cs.capslock_on | cs.enhanced_key, ctrl_a.win32.?.control_key_state);

    // Right Ctrl is not remapped: the record is left exactly as the apprt
    // built it, AltGr's raw LEFT_CTRL|RIGHT_ALT pair included.
    const alt_gr: input.Mods = .{ .ctrl = true, .alt = true, .sides = .{ .ctrl = .left, .alt = .right } };
    const untouched = applyKeyRemaps(&remaps, .{
        .key = .key_q,
        .mods = .{ .ctrl = true, .sides = .{ .ctrl = .right } },
        .win32 = .{ .vk = 'Q', .scan_code = 16, .control_key_state = cs.right_ctrl, .repeat_count = 1 },
    });
    try testing.expectEqual(cs.right_ctrl, untouched.win32.?.control_key_state);
    var alt_gr_remaps: input.KeyRemapSet = .empty;
    defer alt_gr_remaps.deinit(testing.allocator);
    try alt_gr_remaps.parse(testing.allocator, "shift=super");
    alt_gr_remaps.finalize();
    const alt_gr_event = applyKeyRemaps(&alt_gr_remaps, .{
        .key = .key_q,
        .mods = .{},
        .binding_mods = alt_gr,
        .win32 = .{ .vk = 'Q', .scan_code = 16, .control_key_state = cs.left_ctrl | cs.right_alt, .repeat_count = 1 },
    });
    try testing.expectEqual(cs.left_ctrl | cs.right_alt, alt_gr_event.win32.?.control_key_state);
}

test "key remaps apply to binding-only modifiers" {
    const testing = std.testing;

    var remaps: input.KeyRemapSet = .empty;
    defer remaps.deinit(testing.allocator);
    try remaps.parse(testing.allocator, "right_alt=super");
    remaps.finalize();

    const raw_alt_gr: input.Mods = .{
        .ctrl = true,
        .alt = true,
        .sides = .{ .ctrl = .left, .alt = .right },
    };
    const event = applyKeyRemaps(&remaps, .{
        .key = .key_a,
        .mods = .{},
        .binding_mods = raw_alt_gr,
        .unshifted_codepoint = 'a',
    });

    try testing.expect(event.mods.empty());
    try testing.expectEqual(input.Mods{
        .ctrl = true,
        .super = true,
        .sides = .{ .ctrl = .left, .super = .left },
    }, event.bindingMods());
}

/// Returns true if the given key event would trigger a keybinding
/// if it were to be processed. This is useful for determining if
/// a key event should be sent to the terminal or not.
///
/// Note that this function does not check if the binding itself
/// is performable, only if the key event would trigger a binding.
/// If a performable binding is found and the event is not performable,
/// then Ghosty will act as though the binding does not exist.
pub fn keyEventIsBinding(
    self: *Surface,
    event_orig: input.KeyEvent,
) ?input.Binding.Flags {
    // Apply key remappings for consistency with keyCallback
    const event = applyKeyRemaps(&self.config.key_remaps, event_orig);

    switch (event.action) {
        .release => return null,
        .press, .repeat => {},
    }

    // Look up our entry
    const entry: input.Binding.Set.Entry = entry: {
        // If we're in a sequence, check the sequence set
        if (self.keyboard.sequence_set) |set| {
            break :entry set.getEvent(event) orelse return null;
        }

        // Check active key tables (inner-most to outer-most)
        const table_items = self.keyboard.table_stack.items;
        for (0..table_items.len) |i| {
            const rev_i: usize = table_items.len - 1 - i;
            if (table_items[rev_i].set.getEvent(event)) |entry| {
                break :entry entry;
            }
        }

        // Check the root set
        break :entry self.config.keybind.set.getEvent(event) orelse return null;
    };

    // Return flags based on the
    return switch (entry.value_ptr.*) {
        .leader => .{},
        inline .leaf, .leaf_chained => |v| v.flags,
    };
}

/// Called for any key events. This handles keybindings, encoding and
/// sending to the terminal, etc.
pub fn keyCallback(
    self: *Surface,
    event_orig: input.KeyEvent,
) !InputEffect {
    // log.warn("text keyCallback event={}", .{event_orig});

    // Apply key remappings to transform modifiers before any processing.
    // This allows users to remap modifier keys at the app level.
    const event = applyKeyRemaps(&self.config.key_remaps, event_orig);

    // Crash metadata in case we crash in here
    crash.sentry.thread_state = self.crashThreadState();
    defer crash.sentry.thread_state = null;

    // Taken now: a key that closes this surface frees it before
    // keyCallback returns on runtimes that close synchronously (Win32).
    const alloc = self.alloc;

    // Setup our inspector event if we have an inspector.
    var insp_ev: ?inspectorpkg.KeyEvent = if (self.inspector != null) ev: {
        var copy = event;
        copy.utf8 = "";
        if (event.utf8.len > 0) copy.utf8 = try self.alloc.dupe(u8, event.utf8);
        break :ev .{ .event = copy };
    } else null;

    // When we're done processing, we always want to add the event to
    // the inspector.
    defer if (insp_ev) |ev| ev: {
        // We have to check for the inspector again because our keybinding
        // might close it.
        const insp = self.inspector orelse {
            ev.deinit(self.alloc);
            break :ev;
        };

        if (insp.recordKeyEvent(self.alloc, ev)) {
            self.queueRender() catch {};
        } else |err| {
            log.warn("error adding key event to inspector err={}", .{err});
        }
    };

    // Handle keybindings first. We need to handle this on all events
    // (press, repeat, release) because a press may perform a binding but
    // a release should not encode if we consumed the press.
    if (try self.maybeHandleBinding(
        event,
        if (insp_ev) |*ev| ev else null,
    )) |v| {
        // A closing binding has already freed this surface on runtimes that
        // close synchronously (Win32): drop the inspector record instead of
        // letting the defer above read the freed surface.
        if (v == .closed) {
            if (insp_ev) |ev| ev.deinit(alloc);
            insp_ev = null;
        }
        return v;
    }
    // If we allow KAM and KAM is enabled then we do nothing.
    if (self.config.vt_kam_allowed) {
        self.renderer_state.lockDemand();
        defer self.renderer_state.unlockDemand();
        if (self.io.terminal.modes.get(.disable_keyboard)) return .consumed;
    }

    // If this input event has text, then we hide the mouse if configured.
    // We only do this on pressed events to avoid hiding the mouse when we
    // change focus due to a keybinding (i.e. switching tabs).
    if (self.config.mouse_hide_while_typing and
        event.action == .press and
        !self.mouse.hidden and
        event.utf8.len > 0)
    {
        self.hideMouse();
    }

    // If our mouse modifiers change we may need to change our
    // link highlight state. With Num Lock on, a raw comparison took this
    // branch for every key, ahead of its pty write (see `mouseModsChanged`).
    if (mouseModsChanged(self.mouse.mods, event.mods)) mouse_mods: {
        // Update our modifiers, this will update mouse mods too
        self.modsChanged(event.mods);

        // We only refresh links if
        // 1. mouse reporting is off
        // OR
        // 2. mouse reporting is on and we are not reporting shift to the terminal
        if (self.io.terminal.flags.mouse_event == .none or
            (self.mouse.mods.shift and !self.mouseShiftCapture(false)))
        {
            // Refresh our link state
            const pos = self.rt_surface.getCursorPos() catch break :mouse_mods;
            self.renderer_state.lockDemand();
            defer self.renderer_state.unlockDemand();
            self.mouseRefreshLinks(
                pos,
                self.posToViewport(pos.x, pos.y),
                self.mouse.over_link,
            ) catch |err| {
                log.warn("failed to refresh links err={}", .{err});
                break :mouse_mods;
            };
        } else if (self.io.terminal.flags.mouse_event != .none and !self.mouse.mods.shift) {
            // If we have mouse reports on and we don't have shift pressed, we reset state
            _ = try self.rt_app.performAction(
                .{ .surface = self },
                .mouse_shape,
                self.io.terminal.mouse_shape,
            );
            _ = try self.rt_app.performAction(
                .{ .surface = self },
                .mouse_over_link,
                .{ .url = "" },
            );
            // Nothing here changes a frame; `modsChanged` redrew if the
            // new mods do.
        }
    }

    // Process the cursor state logic. This will update the cursor shape if
    // needed, depending on the key state.
    if ((SurfaceMouse{
        .physical_key = event.key,
        .mouse_event = self.io.terminal.flags.mouse_event,
        .mouse_shape = self.io.terminal.mouse_shape,
        .mods = self.mouse.mods,
        .over_link = self.mouse.over_link,
        .hidden = self.mouse.hidden,
    }).keyToMouseShape()) |shape| _ = try self.rt_app.performAction(
        .{ .surface = self },
        .mouse_shape,
        shape,
    );

    // We've processed a key event that produced some data so we want to
    // track the last pressed key.
    self.pressed_key = event: {
        // We need to unset the allocated fields that will become invalid
        var copy = event;
        copy.utf8 = "";

        // If we have a previous pressed key and we're releasing it
        // then we set it to invalid to prevent repeating the release event.
        if (event.action == .release) {
            // if we didn't have a previous event and this is a release
            // event then we just want to set it to null.
            const prev = self.pressed_key orelse break :event null;
            if (prev.key == copy.key) copy.key = .unidentified;
        }

        // If our key is invalid and we have no mods, then we're done!
        // This helps catch the state that we naturally released all keys.
        if (copy.key == .unidentified and copy.mods.empty()) break :event null;

        break :event copy;
    };

    // Encode and send our key. If we didn't encode anything, then we
    // return the effect as ignored.
    if (try self.encodeKey(
        event,
        if (insp_ev) |*ev| ev else null,
    )) |write_req| {
        // If our process is exited and we press a key that results in
        // an encoded value, we close the surface. We want to eventually
        // move this behavior to the apprt probably.
        if (self.child_exited) {
            // Closing can free this surface before `close` returns, so
            // release what this call still owns first, and disarm the
            // inspector record deferred above, which would read it.
            write_req.deinit();
            if (insp_ev) |ev| ev.deinit(alloc);
            insp_ev = null;
            self.close();
            return .closed;
        }

        // Read before `queueIo` takes ownership of the bytes.
        const records = input.key_encode.win32RecordSubmissions(write_req.slice()) != null;
        const bytes_submit = submissionsInBytes(write_req.slice()) > 0;
        self.queueIo(switch (write_req) {
            .small => |v| .{ .write_small = v },
            .stable => |v| .{ .write_stable = v },
            .alloc => |v| .{ .write_alloc = v },
        }, .unlocked);

        if (keySubmitsSeparately(event.action, event.key, bytes_submit, records)) {
            self.markInputSubmitted(.unlocked, 1);
        }
    } else {
        // No valid request means that we didn't encode anything.
        return .ignored;
    }

    // If our event is a key press that isn't a modifier and we generated
    // some data to send to the pty, then we move the viewport down to the
    // bottom. We also clear the selection for any key other then modifiers.
    if (keyWriteIsTyping(event)) {
        self.renderer_state.lockDemand();
        defer self.renderer_state.unlockDemand();
        try self.dropSelectionAndScrollForTyping(event.key == .escape);
    }

    return .consumed;
}

/// Maybe handles a binding for a given event and if so returns the effect.
/// Returns null if the event is not handled in any way and processing should
/// continue.
fn maybeHandleBinding(
    self: *Surface,
    event: input.KeyEvent,
    insp_ev: ?*inspectorpkg.KeyEvent,
) !?InputEffect {
    switch (event.action) {
        // Release events never trigger a binding but we need to check if
        // we consumed the press event so we don't encode the release.
        .release => {
            const identity = KeyPressIdentity.fromEvent(event);
            if (self.keyboard.takeConsumedPress(identity)) {
                // Retain the most recently released key for apprts that emit
                // the same release more than once for one physical press.
                self.keyboard.last_trigger = identity;
                return .consumed;
            }
            if (self.keyboard.last_trigger) |last| {
                if (last.eql(identity)) {
                    // We don't reset the last trigger on release because
                    // an apprt may send multiple release events for a single
                    // press event.
                    return .consumed;
                }
            }

            return null;
        },

        // Carry on processing. A new physical press supersedes the retained
        // duplicate-release fallback for that key. Without this, a later
        // unbound or explicitly forwarded press could lose its real release.
        .press => {
            const identity = KeyPressIdentity.fromEvent(event);
            _ = self.keyboard.takeConsumedPress(identity);
            if (self.keyboard.last_trigger) |last| {
                if (last.eql(identity)) self.keyboard.last_trigger = null;
            }
        },
        .repeat => {},
    }

    // Find an entry in the keybind set that matches our event.
    var pop_once_table = false;
    const entry: input.Binding.Set.Entry = entry: {
        // Handle key sequences first.
        if (self.keyboard.sequence_set) |set| {
            // Get our entry from the set for the given event.
            if (set.getEvent(event)) |v| break :entry v;

            // No entry found. We need to encode everything up to this
            // point and send to the pty since we're in a sequence.

            // We ignore modifiers so that nested sequences such as
            // ctrl+a>ctrl+b>c work.
            if (event.key.modifier()) return null;

            // If we have a catch-all of ignore, then we special case our
            // invalid sequence handling to ignore it.
            if (self.catchAllIsIgnore()) {
                self.endKeySequence(.drop, .retain);
                const identity = KeyPressIdentity.fromEvent(event);
                self.keyboard.last_trigger = identity;
                if (event.action == .press) {
                    try self.keyboard.rememberConsumedPress(self.alloc, identity);
                }
                return .ignored;
            }

            // Encode everything up to this point
            self.endKeySequence(.flush, .retain);

            return null;
        }

        // No currently active sequence, move on to tables. For tables,
        // we search inner-most table to outer-most. The table stack does
        // NOT include the root set.
        const table_items = self.keyboard.table_stack.items;
        if (table_items.len > 0) {
            for (0..table_items.len) |i| {
                const rev_i: usize = table_items.len - 1 - i;
                const table = table_items[rev_i];
                if (table.set.getEvent(event)) |v| {
                    // If this is a one-shot activation AND its the currently
                    // active table, then we deactivate it after this.
                    // Note: we may want to change the semantics here to
                    // remove this table no matter where it is in the stack,
                    // maybe.
                    //
                    // Deactivated below, once the binding's actions are
                    // copied (`dispatchLeaf`), or once a leader key's
                    // sequence is set up (`startLeader`), so a failed copy
                    // or setup leaves the table up.
                    // (A press has already dropped its own consumed-press
                    // entry and retained release above.)
                    pop_once_table = table.once and i == 0;

                    break :entry v;
                }
            }
        }

        // No table, use our default set
        break :entry self.config.keybind.set.getEvent(event) orelse
            return null;
    };

    // Determine if this entry has an action or if its a leader key.
    const leaf: input.Binding.Set.GenericLeaf = switch (entry.value_ptr.*) {
        .leader => |set| {
            // Set up the sequence, then deactivate a one-shot table
            // (`startLeader`), so a failed setup leaves the table up.
            try startLeader(self, LeaderSequence{
                .set = set,
                .event = event,
                .insp_ev = insp_ev,
            }, pop_once_table);

            // Start or continue our key sequence
            _ = self.rt_app.performAction(
                .{ .surface = self },
                .key_sequence,
                .{ .trigger = entry.key_ptr.* },
            ) catch |err| {
                log.warn(
                    "failed to notify app of key sequence err={}",
                    .{err},
                );
            };

            return .consumed;
        },

        inline .leaf, .leaf_chained => |leaf| leaf.generic(),
    };

    // Setup and perform our actions (`dispatchLeaf`). They run from a
    // copy in this arena, not from the binding storage, which an action
    // can free while the chain still runs. The arena outlives `self`
    // safely: it holds only the allocator, which belongs to the app.
    var actions_arena: std.heap.ArenaAllocator = .init(self.alloc);
    defer actions_arena.deinit();
    const dispatch = switch (try dispatchLeaf(
        self,
        actions_arena.allocator(),
        leaf,
        pop_once_table,
    )) {
        // A closing action ran, so our "self" pointer is not safe to
        // use anymore and we need to just exit immediately.
        .closed => {
            log.debug("key binding is a closing binding, halting key event processing", .{});
            return .closed;
        },
        .done => |done| done,
    };
    // The actions that ran: the chain ends at an action that closed the
    // surface or left it, or after an undo or redo that detached it
    // (`mayDetachCaller`), so the ones after it count for nothing below.
    const actions = dispatch.reached;

    switch (dispatch.outcome) {
        // If our action was "ignore" then we return the special input
        // effect of "ignored".
        .ignored => {
            // If we're in a sequence, clear it.
            self.endKeySequence(.drop, .retain);

            // Swallow the matching release too. Without this the press is
            // dropped but `last_trigger` stays null, so the release falls
            // through to normal encoding and a client using the Kitty
            // protocol with `report_events` sees a release for a key it
            // never saw pressed. That breaks copy mode's isolation
            // contract, where `catch_all = ignore` is the whole mechanism.
            const identity = KeyPressIdentity.fromEvent(event);
            self.keyboard.last_trigger = identity;
            if (event.action == .press) {
                try self.keyboard.rememberConsumedPress(self.alloc, identity);
            }

            return .ignored;
        },

        // If we have the performable flag and the action was not performed,
        // then we act as though a binding didn't exist.
        .unbound => {
            // If we're in a sequence, we treat this as if we pressed a key
            // that doesn't exist in the sequence. Reset our sequence and flush
            // any queued events.
            self.endKeySequence(.flush, .retain);

            return null;
        },

        // If we consume this event, then we are done. If we don't consume
        // it, we processed the action but we still want to process our
        // encodings, too.
        .consumed => {
            // If we had queued events, we deinit them since we consumed
            self.endKeySequence(.drop, .retain);

            // Store our last trigger so we don't encode the release event
            const identity = KeyPressIdentity.fromEvent(event);
            self.keyboard.last_trigger = identity;
            if (event.action == .press) {
                try self.keyboard.rememberConsumedPress(self.alloc, identity);
            }

            if (insp_ev) |ev| {
                // Only the names: the actions' payloads are in this call's
                // arena, which goes on return.
                ev.binding = bindingTags(self.alloc, actions) catch |err| binding: {
                    log.warn(
                        "error allocating binding action for inspector err={}",
                        .{err},
                    );
                    break :binding &.{};
                };
            }
            return .consumed;
        },

        // If we didn't perform OR we didn't consume, then we want to
        // encode any queued events for a sequence.
        .encode => {
            self.endKeySequence(.flush, .retain);

            return null;
        },
    }
}

fn copyModeStartPin(
    cursor: terminal.Pin,
    viewport_tl: terminal.Pin,
    viewport_br: terminal.Pin,
) terminal.Pin {
    return if (cursor.isBetween(viewport_tl, viewport_br)) cursor else viewport_br;
}

test "copy mode starts at a visible cursor or the viewport edge" {
    const testing = std.testing;
    var screen = try terminal.Screen.init(testing.io, testing.allocator, .{
        .cols = 8,
        .rows = 4,
        .max_scrollback_bytes = 0,
    });
    defer screen.deinit();
    try screen.testWriteString("one\ntwo\nthree");

    const before = screen.pages.pin(.{ .screen = .{ .x = 0, .y = 0 } }).?;
    const viewport_tl = screen.pages.pin(.{ .screen = .{ .x = 0, .y = 1 } }).?;
    const viewport_br = screen.pages.pin(.{ .screen = .{ .x = 4, .y = 2 } }).?;
    const visible = screen.pages.pin(.{ .screen = .{ .x = 2, .y = 1 } }).?;

    try testing.expectEqual(
        visible,
        copyModeStartPin(visible, viewport_tl, viewport_br),
    );
    try testing.expectEqual(
        viewport_br,
        copyModeStartPin(before, viewport_tl, viewport_br),
    );
}

/// The innermost table after a push or pop. UI notifications for a pop do
/// not carry the name of the table which remains active.
pub fn activeKeyTableName(self: *const Surface) ?[]const u8 {
    return keyTableNameForStack(&self.config.keybind, self.keyboard.table_stack.items);
}

fn keyTableNameForStack(keybinds: *const configpkg.Keybinds, stack: []const KeyTableEntry) ?[]const u8 {
    if (stack.len == 0) return null;
    const active = stack[stack.len - 1].set;
    var it = keybinds.tables.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr == active) return entry.key_ptr.*;
    }
    return null;
}

test "chrome input mode table name follows nested pushes and pops" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var keybinds: configpkg.Keybinds = .{};
    try keybinds.parseCLI(arena.allocator(), "outer/a=ignore");
    try keybinds.parseCLI(arena.allocator(), "inner/b=ignore");
    const stack = [_]KeyTableEntry{
        .{ .set = keybinds.tables.getPtr("outer").?, .once = false },
        .{ .set = keybinds.tables.getPtr("inner").?, .once = false },
    };
    try std.testing.expectEqualStrings("inner", keyTableNameForStack(&keybinds, &stack).?);
    try std.testing.expectEqualStrings("outer", keyTableNameForStack(&keybinds, stack[0..1]).?);
    try std.testing.expectEqual(@as(?[]const u8, null), keyTableNameForStack(&keybinds, stack[0..0]));
}

fn copyModeTableIsActive(self: *const Surface) bool {
    if (!self.copy_mode_active) return false;
    const table = self.config.keybind.tables.getPtr(copy_mode_table_name) orelse return false;
    const stack = self.keyboard.table_stack.items;
    return stack.len > 0 and stack[stack.len - 1].set == table;
}

fn copyModeStackContains(
    stack: []const KeyTableEntry,
    table: *const input.Binding.Set,
) bool {
    for (stack) |entry| {
        if (entry.set == table) return true;
    }
    return false;
}

/// How many tables must be popped to remove every copy-mode entry from the
/// stack, or 0 if it is not on the stack at all.
///
/// Copy mode is not necessarily innermost: users can activate further tables
/// from within it (`keybind = copy_mode/t=activate_key_table:foo`), which
/// buries it. Popping only once in that case removes the wrong table and
/// strands copy_mode.
///
/// The search runs outward-in, from the outermost stack entry, so a stack that
/// contains copy_mode more than once (reachable through a custom
/// `activate_key_table:copy_mode` binding) is unwound completely.
/// `copy_mode_active` is a single flag, so exactly one copy mode exists no
/// matter how many times the table was pushed; leaving a second copy of it
/// behind with the flag cleared is the wedge this count exists to prevent.
fn copyModePopCount(
    stack: []const KeyTableEntry,
    table: *const input.Binding.Set,
) usize {
    for (stack, 0..) |entry, i| {
        if (entry.set == table) return stack.len - i;
    }
    return 0;
}

test "copy mode pops every table down to and including copy_mode" {
    const testing = std.testing;
    // Distinct array slots: identical comptime-const empty structs can share
    // a single address, which would make every pointer comparison match.
    var sets: [3]input.Binding.Set = .{ .{}, .{}, .{} };
    const copy_mode = &sets[0];
    const other = &sets[1];
    const inner = &sets[2];

    // Not on the stack at all.
    try testing.expectEqual(@as(usize, 0), copyModePopCount(&.{}, copy_mode));
    try testing.expectEqual(
        @as(usize, 0),
        copyModePopCount(&.{.{ .set = other, .once = false }}, copy_mode),
    );

    // Innermost: a single pop, the ordinary case.
    try testing.expectEqual(
        @as(usize, 1),
        copyModePopCount(&.{.{ .set = copy_mode, .once = false }}, copy_mode),
    );

    // Buried by a user-activated table. Popping once here would strand
    // copy_mode, whose catch_all=ignore then swallows every key.
    try testing.expectEqual(
        @as(usize, 2),
        copyModePopCount(&.{
            .{ .set = copy_mode, .once = false },
            .{ .set = inner, .once = false },
        }, copy_mode),
    );
    // A table activated BEFORE copy mode is left alone: only copy_mode and
    // what was stacked on top of it come off.
    try testing.expectEqual(
        @as(usize, 2),
        copyModePopCount(&.{
            .{ .set = other, .once = false },
            .{ .set = copy_mode, .once = false },
            .{ .set = inner, .once = true },
        }, copy_mode),
    );

    // Copy mode pushed twice (a custom `activate_key_table:copy_mode` inside
    // a table reached from copy mode). Stopping at the innermost occurrence
    // would leave the outer one on the stack with `copy_mode_active` cleared,
    // and its catch_all would then eat every key once the tables above it
    // were popped. Unwind all of it.
    try testing.expectEqual(
        @as(usize, 4),
        copyModePopCount(&.{
            .{ .set = copy_mode, .once = false },
            .{ .set = other, .once = false },
            .{ .set = copy_mode, .once = false },
            .{ .set = inner, .once = false },
        }, copy_mode),
    );

    // A table activated before copy mode still survives a duplicated entry.
    try testing.expectEqual(
        @as(usize, 3),
        copyModePopCount(&.{
            .{ .set = other, .once = false },
            .{ .set = copy_mode, .once = false },
            .{ .set = inner, .once = false },
            .{ .set = copy_mode, .once = false },
        }, copy_mode),
    );
}

test "copy mode remains active while a duplicate table is still stacked" {
    var sets: [2]input.Binding.Set = .{ .{}, .{} };
    const copy_mode = &sets[0];
    const other = &sets[1];
    try std.testing.expect(copyModeStackContains(&.{
        .{ .set = copy_mode, .once = false },
        .{ .set = other, .once = false },
        .{ .set = copy_mode, .once = true },
    }, copy_mode));
    try std.testing.expect(!copyModeStackContains(&.{
        .{ .set = other, .once = false },
    }, copy_mode));
}

fn finishCopyMode(self: *Surface) !void {
    if (!self.copy_mode_active) return;
    self.copy_mode_active = false;
    self.renderer_state.mutex.lockUncancelable();
    const screens = &self.io.terminal.screens;
    if (self.copy_mode_screen) |key| {
        if (screens.get(key)) |screen| screen.clearSelection();
    } else {
        screens.active.clearSelection();
    }
    self.copy_mode_screen = null;
    self.renderer_state.mutex.unlock();
    try self.queueRender();
}

/// Ensure copy mode owns a selection on the currently active terminal screen.
/// The terminal can switch primary/alternate screens in response to PTY output
/// without involving the Surface key-table lifecycle.
///
/// The caller must hold `renderer_state.mutex`.
fn ensureCopyModeSelectionLocked(self: *Surface) !bool {
    if (!self.copy_mode_active) return false;

    const screens = &self.io.terminal.screens;
    const screen = screens.active;
    if (self.copy_mode_screen == screens.active_key and screen.selection != null) {
        return true;
    }

    if (self.copy_mode_screen) |key| {
        if (screens.get(key)) |previous| previous.clearSelection();
    }
    const viewport_tl = screen.pages.getTopLeft(.viewport);
    const viewport_br = screen.pages.getBottomRight(.viewport) orelse return false;
    const initial = copyModeStartPin(screen.cursor.page_pin.*, viewport_tl, viewport_br);
    try screen.select(terminal.Selection.init(initial, initial, false));
    self.copy_mode_screen = screens.active_key;
    return true;
}

fn startCopyMode(self: *Surface) anyerror!bool {
    if (self.copy_mode_active) return false;
    if (self.config.keybind.tables.getPtr(copy_mode_table_name) == null) return false;

    self.renderer_state.mutex.lockUncancelable();
    const screens = &self.io.terminal.screens;
    const copy_screen_key = screens.active_key;
    const screen: *terminal.Screen = screens.active;
    const viewport_tl = screen.pages.getTopLeft(.viewport);
    const viewport_br = screen.pages.getBottomRight(.viewport) orelse {
        self.renderer_state.mutex.unlock();
        return false;
    };
    const initial = copyModeStartPin(screen.cursor.page_pin.*, viewport_tl, viewport_br);
    screen.select(terminal.Selection.init(initial, initial, false)) catch |err| {
        self.renderer_state.mutex.unlock();
        return err;
    };
    self.copy_mode_screen = copy_screen_key;
    self.renderer_state.mutex.unlock();
    errdefer {
        self.renderer_state.mutex.lockUncancelable();
        if (self.io.terminal.screens.get(copy_screen_key)) |copy_screen| {
            copy_screen.clearSelection();
        }
        self.copy_mode_screen = null;
        self.renderer_state.mutex.unlock();
        self.queueRender() catch {};
    }
    try self.queueRender();

    self.copy_mode_active = true;
    const activated = self.performBindingAction(.{
        .activate_key_table = copy_mode_table_name,
    }) catch |err| {
        self.finishCopyMode() catch {};
        return err;
    };
    if (!activated) {
        try self.finishCopyMode();
        return false;
    }
    return true;
}

fn toggleCopyMode(self: *Surface) anyerror!bool {
    if (!self.copy_mode_active) return try self.startCopyMode();

    // Pop every table down to and including the outermost copy_mode, not just
    // one. A user can activate another table from inside copy mode, which
    // buries copy_mode; popping once would remove only the inner table and
    // strand copy_mode on the stack with `copy_mode_active` cleared. Its
    // `catch_all = ignore` then swallows every key — including the binding
    // that would exit — while `startCopyMode` refuses because the stack is
    // non-empty, wedging the keyboard until a config reload.
    var pops: usize = if (self.config.keybind.tables.getPtr(copy_mode_table_name)) |table|
        copyModePopCount(self.keyboard.table_stack.items, table)
    else
        0;

    // The unwind must finish even if one step fails. `deactivate_key_table`
    // pops the table and only then runs `finishCopyMode`, whose `queueRender`
    // can fail; propagating there would abort the loop with tables still
    // stacked, recreating the exact wedge this unwind exists to prevent. Hold
    // the first error and report it once the stack is clean.
    var unwind_err: ?anyerror = null;
    while (pops > 0) : (pops -= 1) {
        const popped = self.performBindingAction(.deactivate_key_table) catch |err| {
            if (unwind_err == null) unwind_err = err;
            continue;
        };
        if (!popped) break;
    }

    // `deactivate_key_table` clears copy mode from its own branch when it pops
    // the copy-mode table. This covers the case where the table was already
    // gone from the stack (e.g. cleared out from under us).
    if (self.copy_mode_active) {
        self.finishCopyMode() catch |err| {
            if (unwind_err == null) unwind_err = err;
        };
    }

    if (unwind_err) |err| return err;
    return true;
}

fn deactivateAllKeyTables(self: *Surface) !bool {
    switch (self.keyboard.table_stack.items.len) {
        // No key table active. This does nothing.
        0 => return false,

        // Clear the entire table stack.
        else => self.keyboard.table_stack.clearAndFree(self.alloc),
    }

    if (self.copy_mode_active) try self.finishCopyMode();

    // Notify the UI.
    _ = self.rt_app.performAction(
        .{ .surface = self },
        .key_table,
        .deactivate_all,
    ) catch |err| {
        log.warn(
            "failed to notify app of key table err={}",
            .{err},
        );
    };

    return true;
}

/// This checks if the current keybinding sets have a catch_all binding
/// with `ignore`. This is used to determine some special input cases.
fn catchAllIsIgnore(self: *Surface) bool {
    // Get our catch all
    const entry: input.Binding.Set.Entry = entry: {
        const trigger: input.Binding.Trigger = .{ .key = .catch_all };

        const table_items = self.keyboard.table_stack.items;
        for (0..table_items.len) |i| {
            const rev_i: usize = table_items.len - 1 - i;
            const entry = table_items[rev_i].set.get(trigger) orelse continue;
            break :entry entry;
        }

        break :entry self.config.keybind.set.get(trigger) orelse
            return false;
    };

    // We have a catch-all entry, see if its an ignore
    return switch (entry.value_ptr.*) {
        .leader => false,
        .leaf => |leaf| leaf.action == .ignore,
        .leaf_chained => |leaf| chained: for (leaf.actions.items) |action| {
            if (action == .ignore) break :chained true;
        } else false,
    };
}

const KeySequenceQueued = enum { flush, drop };
const KeySequenceMemory = enum { retain, free };

/// End a key sequence. Safe to call if no key sequence is active.
///
/// Action and mem determine the behavior of the queued inputs up to this
/// point.
fn endKeySequence(
    self: *Surface,
    action: KeySequenceQueued,
    mem: KeySequenceMemory,
) void {
    // Notify apprt key sequence ended
    _ = self.rt_app.performAction(
        .{ .surface = self },
        .key_sequence,
        .end,
    ) catch |err| {
        log.warn(
            "failed to notify app of key sequence end err={}",
            .{err},
        );
    };

    // No matter what we clear our current sequence set. This restores
    // the set we look at to the root set.
    self.keyboard.sequence_set = null;

    // If we have no queued data, there is nothing else to do.
    if (self.keyboard.sequence_queued.items.len == 0) return;

    // Run the proper action first
    switch (action) {
        .flush => for (self.keyboard.sequence_queued.items) |write_req| {
            self.queueIo(switch (write_req) {
                .small => |v| .{ .write_small = v },
                .stable => |v| .{ .write_stable = v },
                .alloc => |v| .{ .write_alloc = v },
            }, .unlocked);
        },

        .drop => for (self.keyboard.sequence_queued.items) |req| req.deinit(),
    }

    // Memory handling of the sequence after the action
    switch (mem) {
        .free => self.keyboard.sequence_queued.clearAndFree(self.alloc),
        .retain => self.keyboard.sequence_queued.clearRetainingCapacity(),
    }
}

/// Encodes the key event into a write request. The write request will
/// always copy or allocate so the caller can safely free the event.
fn encodeKey(
    self: *Surface,
    event: input.KeyEvent,
    insp_ev: ?*inspectorpkg.KeyEvent,
) !?termio.Message.WriteReq {
    const write_req: termio.Message.WriteReq = req: {
        // Build our encoding options, which requires the lock.
        const encoding_opts = self.encodeKeyOpts();

        // Try to write the input into a small array. This fits almost
        // every scenario. Larger situations can happen due to long
        // pre-edits.
        var data: termio.Message.WriteReq.Small.Array = undefined;
        var writer: std.Io.Writer = .fixed(&data);
        if (input.key_encode.encode(
            &writer,
            event,
            encoding_opts,
        )) {
            const written = writer.buffered();

            // Special-case: we did nothing.
            if (written.len == 0) return null;

            break :req .{ .small = .{
                .data = data,
                .len = @intCast(written.len),
            } };
        } else |err| switch (err) {
            // Means we need to allocate
            error.WriteFailed => {},
        }

        // We need to allocate. We allocate double the UTF-8 length
        // or double the small array size, whichever is larger. That's
        // a heuristic that should work. The only scenario I know while
        // typing this where we don't have enough space is a long preedit,
        // and in that case the size we need is exactly the UTF-8 length,
        // so the double is being safe.
        var alloc_writer: std.Io.Writer.Allocating = try .initCapacity(
            self.alloc,
            @max(event.utf8.len * 2, data.len * 2),
        );
        defer alloc_writer.deinit();

        try input.key_encode.encode(
            &alloc_writer.writer,
            event,
            encoding_opts,
        );
        break :req .{ .alloc = .{
            .alloc = self.alloc,
            .data = try alloc_writer.toOwnedSlice(),
        } };
    };

    // Copy the encoded data into the inspector event if we have one.
    // We do this before the mailbox because the IO thread could
    // release the memory before we get a chance to copy it.
    if (insp_ev) |ev| pty: {
        const slice = write_req.slice();
        const copy = self.alloc.alloc(u8, slice.len) catch |err| {
            log.warn("error allocating pty data for inspector err={}", .{err});
            break :pty;
        };
        errdefer self.alloc.free(copy);
        @memcpy(copy, slice);
        ev.pty = copy;
    }

    return write_req;
}

fn encodeKeyOpts(self: *Surface) input.key_encode.Options {
    self.renderer_state.lockDemand();
    defer self.renderer_state.unlockDemand();
    const t = &self.io.terminal;
    var opts: input.key_encode.Options = .fromTerminal(t);
    opts.windows_legacy = builtin.os.tag == .windows;
    return opts;
}

/// Sends text as-is to the terminal without triggering any keyboard
/// protocol. This will treat the input text as if it was pasted
/// from the clipboard so the same logic will be applied. Namely,
/// if bracketed mode is on this will do a bracketed paste. Otherwise,
/// this will filter newlines to '\r'.
pub fn textCallback(self: *Surface, text: []const u8) !void {
    // Crash metadata in case we crash in here
    crash.sentry.thread_state = self.crashThreadState();
    defer crash.sentry.thread_state = null;

    try self.completeClipboardPaste(text, true);
}

/// Callback for when the surface is fully visible or not, regardless
/// of focus state. This is used to pause rendering when the surface
/// is not visible, and also re-render when it becomes visible again.
pub fn occlusionCallback(self: *Surface, visible: bool) !void {
    // Crash metadata in case we crash in here
    crash.sentry.thread_state = self.crashThreadState();
    defer crash.sentry.thread_state = null;

    if (self.visible == visible) return;
    self.visible = visible;

    // Update the terminal state for synchronous queries, then notify the IO
    // thread so it can emit a mode 2033 report when enabled (termio gates
    // the mode, which cannot be set while 2033 is unavailable:
    // `termio.StreamHandler.report_visibility_available`).
    self.renderer_state.mutex.lockUncancelable();
    const report = termio.Termio.occlusionReport(&self.io.terminal, visible);
    self.renderer_state.mutex.unlock();
    if (report) |message| self.queueIo(message, .unlocked);

    self.renderer_thread.send(.{
        .visible = visible,
    });

    if (self.search) |*s| {
        s.state.send(.{ .visible = visible });
    }

    try self.queueRender();
}

/// Host visibility, independent of the active tab or renderer occlusion.
pub fn ptyVisibilityCallback(self: *Surface, visible: bool) void {
    self.queueIo(.{ .pty_visibility = visible }, .unlocked);
}

/// The surface's tab moved to another top-level window, `owner`.
pub fn ptyOwnerCallback(self: *Surface, owner: *anyopaque) void {
    self.queueIo(.{ .pty_owner = @intFromPtr(owner) }, .unlocked);
}

pub fn focusCallback(self: *Surface, focused: bool) !void {
    // Crash metadata in case we crash in here
    crash.sentry.thread_state = self.crashThreadState();
    defer crash.sentry.thread_state = null;

    // Always update the app focused surface, otherwise we miss
    // the first surface created.
    if (focused) self.app.focusSurface(self);

    // If our focus state is unchanged we do nothing else.
    if (self.focused == focused) return;
    self.focused = focused;
    if (comptime @hasDecl(apprt.Surface, "noteBenchmarkFocusChange")) {
        self.rt_surface.noteBenchmarkFocusChange(focused);
    }

    // Notify our render thread of the new state
    self.renderer_thread.send(.{
        .focus = focused,
    });

    if (self.search) |*s| {
        s.state.send(.{ .focus = focused });
    }

    if (!focused) unfocused: {
        // If we lost focus and we have a keypress, then we want to send a key
        // release event for it. Depending on the apprt, this CAN result in
        // duplicate key release events, but that is better than not sending
        // a key release event at all.
        var pressed_key = self.pressed_key orelse break :unfocused;
        self.pressed_key = null;

        // All our actions will be releases
        pressed_key.action = .release;

        // No Win32 input record for these synthesized releases: a console
        // host never sees the key up of a key whose release went to another
        // window, and the press's record (its characters, its repeat count)
        // would be wrong for one. A protocol that reports releases still
        // gets them below.
        pressed_key.win32 = null;

        // Release the full key first
        if (pressed_key.key != .unidentified) {
            const effect = self.keyCallback(pressed_key) catch |err| err: {
                log.warn("error releasing key on focus loss err={}", .{err});
                break :err .ignored;
            };
            if (effect == .closed) {
                log.warn("key release on focus loss closed the surface", .{});
                return;
            }
        }

        // Release any modifiers if set
        if (pressed_key.mods.empty()) break :unfocused;

        // This is kind of nasty comptime meta programming but all we're doing
        // here is going through all the modifiers and if they're set, releasing
        // both the left and right sides of the modifier. This may not match
        // the exact input event but it ensures a full reset.
        const keys = &.{ "shift", "ctrl", "alt", "super" };
        const original_key = pressed_key.key;
        inline for (keys) |key| {
            if (@field(pressed_key.mods, key)) {
                @field(pressed_key.mods, key) = false;
                inline for (&.{ "right", "left" }) |side| {
                    const keyname = comptime keyname: {
                        break :keyname if (std.mem.eql(u8, key, "ctrl"))
                            "control"
                        else if (std.mem.eql(u8, key, "super"))
                            "meta"
                        else
                            key;
                    };
                    pressed_key.key = @field(input.Key, keyname ++ "_" ++ side);
                    if (pressed_key.key != original_key) {
                        const effect = self.keyCallback(pressed_key) catch |err| err: {
                            log.warn("error releasing key on focus loss err={}", .{err});
                            break :err .ignored;
                        };
                        if (effect == .closed) {
                            log.warn("modifier release on focus loss closed the surface", .{});
                            return;
                        }
                    }
                }
            }
        }
    }

    // Schedule render which also drains our mailbox
    try self.queueRender();

    // Whenever our focus changes we unhide the mouse. The mouse will be
    // hidden again if the user starts typing. This helps alleviate some
    // buggy behavior upstream in macOS with the mouse never becoming visible
    // again when tabbing between programs (see #2525).
    self.showMouse();

    // Update the focus state and notify the terminal
    {
        self.renderer_state.mutex.lockUncancelable();
        self.io.terminal.flags.focused = focused;
        self.renderer_state.mutex.unlock();
        self.queueIo(.{ .focused = focused }, .unlocked);
    }
}

pub fn refreshCallback(self: *Surface) !void {
    // Crash metadata in case we crash in here
    crash.sentry.thread_state = self.crashThreadState();
    defer crash.sentry.thread_state = null;

    // The point of this callback is to schedule a render, so do that.
    try self.queueRender();
}

// The amount to scroll. This structure is always normalized so that
// negative is down, left and positive is up, right. Note that INTERNALLY,
// vertical scroll on our terminal uses positive for down (right is not
// supported by our screen since scrollback is only vertical).
const ScrollAmount = struct {
    delta: isize = 0,

    pub fn direction(self: ScrollAmount) enum { down_left, up_right } {
        return if (self.delta < 0) .down_left else .up_right;
    }

    pub fn magnitude(self: ScrollAmount) usize {
        return @abs(self.delta);
    }
};

const AccumulatedScroll = struct {
    delta: isize = 0,
    pending: f64 = 0,
};

fn accumulateScroll(pending: f64, offset: f64, cell_size: f64) AccumulatedScroll {
    const total = pending + offset;
    if (@abs(total) < cell_size) return .{ .pending = total };

    const amount = total / cell_size;
    const delta: isize = @intFromFloat(@trunc(amount));
    assert(@abs(delta) >= 1);

    return .{
        .delta = delta,
        .pending = total -
            (@as(f64, @floatFromInt(delta)) * cell_size),
    };
}

test "surface accumulated scroll retains fractional cell remainder" {
    const first = accumulateScroll(0, 10, 16);
    try std.testing.expectEqual(@as(isize, 0), first.delta);
    try std.testing.expectApproxEqAbs(10.0, first.pending, 0.0001);

    const second = accumulateScroll(first.pending, 10, 16);
    try std.testing.expectEqual(@as(isize, 1), second.delta);
    try std.testing.expectApproxEqAbs(4.0, second.pending, 0.0001);

    const negative = accumulateScroll(-10, -10, 16);
    try std.testing.expectEqual(@as(isize, -1), negative.delta);
    try std.testing.expectApproxEqAbs(-4.0, negative.pending, 0.0001);

    const reversed = accumulateScroll(10, -20, 16);
    try std.testing.expectEqual(@as(isize, 0), reversed.delta);
    try std.testing.expectApproxEqAbs(-10.0, reversed.pending, 0.0001);

    const multi_row = accumulateScroll(0, 37, 16);
    try std.testing.expectEqual(@as(isize, 2), multi_row.delta);
    try std.testing.expectApproxEqAbs(5.0, multi_row.pending, 0.0001);
}

/// Mouse scroll event. Negative is down, left. Positive is up, right.
///
/// Platform runtimes must normalize wheel polarity before calling into the
/// shared surface layer. At this layer, negative is always down/left and
/// positive is always up/right.
pub fn scrollCallback(
    self: *Surface,
    xoff: f64,
    yoff: f64,
    scroll_mods: input.ScrollMods,
) !void {
    // log.info("SCROLL: xoff={} yoff={} mods={}", .{ xoff, yoff, scroll_mods });

    // Crash metadata in case we crash in here
    crash.sentry.thread_state = self.crashThreadState();
    defer crash.sentry.thread_state = null;

    // Always show the mouse again if it is hidden
    if (self.mouse.hidden) self.showMouse();

    const discrete_multiplier_scale = self.config.mouse_scroll_multiplier.discrete / 3.0;

    const y: ScrollAmount = if (yoff == 0) .{} else y: {
        // We use cell_size to determine if we have accumulated enough to trigger a scroll
        const cell_size: f64 = @floatFromInt(self.size.cell.height);

        // If we have precision scroll, yoff is the number of pixels to scroll. In non-precision
        // scroll, yoff is the number of wheel ticks. Some mice are capable of reporting fractional
        // wheel ticks, which don't necessarily get reported as precision scrolls. We normalize all
        // scroll events to pixels by multiplying the wheel tick value and the cell size. This means
        // that a wheel tick of 1 results in single scroll event.
        const yoff_adjusted: f64 = if (scroll_mods.pixel_delta)
            yoff * (if (scroll_mods.precision)
                self.config.mouse_scroll_multiplier.precision
            else
                discrete_multiplier_scale)
        else if (scroll_mods.precision)
            yoff * self.config.mouse_scroll_multiplier.precision
        else yoff_adjusted: {
            // Round out the yoff to an absolute minimum of 1 so that very
            // small discrete wheel reports still produce a single-row scroll.
            const yoff_max: f64 = if (yoff > 0)
                @max(yoff, 1)
            else
                @min(yoff, -1);

            break :yoff_adjusted yoff_max * cell_size * self.config.mouse_scroll_multiplier.discrete;
        };

        const accumulated = accumulateScroll(
            self.mouse.pending_scroll_y,
            yoff_adjusted,
            cell_size,
        );
        self.mouse.pending_scroll_y = accumulated.pending;
        break :y .{ .delta = accumulated.delta };
    };

    // For detailed comments see the y calculation above.
    const x: ScrollAmount = if (xoff == 0) .{} else x: {
        if (!scroll_mods.precision and !scroll_mods.pixel_delta) {
            const x_delta_isize: isize = @intFromFloat(@round(xoff));
            break :x .{ .delta = x_delta_isize };
        }

        const cell_size: f64 = @floatFromInt(self.size.cell.width);
        const xoff_adjusted: f64 = if (scroll_mods.pixel_delta)
            xoff * (if (scroll_mods.precision)
                self.config.mouse_scroll_multiplier.precision
            else
                discrete_multiplier_scale)
        else
            xoff;
        const accumulated = accumulateScroll(
            self.mouse.pending_scroll_x,
            xoff_adjusted,
            cell_size,
        );
        self.mouse.pending_scroll_x = accumulated.pending;
        break :x .{ .delta = accumulated.delta };
    };

    // High-resolution wheel devices can emit many sub-cell deltas while
    // we accumulate pending scroll. If the viewport didn't actually move,
    // there is nothing to redraw yet.
    if (y.delta == 0 and x.delta == 0) return;

    // log.info("SCROLL: delta_y={} delta_x={}", .{ y.delta, x.delta });

    {
        self.renderer_state.mutex.lockUncancelable();
        defer self.renderer_state.mutex.unlock();

        // If we have an active mouse reporting mode, clear the selection.
        // The selection can occur if the user uses the shift mod key to
        // override mouse grabbing from the window.
        if (self.isMouseReporting()) {
            try self.clearSelectionForChildInput();
        }

        // If we're in alternate screen with alternate scroll enabled, then
        // we convert to cursor keys. This only happens if we're:
        // (1) alt screen (2) no explicit mouse reporting and (3) alt
        // scroll mode enabled.
        if (self.io.terminal.screens.active_key == .alternate and
            self.io.terminal.flags.mouse_event == .none and
            self.io.terminal.modes.get(.mouse_alternate_scroll))
        {
            if (y.delta != 0) {
                // When we send mouse events as cursor keys we always
                // clear the selection.
                try self.clearSelectionForChildInput();

                const seq = if (self.io.terminal.modes.get(.cursor_keys)) seq: {
                    // cursor key: application mode
                    break :seq switch (y.direction()) {
                        .up_right => "\x1bOA",
                        .down_left => "\x1bOB",
                    };
                } else seq: {
                    // cursor key: normal mode
                    break :seq switch (y.direction()) {
                        .up_right => "\x1b[A",
                        .down_left => "\x1b[B",
                    };
                };
                for (0..y.magnitude()) |_| {
                    self.queueIo(.{ .write_stable = seq }, .locked);
                }
            }

            return;
        }

        // We have mouse events, are not in an alternate scroll buffer,
        // or have alternate scroll disabled. In this case, we just run
        // the normal logic.

        // If we're scrolling up or down, then send a mouse event.
        if (self.isMouseReporting()) {
            for (0..@abs(y.delta)) |_| {
                const pos = try self.rt_surface.getCursorPos();
                self.mouseReport(switch (y.direction()) {
                    .up_right => .four,
                    .down_left => .five,
                }, .press, self.mouse.mods, pos);
            }

            for (0..@abs(x.delta)) |_| {
                const pos = try self.rt_surface.getCursorPos();
                self.mouseReport(switch (x.direction()) {
                    .up_right => .six,
                    .down_left => .seven,
                }, .press, self.mouse.mods, pos);
            }

            // If mouse reporting is on, we do not want to scroll the
            // viewport.
            return;
        }

        if (y.delta != 0) {
            // Modify our viewport, this requires a lock since it affects
            // rendering. We have to switch signs here because our delta
            // is negative down but our viewport is positive down.
            self.io.terminal.scrollViewport(.{ .delta = y.delta * -1 });
        }
    }

    try self.queueRender();
}

/// This is called when the content scale of the surface changes. The surface
/// can then update any DPI-sensitive state.
pub fn contentScaleCallback(self: *Surface, content_scale: apprt.ContentScale) !void {
    // Crash metadata in case we crash in here
    crash.sentry.thread_state = self.crashThreadState();
    defer crash.sentry.thread_state = null;

    // Calculate the new DPI
    const x_dpi = content_scale.x * font.face.default_dpi;
    const y_dpi = content_scale.y * font.face.default_dpi;

    // Update our font size which is dependent on the DPI
    const size = size: {
        var size = self.font_size;
        size.xdpi = @intFromFloat(@round(x_dpi));
        size.ydpi = @intFromFloat(@round(y_dpi));
        break :size size;
    };

    // If our DPI didn't actually change, save a lot of work by doing nothing.
    if (size.xdpi == self.font_size.xdpi and size.ydpi == self.font_size.ydpi) {
        return;
    }

    // Update our padding which is dependent on DPI. We only do this for
    // unbalanced padding; setCellSize recalculates balanced padding.
    // Before the font: its new cell size recomputes the configured window
    // size from this padding, and the old DPI's padding left a window moved
    // to another DPI a few pixels off the size it opens at there. A failed
    // font change keeps the old DPI, so it keeps the old padding too.
    const previous_padding = self.size.padding;
    if (self.config.window_padding_balance == .false) {
        self.size.padding = self.config.scaledPadding(x_dpi, y_dpi);
    }

    self.setFontSize(size, .automatic) catch |err| {
        self.size.padding = previous_padding;
        return err;
    };

    // Force a resize event because the change in padding will affect
    // pixel-level changes to the renderer and viewport.
    try self.resize(self.size.screen);
}

/// Returns true if mouse reporting is enabled both in the config and
/// the terminal state.
fn isMouseReporting(self: *const Surface) bool {
    return self.config.mouse_reporting and
        self.io.terminal.flags.mouse_event != .none;
}

pub fn mouseReportingActive(self: *Surface) bool {
    self.renderer_state.mutex.lockUncancelable();
    defer self.renderer_state.mutex.unlock();
    return self.isMouseReporting();
}

fn mouseReport(
    self: *Surface,
    button: ?input.MouseButton,
    action: input.MouseAction,
    mods: input.Mods,
    pos: apprt.CursorPos,
) void {
    // Mouse reporting must be enabled by both config and terminal state
    assert(self.config.mouse_reporting);
    assert(self.io.terminal.flags.mouse_event != .none);

    // Build our encoding options.
    const encoding_opts: input.mouse_encode.Options = opts: {
        // Terminal and size state.
        var opts: input.mouse_encode.Options = .fromTerminal(
            &self.io.terminal,
            self.size,
        );

        // Whether any button is pressed at all.
        opts.any_button_pressed = pressed: {
            for (self.mouse.click_state) |state| {
                if (state != .release) break :pressed true;
            }

            break :pressed false;
        };

        // Keep track of our last reported viewport cell for event
        // deduplication.
        opts.last_cell = &self.mouse.event_point;

        break :opts opts;
    };

    var data: termio.Message.WriteReq.Small.Array = undefined;
    var writer: std.Io.Writer = .fixed(&data);
    input.mouse_encode.encode(&writer, .{
        .button = button,
        .action = action,
        .mods = mods,
        .pos = .{
            .x = pos.x,
            .y = pos.y,
        },
    }, encoding_opts) catch |err| switch (err) {
        error.WriteFailed => {
            // This should never happen since mouse events should never
            // be able to overflow the size of our small array. But if it
            // does, let's log it and return. No need to crash upstreams.
            // In the future we may want to fall back to allocation.
            log.warn("failed to encode mouse event err={}", .{err});
            return;
        },
    };
    const written = writer.buffered();
    if (written.len == 0) return;

    self.queueIo(.{ .write_small = .{
        .data = data,
        .len = @intCast(written.len),
    } }, .locked);
}

/// Returns true if the shift modifier is allowed to be captured by modifier
/// events. It is up to the caller to still verify it is a situation in which
/// shift capture makes sense (i.e. left button, mouse click, etc.)
fn mouseShiftCapture(self: *const Surface, lock: bool) bool {
    // Handle our never/always case where we don't need a lock.
    switch (self.config.mouse_shift_capture) {
        .never => return false,
        .always => return true,
        .false, .true => {},
    }

    if (lock) self.renderer_state.mutex.lockUncancelable();
    defer if (lock) self.renderer_state.mutex.unlock();

    // If the terminal explicitly requests it then we always allow it
    // since we processed never/always at this point.
    switch (self.io.terminal.flags.mouse_shift_capture) {
        .false => return false,
        .true => return true,
        .null => {},
    }

    // Otherwise, go with the user's preference
    return switch (self.config.mouse_shift_capture) {
        .false => false,
        .true => true,
        .never, .always => unreachable, // handled earlier
    };
}

/// Returns true if the mouse is currently captured by the terminal
/// (i.e. reporting events).
pub fn mouseCaptured(self: *Surface) bool {
    self.renderer_state.mutex.lockUncancelable();
    defer self.renderer_state.mutex.unlock();
    return self.io.terminal.flags.mouse_event != .none;
}

/// Called for mouse button press/release events. This will return true
/// if the mouse event was consumed in some way (i.e. the program is capturing
/// mouse events). If the event was not consumed, then false is returned.
pub fn mouseButtonCallback(
    self: *Surface,
    action: input.MouseButtonState,
    button: input.MouseButton,
    mods: input.Mods,
) !bool {
    // Crash metadata in case we crash in here
    crash.sentry.thread_state = self.crashThreadState();
    defer crash.sentry.thread_state = null;

    // log.debug("mouse action={} button={} mods={}", .{ action, button, mods });

    // If we have an inspector, we always queue a render
    if (self.inspector != null) {
        defer self.queueRender() catch {};
    }

    // The selection is copied with the renderer mutex held, which is
    // released by the time this runs.
    var selection_copied = false;
    defer if (selection_copied) self.notifyCopied("Copied selection to clipboard");

    // Always record our latest mouse state
    self.mouse.click_state[@intCast(@backingInt(button))] = action;

    // Always show the mouse again if it is hidden
    if (self.mouse.hidden) self.showMouse();

    // Update our modifiers if they changed
    self.modsChanged(mods);

    // This is set to true if the terminal is allowed to capture the shift
    // modifier. Note we can do this more efficiently probably with less
    // locking/unlocking but clicking isn't that frequent enough to be a
    // bottleneck.
    const shift_capture = self.mouseShiftCapture(true);

    // Shift-click continues the previous mouse state if we have a selection.
    // cursorPosCallback will also do a mouse report so we don't need to do any
    // of the logic below.
    if (button == .left and action == .press) {
        // We could do all the conditionals in one but I find it more
        // readable as a human to break this one up.
        if (mods.shift and
            self.mouse.left_click_count > 0 and
            !shift_capture)
        extend_selection: {
            // We split this conditional out on its own because this is the
            // only one that requires a renderer mutex grab which is VERY
            // expensive because it could block all our threads.
            if (!self.hasSelection()) break :extend_selection;

            // If we are within the interval that the click would register
            // an increment then we do not extend the selection.
            {
                const since = self.mouse.left_click_time.untilNow(global.io(), .awake);
                if (since.toNanoseconds() <= self.config.mouse_interval) {
                    // Click interval very short, we may be increasing
                    // click counts so we don't extend the selection.
                    break :extend_selection;
                }
            }

            const pos = try self.rt_surface.getCursorPos();
            try self.cursorPosCallback(pos, null);
            return true;
        }
    }

    if (button == .left and action == .release) {
        // The renderer state mutex is held across the whole release
        // (upstream 33f155880). A link under the pointer is only resolved
        // and copied under it (`linkAtLocked`) and opened after the unlock
        // (`processLinks`): the mutex is not recursive, and the opener must
        // not run under it (PKG-23).
        const link: ?OpenLink = released: {
            self.renderer_state.mutex.lockUncancelable();
            defer self.renderer_state.mutex.unlock();

            // Stop selection scrolling when releasing the left mouse button
            // but only when selection scrolling is active.
            if (self.selection_scroll_active) {
                self.queueIo(
                    .{ .selection_scroll = false },
                    .locked,
                );
            }

            // The selection clipboard is only updated for left-click drag when
            // the left button is released. This is to avoid the clipboard
            // being updated on every mouse move which would be noisy.
            if (self.config.copy_on_select != .none) {
                const prev_ = self.io.terminal.screens.active.selection;
                if (prev_) |prev| {
                    selection_copied = try self.setSelectionAndCopy(terminal.Selection.init(
                        prev.start(),
                        prev.end(),
                        prev.rectangle,
                    ));
                }
            }

            // Handle link clicking. We want to do this before we do mouse
            // reporting or any other mouse handling because a successfully
            // clicked link will swallow the event.
            if (self.mouse.over_link) {
                // We are holding the renderer lock, but this should just be
                // a cached value.
                const pos = try self.rt_surface.getCursorPos();
                if (self.linkAtLocked(pos)) |found| {
                    if (found) |copied| break :released copied;
                } else |err| {
                    log.warn("error processing links err={}", .{err});
                }
            }

            // Handle prompt clicking. If we released our mouse on a prompt
            // and we support some kind of click events, then we need to
            // move to it.
            if (self.maybePromptClick()) |handled| {
                if (handled) return true;
            } else |err| {
                log.warn("error processing prompt click err={}", .{err});
            }
            break :released null;
        };

        if (link) |copied| {
            defer copied.deinit(self.alloc);
            if (self.processLinks(copied)) |_| {
                return true;
            } else |err| {
                log.warn("error processing links err={}", .{err});
            }

            // A link that did not open leaves the release to a prompt click,
            // as it did when the link was opened under the release's lock.
            self.renderer_state.mutex.lockUncancelable();
            defer self.renderer_state.mutex.unlock();
            if (self.maybePromptClick()) |handled| {
                if (handled) return true;
            } else |err| {
                log.warn("error processing prompt click err={}", .{err});
            }
        }
    }

    // Report mouse events if enabled
    {
        self.renderer_state.mutex.lockUncancelable();
        defer self.renderer_state.mutex.unlock();
        if (self.isMouseReporting()) report: {
            // If we have shift-pressed and we aren't allowed to capture it,
            // then we do not do a mouse report.
            if (mods.shift and !shift_capture) break :report;

            // We also set the left click count to 0 so that if mouse reporting
            // is disabled in the middle of press (before release) we don't
            // suddenly start selecting text.
            self.mouse.left_click_count = 0;

            const pos = try self.rt_surface.getCursorPos();

            if (self.copy_mode_active) {
                // Mouse reporting still reaches the child in copy mode, but a
                // left press must also leave the modal selection usable.
                if (button == .left and action == .press) {
                    const point = self.posToViewport(pos.x, pos.y);
                    if (self.io.terminal.screens.active.pages.pin(.{ .viewport = point })) |pin| {
                        try self.io.terminal.screens.active.select(
                            terminal.Selection.init(pin, pin, false),
                        );
                        self.copy_mode_screen = self.io.terminal.screens.active_key;
                        try self.queueRender();
                    }
                }
            } else {
                // Outside copy mode the underlying application owns reported
                // clicks, so clear terminal selection as before.
                try self.clearSelectionForChildInput();
            }

            const report_action: input.MouseAction = switch (action) {
                .press => .press,
                .release => .release,
            };

            self.mouseReport(
                button,
                report_action,
                self.mouse.mods,
                pos,
            );

            // If we're doing mouse reporting, we do not support any other
            // selection or highlighting.
            return true;
        }
    }

    // For left button clicks we always record some information for
    // selection/highlighting purposes.
    if (button == .left and action == .press) click: {
        self.renderer_state.mutex.lockUncancelable();
        defer self.renderer_state.mutex.unlock();
        const t: *terminal.Terminal = self.renderer_state.terminal;
        const screen: *terminal.Screen = self.renderer_state.terminal.screens.active;

        const pos = try self.rt_surface.getCursorPos();
        const pin = pin: {
            const pt_viewport = self.posToViewport(pos.x, pos.y);
            const pin = screen.pages.pin(.{
                .viewport = .{
                    .x = pt_viewport.x,
                    .y = pt_viewport.y,
                },
            }) orelse {
                // Weird... our viewport x/y that we just converted isn't
                // found in our pages. This is probably a bug but we don't
                // want to crash in releases because its harmless. So, we
                // only assert in debug mode.
                if (comptime std.debug.runtime_safety) unreachable;
                break :click;
            };

            break :pin try screen.pages.trackPin(pin);
        };

        // If we move our cursor too much between clicks then we reset
        // the multi-click state.
        if (self.mouse.left_click_count > 0) {
            const max_distance: f64 = @floatFromInt(self.size.cell.width);
            const distance = @sqrt(
                std.math.pow(f64, pos.x - self.mouse.left_click_xpos, 2) +
                    std.math.pow(f64, pos.y - self.mouse.left_click_ypos, 2),
            );

            if (distance > max_distance) self.mouse.left_click_count = 0;
        }

        if (self.mouse.left_click_pin) |prev| {
            if (self.mouse.leftClickPageList(&t.screens)) |pages| pages.untrackPin(prev);
            self.mouse.left_click_pin = null;
        }

        // Store it
        self.mouse.left_click_pin = pin;
        self.mouse.left_click_screen = t.screens.active_key;
        self.mouse.left_click_screen_generation = t.screens.generation(t.screens.active_key);
        self.mouse.left_click_xpos = pos.x;
        self.mouse.left_click_ypos = pos.y;

        // Setup our click counter and timer
        {
            const now: std.Io.Timestamp = .now(global.io(), .awake);
            // If we have mouse clicks, then we check if the time elapsed
            // is less than and our interval and if so, increase the count.
            if (self.mouse.left_click_count > 0) {
                const since = self.mouse.left_click_time.durationTo(now);
                if (since.toNanoseconds() > self.config.mouse_interval) {
                    self.mouse.left_click_count = 0;
                }
            }

            self.mouse.left_click_time = now;
            self.mouse.left_click_count += 1;

            // We only support up to triple-clicks.
            if (self.mouse.left_click_count > 3) self.mouse.left_click_count = 1;
        }

        // In all cases below we use `setSelection`, not
        // `setSelectionAndCopy`, to avoid copying the selection to the
        // selection clipboard. For left mouse clicks we only set the
        // clipboard on release.
        switch (self.mouse.left_click_count) {
            // Single click
            1 => {
                if (self.copy_mode_active) {
                    try self.setSelection(
                        terminal.Selection.init(pin.*, pin.*, false),
                    );
                    self.copy_mode_screen = self.io.terminal.screens.active_key;
                    try self.queueRender();
                } else if (self.io.terminal.screens.active.selection != null) {
                    // Outside copy mode a single click clears selection.
                    try self.setSelection(null);
                    try self.queueRender();
                }
            },

            // Double click, select the word under our mouse.
            // First try to detect if we're clicking on a URL to select the entire URL.
            2 => {
                const sel_ = sel: {
                    // Try link detection without requiring modifier keys
                    if (self.linkAtPin(
                        pin.*,
                        null,
                    )) |result_| {
                        if (result_) |result| {
                            break :sel result.selection;
                        }
                    } else |_| {
                        // Ignore any errors, likely regex errors.
                    }

                    break :sel self.io.terminal.screens.active.selectWord(pin.*, self.config.selection_word_chars);
                };
                if (sel_) |sel| {
                    try self.setSelection(sel);
                    if (self.copy_mode_active) {
                        self.copy_mode_screen = self.io.terminal.screens.active_key;
                    }
                    try self.queueRender();
                }
            },

            // Triple click, select the line under our mouse
            3 => {
                const sel_ = if (mods.ctrlOrSuper())
                    self.io.terminal.screens.active.selectOutput(pin.*)
                else
                    self.io.terminal.screens.active.selectLine(.{ .pin = pin.* });
                if (sel_) |sel| {
                    try self.setSelection(sel);
                    if (self.copy_mode_active) {
                        self.copy_mode_screen = self.io.terminal.screens.active_key;
                    }
                    try self.queueRender();
                }
            },

            // We should be bounded by 1 to 3
            else => unreachable,
        }
    }

    // Middle-click paste source follows copy-on-select: when copy-on-select
    // targets the selection clipboard, middle-click reads from it; when
    // copy-on-select targets the system clipboard, middle-click reads from
    // that instead. Falls back to the standard clipboard on platforms that
    // do not support the selection clipboard. `clipboard-paste` always reads
    // the system clipboard.
    if (button == .middle and action == .press) switch (self.config.middle_click_action) {
        .ignore => {},
        .@"clipboard-paste" => {
            _ = try self.startClipboardRequest(.standard, .{ .paste = .standard });
        },
        .@"primary-paste" => {
            const clipboard: apprt.Clipboard = switch (self.config.copy_on_select) {
                .clipboard => .standard,
                .both, .primary, .none => if (self.rt_surface.supportsClipboard(.selection))
                    .selection
                else
                    .standard,
            };
            _ = try self.startClipboardRequest(clipboard, .{ .paste = clipboard });
        },
    };

    // Right-click down selects word for context menus. If the apprt
    // doesn't implement context menus this can be a bit weird but they
    // are supported by our two main apprts so we always do this. If we
    // want to be careful in the future we can add a function to apprts
    // that let's us know.
    if (button == .right and action == .press) sel: {
        self.renderer_state.mutex.lockUncancelable();
        defer self.renderer_state.mutex.unlock();

        // Get our viewport pin
        const screen: *terminal.Screen = self.renderer_state.terminal.screens.active;
        const pos = try self.rt_surface.getCursorPos();
        const pin = pin: {
            const pt_viewport = self.posToViewport(pos.x, pos.y);
            const pin = screen.pages.pin(.{
                .viewport = .{
                    .x = pt_viewport.x,
                    .y = pt_viewport.y,
                },
            }) orelse {
                if (comptime std.debug.runtime_safety) unreachable;
                break :sel;
            };

            break :pin pin;
        };

        switch (self.config.right_click_action) {
            .ignore => {},
            .@"context-menu" => {
                // If we already have a selection and the selection contains
                // where we clicked then we don't want to modify the selection.
                if (self.io.terminal.screens.active.selection) |prev_sel| {
                    if (prev_sel.contains(screen, pin)) break :sel;

                    // The selection doesn't contain our pin, so we create a new
                    // word selection where we clicked.
                }

                // If there is a link at this position, we want to
                // select the link. Otherwise, select the word.
                if (try self.linkAtPos(pos)) |link| {
                    selection_copied = try self.setSelectionAndCopy(link.selection);
                } else {
                    const sel = screen.selectWord(
                        pin,
                        self.config.selection_word_chars,
                    ) orelse break :sel;
                    selection_copied = try self.setSelectionAndCopy(sel);
                }
                if (self.copy_mode_active) {
                    self.copy_mode_screen = self.io.terminal.screens.active_key;
                }
                try self.queueRender();

                // Don't consume so that we show the context menu in apprt.
                return false;
            },
            .copy => {
                if (self.io.terminal.screens.active.selection) |sel| {
                    selection_copied = try self.copySelectionToClipboards(
                        sel,
                        &.{.standard},
                        .mixed,
                    );
                }

                try self.setSelection(null);
                if (self.copy_mode_active) _ = try self.ensureCopyModeSelectionLocked();
                try self.queueRender();
            },
            .@"copy-or-paste" => if (self.io.terminal.screens.active.selection) |sel| {
                selection_copied = try self.copySelectionToClipboards(
                    sel,
                    &.{.standard},
                    .mixed,
                );
                try self.setSelection(null);
                if (self.copy_mode_active) _ = try self.ensureCopyModeSelectionLocked();
                try self.queueRender();
            } else {
                // Pasting can trigger a lock grab in complete clipboard
                // request so we need to unlock.
                self.renderer_state.mutex.unlock();
                defer self.renderer_state.mutex.lockUncancelable();
                _ = try self.startClipboardRequest(.standard, .{ .paste = .standard });

                // We don't need to clear selection because we didn't have
                // one to begin with.
            },
            .paste => {
                // Before we yield the lock, clear our selection if we have
                // one.
                try self.setSelection(null);
                try self.queueRender();

                // Pasting can trigger a lock grab in complete clipboard
                // request so we need to unlock.
                self.renderer_state.mutex.unlock();
                defer self.renderer_state.mutex.lockUncancelable();
                _ = try self.startClipboardRequest(.standard, .{ .paste = .standard });
            },
        }

        // Consume the event such that the context menu is not displayed.
        return true;
    }

    return false;
}

/// Requires the renderer state mutex is held.
fn maybePromptClick(self: *Surface) !bool {
    self.renderer_state.mutex.assertHeld();
    const t: *terminal.Terminal = self.renderer_state.terminal;
    const screen: *terminal.Screen = t.screens.active;

    // If our screen doesn't handle any prompt clicks, then we never
    // do anything.
    if (screen.semantic_prompt.click == .none) return false;

    // If cursor-click-to-move is disabled, we don't do any prompt clicking.
    if (!self.config.cursor_click_to_move) return false;

    // If our cursor isn't currently at a prompt then we don't handle
    // prompt clicks because we can't move if we're not in a prompt!
    if (!t.cursorIsAtPrompt()) return false;

    // A press reported under mouse tracking resets the click count, and its
    // release must be reported too rather than moving the cursor.
    if (self.mouse.left_click_count == 0) return false;

    // If we have a selection currently, then releasing the mouse
    // completes the selection and we don't do prompt moving. I don't
    // love this logic, I think it should be generalized to "if the
    // mouse release was on a different cell than the mouse press" but
    // our mouse state at the time of writing this doesn't support that.
    if (screen.selection != null) return false;

    // Get the pin for our mouse click.
    const pos = try self.rt_surface.getCursorPos();
    const pos_vp = self.posToViewport(pos.x, pos.y);
    const click_pin: terminal.Pin = pin: {
        const pin = screen.pages.pin(.{
            .viewport = .{
                .x = pos_vp.x,
                .y = pos_vp.y,
            },
        }) orelse {
            // See mouseButtonCallback for explanation
            if (comptime std.debug.runtime_safety) unreachable;
            return false;
        };

        break :pin pin;
    };

    // Get our cursor's most current prompt.
    const prompt_pin: terminal.Pin = prompt_pin: {
        var it = screen.cursor.page_pin.promptIterator(
            .left_up,
            null,
        );
        break :prompt_pin it.next() orelse {
            // This shouldn't be possible because we asserted we're at
            // a prompt above, so we MUST find some prompt in a left_up search.
            log.warn("cursor is at prompt but no prompt found", .{});
            if (comptime std.debug.runtime_safety) unreachable;
            return false;
        };
    };

    // If our mouse click is before the prompt, we don't move.
    // We DO ALLOW clicks AFTER the prompt, specifically with Kitty's
    // click_events=1 since we rely on the shell to validate out of
    // bounds clicks. This matches Kitty's logic as best I can tell.
    if (click_pin.before(prompt_pin)) return false;

    // At this point we've established:
    // - Screen supports prompt clicks
    // - Cursor is at a prompt
    // - Click is at or below our prompt
    switch (screen.semantic_prompt.click) {
        // Guarded at the start of this function
        .none => unreachable,

        .click_events => |v| {
            // For the event, we always send a left-click press event.
            // This matches what Kitty sends.
            const key: u8, const y: u32 = switch (v) {
                .absolute => .{ 1, pos_vp.y +| 1 },
                .relative => .{
                    2,
                    promptClickRelativeRow(&screen.pages, prompt_pin, click_pin),
                },
            };
            var data: termio.Message.WriteReq.Small.Array = undefined;
            const resp = try std.mem.print(
                &data,
                "\x1B[<0;{d};{d}M",
                .{ pos_vp.x + 1, y },
            );

            // Not that noisy since this only happens on prompt clicks.
            log.debug(
                "sending click_events={} event=ESC{s}",
                .{ key, resp[1..] },
            );

            // Ask our IO thread to write the data
            self.queueIo(.{ .write_small = .{
                .data = data,
                .len = @intCast(resp.len),
            } }, .locked);
        },

        .cl => {
            const left_arrow = if (t.modes.get(.cursor_keys)) "\x1bOD" else "\x1b[D";
            const right_arrow = if (t.modes.get(.cursor_keys)) "\x1bOC" else "\x1b[C";

            const move = screen.promptClickMove(click_pin);
            for (0..move.left) |_| {
                self.queueIo(
                    .{ .write_stable = left_arrow },
                    .locked,
                );
            }
            for (0..move.right) |_| {
                self.queueIo(
                    .{ .write_stable = right_arrow },
                    .locked,
                );
            }
        },
    }

    return true;
}

/// Returns the one-based SGR row for a click at or below the prompt.
fn promptClickRelativeRow(
    pages: *const terminal.PageList,
    prompt_pin: terminal.Pin,
    click_pin: terminal.Pin,
) u32 {
    const prompt_y = pages.pointFromPin(.screen, prompt_pin).?.screen.y;
    const click_y = pages.pointFromPin(.screen, click_pin).?.screen.y;
    return click_y - prompt_y + 1;
}

test "Surface: the release of a press reported to a program is not a prompt click" {
    const testing = std.testing;
    const alloc = testing.allocator;

    // A click runs on the app thread (PLAN.md §2.7 RQ8).
    const role = thread_role.fixture(.ui);
    defer role.exit();

    var t: terminal.Terminal = try .init(std.testing.io, alloc, .{ .cols = 20, .rows = 4 });
    defer t.deinit(alloc);
    {
        var stream = t.vtStream();
        defer stream.deinit();
        stream.nextSlice("\x1b]133;A;cl=line\x07> \x1b]133;B\x07hello");
    }
    var mutex: rendererpkg.StateMutex = .{};

    // Only the fields a prompt click reads are set; the rest is zeroed.
    const rt_surface = try alloc.create(apprt.runtime.Surface);
    defer alloc.destroy(rt_surface);
    @memset(std.mem.asBytes(rt_surface), 0);
    const surface = try alloc.create(Surface);
    defer alloc.destroy(surface);
    @memset(std.mem.asBytes(surface), 0);
    surface.rt_surface = rt_surface;
    surface.renderer_state.mutex = &mutex;
    surface.renderer_state.terminal = &t;
    surface.config.cursor_click_to_move = true;
    surface.size = .{
        .screen = .{ .width = 200, .height = 80 },
        .cell = .{ .width = 10, .height = 20 },
        .padding = .{},
    };
    // A prompt click writes arrow keys; read-only drops them, so no IO
    // thread is needed.
    surface.readonly = true;

    // maybePromptClick requires the renderer state mutex held.
    mutex.lockUncancelable();
    defer mutex.unlock();

    // Reporting a press zeroes the click count: its release is reported too.
    try testing.expect(!try surface.maybePromptClick());

    // An unreported click at the prompt moves the cursor.
    surface.mouse.left_click_count = 1;
    try testing.expect(try surface.maybePromptClick());
}

/// A Surface for the mouse tests below, zeroed but for what a click or a
/// drag reads: the terminal (40x6 cells of 10x20 px) and its renderer state
/// mutex, a default derived config with its links, the cursor position the
/// Win32 surface caches, an apprt that only `setSelection`'s
/// `selection_changed` reaches (Win32 ignores it), and `readonly`, so a
/// prompt click's arrow keys are dropped instead of queued for an IO
/// thread. Nothing may reach the clipboard: a test that selects text keeps
/// copy-on-select off or sets the App's `test_clipboard_write`.
const TestMouseSurface = struct {
    alloc: Allocator,
    mutex: rendererpkg.StateMutex,
    config: configpkg.Config,
    derived: DerivedConfig,
    rt_app: *apprt.runtime.App,
    rt_surface: *apprt.runtime.Surface,
    surface: *Surface,

    fn create(
        alloc: Allocator,
        copy_on_select: configpkg.CopyOnSelect,
        vt: []const u8,
    ) !*TestMouseSurface {
        if (comptime !@hasField(apprt.runtime.Surface, "cursor_pos")) return error.SkipZigTest;

        const self = try alloc.create(TestMouseSurface);
        errdefer alloc.destroy(self);
        self.alloc = alloc;
        self.mutex = .{};
        self.config = try configpkg.Config.default(alloc);
        errdefer self.config.deinit();
        self.derived = try DerivedConfig.init(alloc, &self.config);
        errdefer self.derived.deinit();
        self.rt_app = try alloc.create(apprt.runtime.App);
        errdefer alloc.destroy(self.rt_app);
        @memset(std.mem.asBytes(self.rt_app), 0);
        self.rt_surface = try alloc.create(apprt.runtime.Surface);
        errdefer alloc.destroy(self.rt_surface);
        @memset(std.mem.asBytes(self.rt_surface), 0);
        self.surface = try alloc.create(Surface);
        errdefer alloc.destroy(self.surface);
        @memset(std.mem.asBytes(self.surface), 0);

        const surface = self.surface;
        surface.alloc = alloc;
        surface.rt_app = self.rt_app;
        surface.rt_surface = self.rt_surface;
        surface.renderer_state.mutex = &self.mutex;
        surface.config = self.derived;
        surface.config.copy_on_select = copy_on_select;
        surface.config.link_osc8 = true;
        surface.config.cursor_click_to_move = true;
        surface.readonly = true;
        surface.size = .{
            .screen = .{ .width = 400, .height = 120 },
            .cell = .{ .width = 10, .height = 20 },
            .padding = .{},
        };
        surface.io.terminal = try .init(std.testing.io, alloc, .{ .cols = 40, .rows = 6 });
        errdefer surface.io.terminal.deinit(alloc);
        surface.renderer_state.terminal = &surface.io.terminal;
        var stream = surface.io.terminal.vtStream();
        defer stream.deinit();
        stream.nextSlice(vt);
        return self;
    }

    fn destroy(self: *TestMouseSurface) void {
        const alloc = self.alloc;
        self.surface.io.terminal.deinit(alloc);
        alloc.destroy(self.surface);
        alloc.destroy(self.rt_surface);
        alloc.destroy(self.rt_app);
        self.derived.deinit();
        self.config.deinit();
        alloc.destroy(self);
    }

    /// Puts the pointer over the middle of cell (`x`, `y`) and returns
    /// where it is.
    fn at(self: *TestMouseSurface, x: u16, y: u16) apprt.CursorPos {
        self.rt_surface.cursor_pos = .{
            .x = @as(f32, @floatFromInt(x)) * 10 + 5,
            .y = @as(f32, @floatFromInt(y)) * 20 + 10,
        };
        return self.rt_surface.cursor_pos;
    }

    /// Presses and releases the left button over cell (`x`, `y`) on a
    /// worker thread and waits 5 s for it. A click that does not finish
    /// panics, naming the test, and does not return: an error would run
    /// the test's cleanup, which would free the mutex the stuck worker
    /// waits on.
    fn click(self: *TestMouseSurface, comptime name: []const u8, x: u16, y: u16) !bool {
        _ = self.at(x, y);
        var job: Click = .{ .surface = self.surface };
        const thread = try std.Thread.spawn(.{}, Click.run, .{&job});
        job.done.waitTimeout(std.testing.io, .{ .duration = .{
            .raw = .fromSeconds(5),
            .clock = .awake,
        } }) catch @panic(name ++ ": deadlock");
        thread.join();
        return job.result;
    }

    const Click = struct {
        surface: *Surface,
        done: std.Io.Event = .unset,
        result: anyerror!bool = false,

        fn run(job: *Click) void {
            defer job.done.set(std.testing.io);
            // As the app thread: a click's callbacks take the renderer
            // state mutex, and the stand-in opener tries it (PLAN.md §2.7
            // RQ9, §19.5).
            const app_thread = thread_role.enter(.ui);
            defer app_thread.exit();
            const surface = job.surface;
            if (surface.mouseButtonCallback(.press, .left, surface.mouse.mods)) |_| {} else |err| {
                job.result = err;
                return;
            }
            job.result = surface.mouseButtonCallback(.release, .left, surface.mouse.mods);
        }
    };
};

/// Stands in for the apprt's opener in the left release tests: it records
/// what it was asked to open, and whether its caller held the renderer
/// state mutex.
const TestLinkOpener = struct {
    var count: usize = 0;
    var held: bool = false;
    var kind: apprt.action.OpenUrl.Kind = .unknown;
    var url_buf: [64]u8 = undefined;
    var url_len: usize = 0;

    /// When set, every open is recorded and then refused, as the Win32
    /// opener refuses a target its gate does not pass.
    var refuse: bool = false;

    fn install() void {
        count = 0;
        held = false;
        url_len = 0;
        refuse = false;
        test_open_url = &open;
    }

    fn uninstall() void {
        test_open_url = null;
    }

    fn open(surface: *Surface, action: apprt.action.OpenUrl) anyerror!void {
        // The mutex is not recursive, so its holder cannot take it again;
        // nothing else takes it while a test click runs.
        const mutex = surface.renderer_state.mutex;
        if (mutex.tryLock()) mutex.unlock() else held = true;
        count += 1;
        kind = action.kind;
        url_len = @min(action.url.len, url_buf.len);
        @memcpy(url_buf[0..url_len], action.url[0..url_len]);
        if (refuse) return error.TestOpenRefused;
    }

    fn url() []const u8 {
        return url_buf[0..url_len];
    }
};

/// A left release over an OSC 8 link and over link text: the release holds
/// the renderer state mutex (upstream 33f155880), the link is copied under
/// it and opened after it.
fn testLeftReleaseOverLink(comptime name: []const u8, copy_on_select: configpkg.CopyOnSelect) !void {
    const testing = std.testing;
    const fixture = try TestMouseSurface.create(
        testing.allocator,
        copy_on_select,
        "\x1b]8;;https://example.com/osc8\x1b\\click here\x1b]8;;\x1b\\\r\n" ++
            "see https://example.com/text",
    );
    defer fixture.destroy();
    const surface = fixture.surface;
    surface.mouse.mods = input.ctrlOrSuper(.{});
    TestLinkOpener.install();
    defer TestLinkOpener.uninstall();

    // An OSC 8 URI is page memory: it opens from a copy.
    surface.mouse.over_link = true;
    try testing.expect(try fixture.click(name, 2, 0));
    try testing.expectEqual(1, TestLinkOpener.count);
    try testing.expect(!TestLinkOpener.held);
    try testing.expectEqual(apprt.action.OpenUrl.Kind.osc8, TestLinkOpener.kind);
    try testing.expectEqualStrings("https://example.com/osc8", TestLinkOpener.url());

    // Link text takes the mutex again to read the pwd before it opens.
    surface.mouse.over_link = true;
    try testing.expect(try fixture.click(name, 8, 1));
    try testing.expectEqual(2, TestLinkOpener.count);
    try testing.expect(!TestLinkOpener.held);
    try testing.expectEqual(apprt.action.OpenUrl.Kind.unknown, TestLinkOpener.kind);
    try testing.expectEqualStrings("https://example.com/text", TestLinkOpener.url());
}

/// A left release at the prompt moves the cursor under the release's own
/// hold of the renderer state mutex, and opens nothing.
fn testLeftReleaseAtPrompt(comptime name: []const u8, copy_on_select: configpkg.CopyOnSelect) !void {
    const testing = std.testing;
    const fixture = try TestMouseSurface.create(
        testing.allocator,
        copy_on_select,
        "\x1b]133;A;cl=line\x07> \x1b]133;B\x07hello",
    );
    defer fixture.destroy();
    TestLinkOpener.install();
    defer TestLinkOpener.uninstall();

    try testing.expect(try fixture.click(name, 4, 0));
    try testing.expectEqual(0, TestLinkOpener.count);
}

test "Surface: a left release over a link opens it after the renderer lock" {
    try testLeftReleaseOverLink("Surface: a left release over a link opens it after the renderer lock", .none);
}

test "Surface: a left release over a link with copy-on-select opens it after the renderer lock" {
    try testLeftReleaseOverLink("Surface: a left release over a link with copy-on-select opens it after the renderer lock", .clipboard);
}

test "Surface: a left release at a prompt is a prompt click under the renderer lock" {
    try testLeftReleaseAtPrompt("Surface: a left release at a prompt is a prompt click under the renderer lock", .none);
}

test "Surface: a left release at a prompt with copy-on-select is a prompt click under the renderer lock" {
    try testLeftReleaseAtPrompt("Surface: a left release at a prompt with copy-on-select is a prompt click under the renderer lock", .clipboard);
}

test "Surface: a left release over a refused link in a prompt is a prompt click under a second lock" {
    // Copy-on-select stays off: this click selects nothing, and a test
    // must not reach the clipboard.
    const testing = std.testing;
    const fixture = try TestMouseSurface.create(
        testing.allocator,
        .none,
        "\x1b]133;A;cl=line\x07> \x1b]133;B\x07open https://example.com/x",
    );
    defer fixture.destroy();
    const surface = fixture.surface;
    surface.mouse.mods = input.ctrlOrSuper(.{});
    TestLinkOpener.install();
    defer TestLinkOpener.uninstall();
    TestLinkOpener.refuse = true;

    // The link opens after the release's lock and is refused; the release
    // then falls back to the prompt click, which `maybePromptClick`
    // handles only with the mutex held (`assertHeld`), so `true` here is
    // that click: with no fallback the release is not consumed.
    surface.mouse.over_link = true;
    try testing.expect(try fixture.click(
        "Surface: a left release over a refused link in a prompt is a prompt click under a second lock",
        12,
        0,
    ));
    try testing.expectEqual(1, TestLinkOpener.count);
    try testing.expect(!TestLinkOpener.held);
    try testing.expectEqual(apprt.action.OpenUrl.Kind.unknown, TestLinkOpener.kind);
    try testing.expectEqualStrings("https://example.com/x", TestLinkOpener.url());
}

fn expectSelectionText(surface: *Surface, expected: []const u8) !void {
    const screen = surface.io.terminal.screens.active;
    const sel = screen.selection orelse return error.TestExpectedSelection;
    const text = try screen.selectionString(std.testing.allocator, .{ .sel = sel, .trim = true });
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings(expected, text);
}

test "Surface: a Ctrl+triple-click picks the output and a drag extends it by line" {
    const testing = std.testing;

    // Clicks and drags run on the app thread (PLAN.md §2.7 RQ8).
    const role = thread_role.fixture(.ui);
    defer role.exit();

    const fixture = try TestMouseSurface.create(
        testing.allocator,
        .none,
        "\x1b]133;A\x07> \x1b]133;B\x07cmd1\r\n" ++
            "\x1b]133;C\x07out1a\r\nout1b\r\n" ++
            "\x1b]133;D;0\x07\x1b]133;A\x07> \x1b]133;B\x07cmd2\r\n" ++
            "\x1b]133;C\x07out2\r\n" ++
            "\x1b]133;D;0\x07\x1b]133;A\x07> \x1b]133;B\x07",
    );
    defer fixture.destroy();
    const surface = fixture.surface;
    const ctrl = input.ctrlOrSuper(.{});
    surface.mouse.mods = ctrl;
    surface.config.mouse_interval = 500 * std.time.ns_per_ms;

    // The third click, with Ctrl, picks the command output under it.
    _ = fixture.at(1, 1);
    for (0..3) |click| {
        _ = try surface.mouseButtonCallback(.press, .left, ctrl);
        if (click < 2) _ = try surface.mouseButtonCallback(.release, .left, ctrl);
    }
    try testing.expectEqual(3, surface.mouse.left_click_count);
    try expectSelectionText(surface, "out1a\nout1b");

    // A drag then extends it from the clicked line by whole lines (the
    // fork's triple-click drag), not by output blocks: into the next
    // prompt row, across it into the next output, to a prompt with no
    // output after it, and up into the first prompt row.
    try surface.cursorPosCallback(fixture.at(3, 3), ctrl);
    try expectSelectionText(surface, "out1a\nout1b\n> cmd2");
    try surface.cursorPosCallback(fixture.at(1, 4), ctrl);
    try expectSelectionText(surface, "out1a\nout1b\n> cmd2\nout2");
    try surface.cursorPosCallback(fixture.at(0, 5), ctrl);
    try expectSelectionText(surface, "out1a\nout1b\n> cmd2\nout2\n>");
    try surface.cursorPosCallback(fixture.at(3, 0), ctrl);
    try expectSelectionText(surface, "cmd1\nout1a");

    // The release keeps it: no prompt click, nothing to copy.
    try testing.expect(!try surface.mouseButtonCallback(.release, .left, ctrl));
    try expectSelectionText(surface, "cmd1\nout1a");
}

test "Surface: triple-click drag extends selection through blank line" {
    const testing = std.testing;
    const role = thread_role.fixture(.ui);
    defer role.exit();

    const fixture = try TestMouseSurface.create(testing.allocator, .none, "alpha beta");
    defer fixture.destroy();
    const surface = fixture.surface;
    surface.config.mouse_interval = 500 * std.time.ns_per_ms;

    _ = fixture.at(1, 0);
    for (0..3) |click| {
        _ = try surface.mouseButtonCallback(.press, .left, .{});
        if (click < 2) _ = try surface.mouseButtonCallback(.release, .left, .{});
    }
    try testing.expectEqual(3, surface.mouse.left_click_count);
    try surface.cursorPosCallback(fixture.at(2, 1), .{});

    const screen = surface.io.terminal.screens.active;
    const selection = screen.selection.?;
    try testing.expectEqualDeep(screen.pages.pin(.{ .viewport = .{} }).?, selection.start());
    try testing.expectEqualDeep(screen.pages.pin(.{ .viewport = .{
        .x = 39,
        .y = 1,
    } }).?, selection.end());

    // Below the pane, the autoscroll tick keeps selecting whole lines.
    fixture.rt_surface.cursor_pos = .{ .x = 25, .y = 125 };
    try surface.handleMessage(.{ .selection_scroll_tick = true });
    try testing.expectEqualDeep(screen.pages.pin(.{ .viewport = .{} }).?, screen.selection.?.start());
    try testing.expectEqualDeep(screen.pages.pin(.{ .viewport = .{
        .x = 39,
        .y = 5,
    } }).?, screen.selection.?.end());
}

test "Surface: a selection drag held at a pane edge scrolls toward it" {
    const testing = std.testing;
    const role = thread_role.fixture(.ui);
    defer role.exit();

    // Twelve rows in a six-row pane, which starts three rows down.
    const fixture = try TestMouseSurface.create(
        testing.allocator,
        .none,
        "r0\r\nr1\r\nr2\r\nr3\r\nr4\r\nr5\r\nr6\r\nr7\r\nr8\r\nr9\r\nr10\r\nr11",
    );
    defer fixture.destroy();
    const surface = fixture.surface;
    surface.io.renderer_state = &surface.renderer_state;
    surface.io.mailbox = try termio.Mailbox.initSPSC(testing.allocator);
    defer surface.io.mailbox.deinit(testing.allocator);
    surface.io.terminal.scrollViewport(.{ .row = 3 });

    const Drag = struct {
        fixture: *TestMouseSurface,

        /// Moves the pointer to pixel row `y` and returns what that tells the
        /// IO thread's autoscroll timer: start, stop, or nothing.
        fn to(self: @This(), y: f32) !?bool {
            self.fixture.rt_surface.cursor_pos = .{ .x = 25, .y = y };
            try self.fixture.surface.cursorPosCallback(self.fixture.rt_surface.cursor_pos, .{});
            return self.told();
        }

        /// The last message to that timer, if any.
        fn told(self: @This()) ?bool {
            const queue = self.fixture.surface.io.mailbox.spsc.queue;
            const message = queue.pop(std.testing.io) orelse return null;
            return message.selection_scroll;
        }

        /// The first row on screen.
        fn top(self: @This()) u32 {
            const pages = &self.fixture.surface.io.terminal.screens.active.pages;
            return pages.pointFromPin(.screen, pages.getTopLeft(.viewport)).?.screen.y;
        }
    };
    const drag: Drag = .{ .fixture = fixture };
    _ = fixture.at(1, 2);
    _ = try surface.mouseButtonCallback(.press, .left, .{});

    // Below the pane, where a second move does not stop it.
    try testing.expectEqual(@as(?bool, true), try drag.to(125));
    try surface.handleMessage(.{ .selection_scroll_tick = true });
    try testing.expectEqual(4, drag.top());
    try testing.expectEqual(@as(?bool, null), try drag.to(130));

    // Back inside the pane, then below it again before the timer's last tick,
    // which starts it again.
    try testing.expectEqual(@as(?bool, false), try drag.to(60));
    try testing.expectEqual(@as(?bool, null), try drag.to(125));
    try surface.handleMessage(.{ .selection_scroll_tick = false });
    try testing.expectEqual(@as(?bool, true), drag.told());
    try testing.expectEqual(4, drag.top());

    // Back inside the pane to stay.
    try surface.handleMessage(.{ .selection_scroll_tick = true });
    try testing.expectEqual(5, drag.top());
    try testing.expectEqual(@as(?bool, false), try drag.to(60));
    try surface.handleMessage(.{ .selection_scroll_tick = false });
    try testing.expectEqual(@as(?bool, null), drag.told());
    try testing.expectEqual(5, drag.top());

    // The pane's top pixel row, which a full screen pointer cannot pass.
    try testing.expectEqual(@as(?bool, true), try drag.to(0));
    try surface.handleMessage(.{ .selection_scroll_tick = true });
    try testing.expectEqual(4, drag.top());
    try testing.expectEqual(@as(?bool, false), try drag.to(60));
    try surface.handleMessage(.{ .selection_scroll_tick = false });

    // Below the pane and back inside before the timer's first tick, which
    // then stops it.
    try testing.expectEqual(@as(?bool, true), try drag.to(125));
    try testing.expectEqual(@as(?bool, null), try drag.to(60));
    try surface.handleMessage(.{ .selection_scroll_tick = true });
    try testing.expectEqual(@as(?bool, false), drag.told());
    try testing.expectEqual(4, drag.top());
    try surface.handleMessage(.{ .selection_scroll_tick = false });

    // The bottom pixel row, the last one a full screen pointer reaches.
    try testing.expectEqual(@as(?bool, true), try drag.to(119));

    // Released before the timer's first tick, which then stops it.
    _ = try surface.mouseButtonCallback(.release, .left, .{});
    try surface.handleMessage(.{ .selection_scroll_tick = true });
    try testing.expectEqual(@as(?bool, false), drag.told());
    try testing.expectEqual(4, drag.top());
}

test "Surface: a copy to a clipboard the runtime does not have copies nothing" {
    const testing = std.testing;
    const role = thread_role.fixture(.ui);
    defer role.exit();

    const fixture = try TestMouseSurface.create(testing.allocator, .none, "alpha");
    defer fixture.destroy();
    const surface = fixture.surface;
    surface.config.app_notifications.@"clipboard-copy" = false;

    // What `copy-on-select = primary` copies to.
    const sel = surface.io.terminal.screens.active.selectAll().?;
    try testing.expect(!try surface.copySelectionToClipboards(sel, &.{.selection}, .plain));
}

/// Stands in for the apprt's notifications in the test below: with no toast
/// sink, a notice ends up as a banner. It records whether its caller held the
/// renderer state mutex.
const TestCopyNotice = struct {
    const notifications = @import("apprt/win32/notifications.zig");

    surface: *Surface,
    count: usize = 0,
    held: bool = false,

    fn panes(self: *TestCopyNotice) notifications.Panes {
        var result: notifications.Panes = .none;
        result.ctx = self;
        result.banner = &banner;
        return result;
    }

    fn banner(ctx: *anyopaque, _: notifications.From, _: []const u8) bool {
        const self: *TestCopyNotice = @ptrCast(@alignCast(ctx));
        // As `assertHeld` reads it.
        const owner = self.surface.renderer_state.mutex.owner.load(.monotonic);
        if (owner == std.Thread.getCurrentId()) self.held = true;
        self.count += 1;
        return true;
    }

    fn write(_: *apprt.runtime.App, _: ?[]const u8, _: ?[]const u8) anyerror!void {}
};

test "Surface: a copy notifies after the renderer lock" {
    // The stand-in reads the mutex's owner.
    if (thread_role.layer == .off) return error.SkipZigTest;

    const testing = std.testing;
    const role = thread_role.fixture(.ui);
    defer role.exit();

    const fixture = try TestMouseSurface.create(
        testing.allocator,
        .clipboard,
        "\x1b]133;A\x07> \x1b]133;B\x07cmd\r\n" ++
            "\x1b]133;C\x07out\r\n" ++
            "\x1b]133;D;0\x07\x1b]133;A\x07> \x1b]133;B\x07",
    );
    defer fixture.destroy();
    const surface = fixture.surface;
    const app = try testing.allocator.create(App);
    defer testing.allocator.destroy(app);
    @memset(std.mem.asBytes(app), 0);
    surface.app = app;
    var notice: TestCopyNotice = .{ .surface = surface };
    fixture.rt_app.notifications = .init(testing.allocator, null, notice.panes());
    fixture.rt_app.test_clipboard_write = &TestCopyNotice.write;
    fixture.rt_surface.app = fixture.rt_app;

    // Select-all leaves a selection for the release and the copy.
    try testing.expect(try surface.performBindingAction(.select_all));
    try testing.expectEqual(1, notice.count);

    // Notices are limited to one a second.
    app.last_notification_time = null;
    _ = fixture.at(0, 0);
    _ = try surface.mouseButtonCallback(.release, .left, .{});
    try testing.expectEqual(2, notice.count);

    app.last_notification_time = null;
    try testing.expect(try surface.performBindingAction(.{ .copy_to_clipboard = .mixed }));
    try testing.expectEqual(3, notice.count);

    app.last_notification_time = null;
    try testing.expect(try surface.performBindingAction(.copy_last_command_output));
    try testing.expectEqual(4, notice.count);

    try testing.expect(!notice.held);
}

test "Surface: a select all in copy mode after a screen switch is copy mode's selection" {
    const testing = std.testing;
    const role = thread_role.fixture(.ui);
    defer role.exit();

    const fixture = try TestMouseSurface.create(testing.allocator, .none, "shell");
    defer fixture.destroy();
    const surface = fixture.surface;
    const screens = &surface.io.terminal.screens;

    // Copy mode starts at the shell, then a program opens the other screen.
    const shell = screens.active;
    const start = shell.pages.pin(.{ .active = .{} }).?;
    try shell.select(terminal.Selection.init(start, start, false));
    surface.copy_mode_active = true;
    surface.copy_mode_screen = .primary;
    {
        var stream = surface.io.terminal.vtStream();
        defer stream.deinit();
        stream.nextSlice("\x1b[?1049h\x1b[Hfull screen");
    }
    try testing.expectEqual(.alternate, screens.active_key);

    // The next copy mode action works on all of it, not on a new selection
    // at the cursor.
    try testing.expect(try surface.performBindingAction(.select_all));
    try expectSelectionText(surface, "full screen");
    try testing.expect(try surface.performBindingAction(.{ .adjust_selection = .left }));
    try expectSelectionText(surface, "full scree");

    // Leaving copy mode leaves nothing selected on either screen.
    try surface.finishCopyMode();
    try testing.expect(screens.active.selection == null);
    try testing.expect(shell.selection == null);
}

const Link = struct {
    action: input.Link.Action,
    selection: terminal.Selection,
};

/// Returns the link at the given cursor position, if any.
///
/// Requires the renderer mutex is held.
fn linkAtPos(
    self: *Surface,
    pos: apprt.CursorPos,
) !?Link {
    // Convert our cursor position to a screen point.
    const screen: *terminal.Screen = self.renderer_state.terminal.screens.active;
    const mouse_pin: terminal.Pin = mouse_pin: {
        const point = self.posToViewport(pos.x, pos.y);
        const pin = screen.pages.pin(.{ .viewport = point }) orelse {
            log.warn("failed to get pin for clicked point", .{});
            return null;
        };
        break :mouse_pin pin;
    };

    // Get our comparison mods
    const mouse_mods = self.mouseModsWithCapture(self.mouse.mods);

    // If we have the proper modifiers set then we can check for OSC8 links.
    if (self.config.link_osc8 and
        mouse_mods.equal(input.ctrlOrSuper(.{})))
    hyperlink: {
        const rac = mouse_pin.rowAndCell();
        const cell = rac.cell;
        if (!cell.hyperlink) break :hyperlink;
        const sel = terminal.Selection.init(mouse_pin, mouse_pin, false);
        return .{ .action = ._open_osc8, .selection = sel };
    }

    // Fall back to configured links
    return try self.linkAtPin(mouse_pin, mouse_mods);
}

test "Surface: link-osc8 = false finds no OSC 8 link, only the text's own" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var config = try configpkg.Config.default(alloc);
    defer config.deinit();
    var derived = try DerivedConfig.init(alloc, &config);
    defer derived.deinit();

    // Only what linkAtPos reads is set. Hover, Ctrl+click, the context menu
    // and copy_url_to_clipboard all find links through it.
    const surface = try alloc.create(Surface);
    defer alloc.destroy(surface);
    @memset(std.mem.asBytes(surface), 0);
    surface.alloc = alloc;
    surface.config.links = derived.links;
    surface.mouse.mods = input.ctrlOrSuper(.{});
    surface.size = .{
        .screen = .{ .width = 400, .height = 20 },
        .cell = .{ .width = 10, .height = 10 },
        .padding = .{},
    };
    surface.io.terminal = try .init(std.testing.io, alloc, .{ .cols = 40, .rows = 2 });
    defer surface.io.terminal.deinit(alloc);
    surface.renderer_state.terminal = &surface.io.terminal;
    {
        var stream = surface.io.terminal.vtStream();
        defer stream.deinit();
        stream.nextSlice("\x1b]8;;https://example.com/hidden\x1b\\click here\x1b]8;;\x1b\\\r\n");
        stream.nextSlice("\x1b]8;;https://example.com/hidden\x1b\\https://example.com/shown\x1b]8;;\x1b\\");
    }
    const at = struct {
        fn row(y: f32) apprt.CursorPos {
            return .{ .x = 25, .y = y * 10 + 5 };
        }
    };

    surface.config.link_osc8 = true;
    for ([_]f32{ 0, 1 }) |y| {
        const link = try surface.linkAtPos(at.row(y)) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(input.Link.Action._open_osc8, link.action);
    }

    surface.config.link_osc8 = false;
    try testing.expect(try surface.linkAtPos(at.row(0)) == null);
    // Text that is itself a URL is still that URL, never the hidden target.
    const link = try surface.linkAtPos(at.row(1)) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(input.Link.Action.open, link.action);
    const text = try surface.io.terminal.screens.active.selectionString(alloc, .{ .sel = link.selection, .trim = false });
    defer alloc.free(text);
    try testing.expectEqualStrings("https://example.com/shown", text);
}

/// Detects if a link is present at the given pin.
///
/// If mouse mods is null then mouse mod requirements are ignored (all
/// configured links are checked).
///
/// Requires the renderer state mutex is held.
fn linkAtPin(
    self: *Surface,
    mouse_pin: terminal.Pin,
    mouse_mods: ?input.Mods,
) !?Link {
    if (self.config.links.len == 0) return null;

    const screen: *terminal.Screen = self.renderer_state.terminal.screens.active;
    const line = screen.selectLine(.{
        .pin = mouse_pin,
        .whitespace = null,
        // Respect semantic prompt boundaries so link/path matching doesn't
        // merge shell prompt content with the text beside it.
        .semantic_prompt_boundary = true,
    }) orelse return null;

    const strmap = try screen.selectionStringMap(self.alloc, .{
        .sel = line,
        .trim = false,
    });
    defer strmap.deinit(self.alloc);

    for (self.config.links) |link| {
        // Skip highlight/mods check when mouse_mods is null (double-click mode)
        if (mouse_mods) |mods| switch (link.highlight) {
            .always, .hover => {},
            .always_mods, .hover_mods => |v| if (!v.equal(mods)) continue,
        };

        var it = strmap.searchIterator(link.regex);
        while (true) {
            var match = (try it.next()) orelse break;
            defer match.deinit();
            const sel = match.selection();
            if (!sel.contains(screen, mouse_pin)) continue;
            return .{
                .action = link.action,
                .selection = sel,
            };
        }
    }

    return null;
}

test "Surface: a link does not run from a prompt into the command after it" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var config = try configpkg.Config.default(alloc);
    defer config.deinit();
    var derived = try DerivedConfig.init(alloc, &config);
    defer derived.deinit();

    // Only what linkAtPin reads is set.
    const surface = try alloc.create(Surface);
    defer alloc.destroy(surface);
    @memset(std.mem.asBytes(surface), 0);
    surface.alloc = alloc;
    surface.config.links = derived.links;
    surface.io.terminal = try .init(std.testing.io, alloc, .{ .cols = 40, .rows = 3 });
    defer surface.io.terminal.deinit(alloc);
    surface.renderer_state.terminal = &surface.io.terminal;
    {
        // Ubuntu's default bash prompt ends in a path, which the URL regex
        // continues across the space into the command typed after it. cmd
        // sends no C mark, so what follows stays input, URLs included.
        var stream = surface.io.terminal.vtStream();
        defer stream.deinit();
        stream.nextSlice("\x1b]133;A\x1b\\me@host:~/src$ \x1b]133;B\x1b\\ls docs\r\nsee https://example.com/a");
    }
    const Probe = struct {
        fn link(s: *Surface, x: u16, y: u16) !?[:0]const u8 {
            const screen = s.io.terminal.screens.active;
            const pin = screen.pages.pin(.{ .active = .{ .x = x, .y = y } }).?;
            const found = try s.linkAtPin(pin, null) orelse return null;
            return try screen.selectionString(testing.allocator, .{ .sel = found.selection, .trim = false });
        }
    };

    const prompt = try Probe.link(surface, 8, 0) orelse return error.TestUnexpectedResult;
    defer alloc.free(prompt);
    try testing.expectEqualStrings("~/src$", prompt);

    const command = try Probe.link(surface, 18, 0);
    defer if (command) |text| alloc.free(text);
    try testing.expectEqualStrings("", command orelse "");

    const url = try Probe.link(surface, 10, 1) orelse return error.TestUnexpectedResult;
    defer alloc.free(url);
    try testing.expectEqualStrings("https://example.com/a", url);
}

/// This returns the mouse mods to consider for link highlighting or
/// other purposes taking into account when shift is pressed for releasing
/// the mouse from capture.
///
/// The renderer state mutex must be held.
fn mouseModsWithCapture(self: *Surface, mods: input.Mods) input.Mods {
    // In any of these scenarios, whatever mods are set (even shift)
    // are preserved.
    if (self.io.terminal.flags.mouse_event == .none) return mods;
    if (!mods.shift) return mods;
    if (self.mouseShiftCapture(false)) return mods;

    // We have mouse capture, shift set, and we're not allowed to capture
    // shift, so we can clear shift.
    var final = mods;
    final.shift = false;
    return final;
}

/// A link's target, copied out of the terminal by `linkAtLocked` for
/// `processLinks` to open once the renderer state mutex is released.
const OpenLink = struct {
    action: input.Link.Action,
    target: [:0]const u8,

    fn deinit(self: OpenLink, alloc: Allocator) void {
        alloc.free(self.target);
    }
};

/// Resolve the link under the given position, if any, and copy its target
/// out of the terminal: the IO thread prunes and reuses the pages it lives
/// in, and an OSC 8 URI is a slice of page memory.
///
/// Requires the renderer state mutex held.
fn linkAtLocked(self: *Surface, pos: apprt.CursorPos) !?OpenLink {
    self.renderer_state.mutex.assertHeld();
    const link = try self.linkAtPos(pos) orelse return null;
    const target: [:0]const u8 = switch (link.action) {
        .open => try self.io.terminal.screens.active.selectionString(self.alloc, .{
            .sel = link.selection,
            .trim = false,
        }),

        // The URI is a slice of page memory, so it must be copied.
        ._open_osc8 => try self.alloc.dupeSentinel(u8, self.osc8URI(link.selection.start()) orelse {
            log.warn("failed to get URI for OSC8 hyperlink", .{});
            return null;
        }, 0),
    };
    return .{ .action = link.action, .target = target };
}

/// Invoke the action of a link that `linkAtLocked` copied.
///
/// Takes no lock itself, and must be called without the renderer state
/// mutex held: link text takes the mutex to read the pwd
/// (`openLinkText`), and the opener must never run under it. On Win32 the
/// opener (`App.openLink`) checks the target, may ask in the confirm
/// overlay, and leaves the open itself to the message loop
/// (`App.deferShellRequest`), because ShellExecuteW pumps messages.
fn processLinks(self: *Surface, link: OpenLink) !void {
    switch (link.action) {
        .open => try self.openLinkText(link.target),
        ._open_osc8 => try self.openUrl(.{ .kind = .osc8, .url = link.target }),
    }
}

/// A test's stand-in for the apprt's opener: when set, `openUrl` hands it
/// the action and opens nothing.
var test_open_url: ?*const fn (*Surface, apprt.action.OpenUrl) anyerror!void = null;

fn openUrl(
    self: *Surface,
    action: apprt.action.OpenUrl,
) !void {
    if (comptime builtin.is_test) {
        if (test_open_url) |open| return open(self, action);
    }

    // If the apprt handles it then we're done.
    if (try self.rt_app.performAction(
        .{ .surface = self },
        .open_url,
        action,
    )) return;

    // apprt didn't handle it, fallback to our simple cross-platform
    // URL opener. We log a warning because we want well-behaved
    // apprts to handle this themselves.
    log.warn("apprt did not handle open URL action, falling back to default opener", .{});
    try internal_os.open(
        action.kind,
        action.url,
    );
}

/// Return the URI for an OSC8 hyperlink at the given position or null
/// if there is no hyperlink.
fn osc8URI(self: *Surface, pin: terminal.Pin) ?[]const u8 {
    _ = self;
    const page = pin.node.page();
    const cell = pin.rowAndCell().cell;
    const link_id = page.lookupHyperlink(cell) orelse return null;
    const entry = page.hyperlink_set.get(page.memory, link_id);
    return entry.uri.slice(page.memory);
}

pub fn mousePressureCallback(
    self: *Surface,
    stage: input.MousePressureStage,
    pressure: f64,
) !void {
    // Crash metadata in case we crash in here
    crash.sentry.thread_state = self.crashThreadState();
    defer crash.sentry.thread_state = null;

    // We don't currently use the pressure value for anything. In the
    // future, we could report this to applications using new mouse
    // events or utilize it for some custom UI.
    _ = pressure;

    // If the pressure stage is the same as what we already have do nothing
    if (self.mouse.pressure_stage == stage) return;

    // Update our pressure stage.
    self.mouse.pressure_stage = stage;

    // If our left mouse button is pressed and we're entering a deep
    // click then we want to start a selection. We treat this as a
    // word selection since that is typical macOS behavior.
    const left_idx = @backingInt(input.MouseButton.left);
    if (self.mouse.click_state[left_idx] == .press and
        stage == .deep)
    select: {
        self.renderer_state.mutex.lockUncancelable();
        defer self.renderer_state.mutex.unlock();

        // This should always be set in this state but we don't want
        // to handle state inconsistency here.
        const pin = self.mouse.activeLeftClickPin(&self.io.terminal.screens) orelse break :select;
        const sel = self.io.terminal.screens.active.selectWord(
            pin.*,
            self.config.selection_word_chars,
        ) orelse break :select;
        try self.setSelection(sel);
        try self.queueRender();
    }
}

/// Cursor position callback.
///
/// Send negative x or y values to indicate the cursor is outside the
/// viewport. The magnitude of the negative values are meaningless;
/// they are only used to indicate the cursor is outside the viewport.
/// It's important to do this to ensure hover states are cleared.
///
/// The mods parameter is optional because some apprts do not provide
/// modifier information on cursor position events. If mods is null then
/// we'll use the last known mods. This is usually accurate since mod events
/// will trigger key press events but on some platforms we don't get them.
/// For example, on macOS, unfocused surfaces don't receive key events but
/// do receive mouse events so we have to rely on updated mods.
pub fn cursorPosCallback(
    self: *Surface,
    pos: apprt.CursorPos,
    mods: ?input.Mods,
) !void {
    // Crash metadata in case we crash in here
    crash.sentry.thread_state = self.crashThreadState();
    defer crash.sentry.thread_state = null;

    // log.debug("cursor pos x={} y={} mods={?}", .{ pos.x, pos.y, mods });

    // If the position is negative, it is outside our viewport and
    // we need to clear any hover states.
    if (pos.x < 0 or pos.y < 0) {
        // Reset our hyperlink state
        self.mouse.link_point = null;
        if (self.mouse.over_link) {
            self.mouse.over_link = false;
            _ = try self.rt_app.performAction(
                .{ .surface = self },
                .mouse_shape,
                self.io.terminal.mouse_shape,
            );
            _ = try self.rt_app.performAction(
                .{ .surface = self },
                .mouse_over_link,
                .{ .url = "" },
            );
            try self.queueRender();
        }

        self.renderer_state.mutex.lockUncancelable();
        defer self.renderer_state.mutex.unlock();

        // No mouse point so we don't highlight links
        self.renderer_state.mouse.point = null;

        // Mark the link's row as dirty, but continue with updating the
        // mouse state below so we can scroll when our position is negative.
        self.renderer_state.terminal.screens.active.dirty.hyperlink_hover = true;
    }

    // Always show the mouse again if it is hidden
    if (self.mouse.hidden) self.showMouse();

    // Update our modifiers if they changed
    if (mods) |v| self.modsChanged(v);

    // The mouse position in the viewport
    const pos_vp = self.posToViewport(pos.x, pos.y);

    // We always reset the over link status because it will be reprocessed
    // below. But we need the old value to know if we need to undo mouse
    // shape changes.
    const over_link = self.mouse.over_link;
    self.mouse.over_link = false;

    // We are reading/writing state for the remainder
    self.renderer_state.mutex.lockUncancelable();
    defer self.renderer_state.mutex.unlock();

    // Stop selection scrolling when inside the viewport, but only when
    // selection scrolling is active.
    if (self.selectionScrollDelta(pos.y) == null and self.selection_scroll_active) {
        self.queueIo(
            .{ .selection_scroll = false },
            .locked,
        );
    }

    // Update our mouse state. We set this to null initially because we only
    // want to set it when we're not selecting or doing any other mouse
    // event.
    self.renderer_state.mouse.point = null;

    // If we have an inspector, we need to always record position information
    if (self.inspector) |insp| {
        insp.mouse.last_xpos = pos.x;
        insp.mouse.last_ypos = pos.y;

        const screen: *terminal.Screen = self.renderer_state.terminal.screens.active;
        insp.mouse.last_point = screen.pages.pin(.{ .viewport = .{
            .x = pos_vp.x,
            .y = pos_vp.y,
        } });
        try self.queueRender();
    }

    // Handle link hovering
    // We refresh links when
    // 1. we were previously over a link
    // OR
    // 2. the cursor position has changed (either we have no previous state, or the state has
    //    changed)
    // AND
    // 1. mouse reporting is off
    // OR
    // 2. mouse reporting is on and we are not reporting shift to the terminal
    if ((over_link or
        self.mouse.link_point == null or
        (self.mouse.link_point != null and !self.mouse.link_point.?.eql(pos_vp))) and
        (self.io.terminal.flags.mouse_event == .none or
            (self.mouse.mods.shift and !self.mouseShiftCapture(false))))
    {
        // If we were previously over a link, we always update. We do this so that if the text
        // changed underneath us, even if the mouse didn't move, we update the URL hints and state
        try self.mouseRefreshLinks(pos, pos_vp, over_link);
    }

    // Do a mouse report
    if (self.isMouseReporting()) report: {
        // Shift overrides mouse "grabbing" in the window, taken from Kitty.
        // This only applies if there is a mouse button pressed so that
        // movement reports are not affected.
        if (self.mouse.mods.shift and !self.mouseShiftCapture(false)) {
            for (self.mouse.click_state) |state| {
                if (state != .release) break :report;
            }
        }

        // We use the first mouse button we find pressed in order to report
        // since the spec (afaict) does not say...
        const button: ?input.MouseButton = button: for (self.mouse.click_state, 0..) |state, i| {
            if (state == .press)
                break :button @fromBackingInt(@intCast(i));
        } else null;

        self.mouseReport(button, .motion, self.mouse.mods, pos);

        // If we're doing mouse motion tracking, we do not support text
        // selection.
        return;
    }

    // Handle cursor position for text selection
    if (self.mouse.click_state[@backingInt(input.MouseButton.left)] == .press) select: {
        // Left click pressed but count zero can happen if mouse reporting is on.
        // In this scenario, we mark the click state because we need that to
        // properly make some mouse reports, but we don't keep track of the
        // count because we don't want to handle selection.
        if (self.mouse.left_click_count == 0) break :select;

        // If our left-click pin no longer belongs to the active screen then we
        // don't process this. We don't invalidate our pin or mouse state
        // because if the same screen switches back then we can continue our
        // selection.
        const t: *terminal.Terminal = self.renderer_state.terminal;
        if (self.mouse.activeLeftClickPin(&t.screens) == null) break :select;

        // All roads lead to requiring a re-render at this point.
        try self.queueRender();

        // If the mouse is outside the viewport and we have the left
        // mouse button pressed then we need to start the scroll timer.
        if (self.selectionScrollDelta(pos.y) != null and
            !self.selection_scroll_active)
        {
            self.queueIo(
                .{ .selection_scroll = true },
                .locked,
            );
        }

        // Convert to points
        const screen: *terminal.Screen = t.screens.active;
        const pin = screen.pages.pin(.{
            .viewport = .{
                .x = pos_vp.x,
                .y = pos_vp.y,
            },
        }) orelse {
            if (comptime std.debug.runtime_safety) unreachable;
            return;
        };

        try self.dragLeftClick(pin, pos.x);

        return;
    }
}

/// Handle dragging depending on click count, which must not be zero.
fn dragLeftClick(
    self: *Surface,
    drag_pin: terminal.Pin,
    drag_x: f64,
) !void {
    switch (self.mouse.left_click_count) {
        1 => try self.dragLeftClickSingle(drag_pin, drag_x),
        2 => try self.dragLeftClickDouble(drag_pin),
        3 => try self.dragLeftClickTriple(drag_pin),
        else => unreachable,
    }
}

/// Double-click dragging moves the selection one "word" at a time.
fn dragLeftClickDouble(
    self: *Surface,
    drag_pin: terminal.Pin,
) !void {
    const screen: *terminal.Screen = self.io.terminal.screens.active;
    const click_pin = (self.mouse.activeLeftClickPin(&self.io.terminal.screens) orelse return).*;

    // Get the word closest to our starting click.
    const word_start = screen.selectWordBetween(
        click_pin,
        drag_pin,
        self.config.selection_word_chars,
    ) orelse {
        try self.setSelection(null);
        return;
    };

    // Get the word closest to our current point.
    const word_current = screen.selectWordBetween(
        drag_pin,
        click_pin,
        self.config.selection_word_chars,
    ) orelse {
        try self.setSelection(null);
        return;
    };

    // If our current mouse position is before the starting position,
    // then the selection start is the word nearest our current position.
    if (drag_pin.before(click_pin)) {
        try self.setSelection(terminal.Selection.init(
            word_current.start(),
            word_start.end(),
            false,
        ));
    } else {
        try self.setSelection(terminal.Selection.init(
            word_start.start(),
            word_current.end(),
            false,
        ));
    }
}

/// Triple-click dragging moves the selection one "line" at a time.
fn dragLeftClickTriple(
    self: *Surface,
    drag_pin: terminal.Pin,
) !void {
    const screen: *terminal.Screen = self.io.terminal.screens.active;
    const click_pin = (self.mouse.activeLeftClickPin(&self.io.terminal.screens) orelse return).*;

    // A blank line is still a valid endpoint for a line-wise drag.
    const line = screen.selectLine(.{ .pin = drag_pin }) orelse
        screen.selectLine(.{ .pin = drag_pin, .whitespace = null }) orelse
        return;

    // Get the selection under our click point. We first try to trim
    // whitespace if we've selected a word. But if no word exists then
    // we select the blank line.
    const sel_ = screen.selectLine(.{ .pin = click_pin }) orelse
        screen.selectLine(.{ .pin = click_pin, .whitespace = null });

    var sel = sel_ orelse return;
    if (drag_pin.before(click_pin)) {
        sel.startPtr().* = line.start();
    } else {
        sel.endPtr().* = line.end();
    }
    try self.setSelection(sel);
}

fn dragLeftClickSingle(
    self: *Surface,
    drag_pin: terminal.Pin,
    drag_x: f64,
) !void {
    // This logic is in a separate function so that it can be unit tested.
    const click_pin = self.mouse.activeLeftClickPin(&self.io.terminal.screens) orelse return;
    try self.setSelection(mouseSelection(
        click_pin.*,
        drag_pin,
        @intFromFloat(@max(0.0, self.mouse.left_click_xpos)),
        @intFromFloat(@max(0.0, drag_x)),
        self.mouse.mods,
        self.size,
    ));
}

/// Calculates the appropriate selection given pins and pixel x positions for
/// the click point and the drag point, as well as mouse mods and screen size.
fn mouseSelection(
    click_pin: terminal.Pin,
    drag_pin: terminal.Pin,
    click_x: u32,
    drag_x: u32,
    mods: input.Mods,
    size: rendererpkg.Size,
) ?terminal.Selection {
    // Explanation:
    //
    // # Normal selections
    //
    // ## Left-to-right selections
    // - The clicked cell is included if it was clicked to the left of its
    //   threshold point and the drag location is right of the threshold point.
    // - The cell under the cursor (the "drag cell") is included if the drag
    //   location is right of its threshold point.
    //
    // ## Right-to-left selections
    // - The clicked cell is included if it was clicked to the right of its
    //   threshold point and the drag location is left of the threshold point.
    // - The cell under the cursor (the "drag cell") is included if the drag
    //   location is left of its threshold point.
    //
    // # Rectangular selections
    //
    // Rectangular selections are handled similarly, except that
    // entire columns are considered rather than individual cells.

    // We only include cells in the selection if the threshold point lies
    // between the start and end points of the selection. A threshold of
    // 60% of the cell width was chosen empirically because it felt good.
    const threshold_point: u32 = @intFromFloat(@round(
        @as(f64, @floatFromInt(size.cell.width)) * 0.6,
    ));

    // We use this to clamp the pixel positions below.
    const max_x = size.grid().columns * size.cell.width - 1;

    // We need to know how far across in the cell the drag pos is, so
    // we subtract the padding and then take it modulo the cell width.
    const drag_x_frac = @min(max_x, drag_x -| size.padding.left) % size.cell.width;

    // We figure out the fractional part of the click x position similarly.
    const click_x_frac = @min(max_x, click_x -| size.padding.left) % size.cell.width;

    // Whether or not this is a rectangular selection.
    const rectangle_selection = SurfaceMouse.isRectangleSelectState(mods);

    // Whether the click pin and drag pin are equal.
    const same_pin = drag_pin.eql(click_pin);

    // Whether or not the end point of our selection is before the start point.
    const end_before_start = ebs: {
        if (same_pin) {
            break :ebs drag_x_frac < click_x_frac;
        }

        // Special handling for rectangular selections, we only use x position.
        if (rectangle_selection) {
            break :ebs switch (std.math.order(drag_pin.x, click_pin.x)) {
                .eq => drag_x_frac < click_x_frac,
                .lt => true,
                .gt => false,
            };
        }

        break :ebs drag_pin.before(click_pin);
    };

    // Whether or not the click pin cell
    // should be included in the selection.
    const include_click_cell = if (end_before_start)
        click_x_frac >= threshold_point
    else
        click_x_frac < threshold_point;

    // Whether or not the drag pin cell
    // should be included in the selection.
    const include_drag_cell = if (end_before_start)
        drag_x_frac < threshold_point
    else
        drag_x_frac >= threshold_point;

    // If the click cell should be included in the selection then it's the
    // start, otherwise we get the previous or next cell to it depending on
    // the type and direction of the selection.
    const start_pin =
        if (include_click_cell)
            click_pin
        else if (end_before_start)
            if (rectangle_selection)
                click_pin.leftClamp(1)
            else
                click_pin.leftWrap(1) orelse click_pin
        else if (rectangle_selection)
            click_pin.rightClamp(1)
        else
            click_pin.rightWrap(1) orelse click_pin;

    // Likewise for the end pin with the drag cell.
    const end_pin =
        if (include_drag_cell)
            drag_pin
        else if (end_before_start)
            if (rectangle_selection)
                drag_pin.rightClamp(1)
            else
                drag_pin.rightWrap(1) orelse drag_pin
        else if (rectangle_selection)
            drag_pin.leftClamp(1)
        else
            drag_pin.leftWrap(1) orelse drag_pin;

    // If the click cell is the same as the drag cell and the click cell
    // shouldn't be included, or if the cells are adjacent such that the
    // start or end pin becomes the other cell, and that cell should not
    // be included, then we have no selection, so we set it to null.
    //
    // If in rectangular selection mode, we compare columns as well.
    //
    // TODO(qwerasd): this can/should probably be refactored, it's a bit
    //                repetitive and does excess work in rectangle mode.
    if ((!include_click_cell and same_pin) or
        (!include_click_cell and rectangle_selection and click_pin.x == drag_pin.x) or
        (!include_click_cell and end_pin.eql(click_pin)) or
        (!include_click_cell and rectangle_selection and end_pin.x == click_pin.x) or
        (!include_drag_cell and start_pin.eql(drag_pin)) or
        (!include_drag_cell and rectangle_selection and start_pin.x == drag_pin.x))
    {
        return null;
    }

    // TODO: Clamp selection to the screen area, don't
    //       let it extend past the last written row.

    return .init(
        start_pin,
        end_pin,
        rectangle_selection,
    );
}

/// Call to notify Ghostty that the color scheme for the terminal has
/// changed. The apprt batches configuration reload until every surface has
/// received the new conditional state.
pub fn colorSchemeCallback(self: *Surface, scheme: apprt.ColorScheme) void {
    // Crash metadata in case we crash in here
    crash.sentry.thread_state = self.crashThreadState();
    defer crash.sentry.thread_state = null;

    const new_scheme: configpkg.ConditionalState.Theme = switch (scheme) {
        .light => .light,
        .dark => .dark,
    };

    // If our scheme didn't change, then we don't do anything.
    if (self.config_conditional_state.theme == new_scheme) return;

    // Setup our conditional state which has the current color theme.
    self.config_conditional_state.theme = new_scheme;
}

pub fn posToViewport(self: Surface, xpos: f64, ypos: f64) terminal.point.Coordinate {
    // Get our grid cell
    const coord: rendererpkg.Coordinate = .{ .surface = .{ .x = xpos, .y = ypos } };
    const grid = coord.convert(.grid, self.size).grid;
    return .{ .x = grid.x, .y = grid.y };
}

/// Scroll to the bottom of the viewport, redrawing only if it moved. Every
/// caller sends input to the child, and what the child writes back wakes
/// the renderer on its own.
///
/// Precondition: the render_state mutex must be held.
fn scrollToBottom(self: *Surface) !void {
    if (self.io.terminal.screens.active.viewportIsBottom()) return;
    self.io.terminal.scrollViewport(.{ .bottom = {} });
    try self.queueRender();
}

fn hideMouse(self: *Surface) void {
    if (self.mouse.hidden) return;
    self.mouse.hidden = true;
    _ = self.rt_app.performAction(
        .{ .surface = self },
        .mouse_visibility,
        .hidden,
    ) catch |err| {
        log.warn("apprt failed to set mouse visibility err={}", .{err});
    };
}

fn showMouse(self: *Surface) void {
    if (!self.mouse.hidden) return;
    self.mouse.hidden = false;
    _ = self.rt_app.performAction(
        .{ .surface = self },
        .mouse_visibility,
        .visible,
    ) catch |err| {
        log.warn("apprt failed to set mouse visibility err={}", .{err});
    };
}

/// Perform a binding action. A binding is a keybinding. This function
/// must be called from the GUI thread.
///
/// This function returns true if the binding action was performed. This
/// may return false if the binding action is not supported or if the
/// binding action would do nothing (i.e. previous tab with no tabs).
///
/// NOTE: At the time of writing this comment, only previous/next tab
/// will ever return false. We can expand this in the future if it becomes
/// useful. We did previous/next tab so we could implement #498.
pub fn performBindingAction(self: *Surface, action: input.Binding.Action) !bool {
    // Forward app-scoped actions to the app. Some app-scoped actions are
    // special-cased here because they do some special things when performed
    // from the surface.
    if (action.scoped(.app)) |app_action| {
        switch (app_action) {
            .new_window => try self.app.newWindow(
                self.rt_app,
                .{ .parent = self },
            ),

            .launch_layout => |name| return try self.rt_app.performAction(
                .app,
                .launch_layout,
                .{ .name = name },
            ),

            .new_window_elevated => |profile_key| try self.app.newWindowElevated(
                self.rt_app,
                self,
                profile_key,
            ),

            // Send the result back to the window that ran the command.
            .check_for_updates => return try self.rt_app.performAction(
                .{ .surface = self },
                .check_for_updates,
                {},
            ),

            // Undo and redo both support both surface and app targeting.
            // If we are triggering on a surface then we perform the
            // action with the surface target.
            .undo => return try self.rt_app.performAction(
                .{ .surface = self },
                .undo,
                {},
            ),

            .redo => return try self.rt_app.performAction(
                .{ .surface = self },
                .redo,
                {},
            ),

            else => try self.app.performAction(
                self.rt_app,
                action.scoped(.app).?,
            ),
        }
        return true;
    }

    switch (action.scoped(.surface).?) {
        .save_layout => |name| return try self.rt_app.performAction(
            .{ .surface = self },
            .save_layout,
            .{ .name = name },
        ),

        .prompt_save_layout => return try self.rt_app.performAction(
            .{ .surface = self },
            .prompt_save_layout,
            {},
        ),

        .csi, .esc => |data| {
            // We need to send the CSI/ESC sequence as a single write request.
            // If you split it across two then the shell can interpret it
            // as two literals.
            var buf: [128]u8 = undefined;
            const full_data = switch (action) {
                .csi => try std.mem.print(&buf, "\x1b[{s}", .{data}),
                .esc => try std.mem.print(&buf, "\x1b{s}", .{data}),
                else => unreachable,
            };
            self.queueIo(try termio.Message.writeReq(
                self.alloc,
                full_data,
            ), .unlocked);

            // CSI/ESC triggers a scroll.
            {
                self.renderer_state.mutex.lockUncancelable();
                defer self.renderer_state.mutex.unlock();
                self.scrollToBottom() catch |err| {
                    log.warn("error scrolling to bottom err={}", .{err});
                };
            }
        },

        .text => |data| {
            var stack_buf: [256]u8 = undefined;
            var stack: std.heap.BufferFirstAllocator = .init(&stack_buf, self.alloc);
            const alloc = stack.allocator();
            const buf = try alloc.alloc(u8, data.len);
            defer alloc.free(buf);
            const text = configpkg.string.parse(buf, data) catch |err| {
                log.warn(
                    "error parsing text binding text={s} err={}",
                    .{ data, err },
                );
                return true;
            };
            self.queueIo(try termio.Message.writeReq(
                self.alloc,
                text,
            ), .unlocked);

            // Text triggers a scroll.
            {
                self.renderer_state.mutex.lockUncancelable();
                defer self.renderer_state.mutex.unlock();
                self.scrollToBottom() catch |err| {
                    log.warn("error scrolling to bottom err={}", .{err});
                };
            }
        },

        .cursor_key => |ck| {
            // We send a different sequence depending on if we're
            // in cursor keys mode. We're in "normal" mode if cursor
            // keys mode is NOT set.
            const normal = normal: {
                self.renderer_state.mutex.lockUncancelable();
                defer self.renderer_state.mutex.unlock();

                // With the lock held, we must scroll to the bottom.
                // We always scroll to the bottom for these inputs.
                self.scrollToBottom() catch |err| {
                    log.warn("error scrolling to bottom err={}", .{err});
                };

                break :normal !self.io.terminal.modes.get(.cursor_keys);
            };

            self.queueIo(try cursorKeyWrite(self.alloc, ck, normal), .unlocked);
        },

        .reset => {
            if (comptime @hasDecl(@TypeOf(self.rt_surface.*), "captureUndoReset")) {
                self.rt_surface.captureUndoReset() catch |err| {
                    log.warn("undo capture failed for reset err={}", .{err});
                    if (comptime @hasDecl(@TypeOf(self.rt_surface.*), "invalidateRedoForSnapshotlessLocalAction")) {
                        self.rt_surface.invalidateRedoForSnapshotlessLocalAction();
                    }
                };
            }
            {
                self.renderer_state.mutex.lockUncancelable();
                defer self.renderer_state.mutex.unlock();
                // The pty does not see this reset; it keeps the Win32 input
                // mode ConPTY asked for (`StreamHandler.resetFromBinding`).
                self.io.terminal_stream.handler.resetFromBinding();
            }
            // What ESC c asks of the surface through its mailbox.
            _ = self.rt_app.performAction(
                .{ .surface = self },
                .mouse_shape,
                .text,
            ) catch |err| {
                log.warn("apprt failed to reset the mouse shape err={}", .{err});
            };
            self.programStatus(.reset);
            self.progressReport(.{ .state = .remove });
            // ConPTY's own buffer still holds the old screen and cursor.
            self.queueIo(.{ .pty_clear = .{ .keep_cursor_row = false } }, .unlocked);
        },

        .start_search => {
            // To save resources, we don't actually start a search here,
            // we just notify the apprt. The real thread will start when
            // the first needles are set.
            return try self.rt_app.performAction(
                .{ .surface = self },
                .start_search,
                .{ .needle = "" },
            );
        },

        .search_selection => {
            const selection = try self.selectionString(self.alloc) orelse return false;
            defer self.alloc.free(selection);
            return try self.rt_app.performAction(
                .{ .surface = self },
                .start_search,
                .{ .needle = selection },
            );
        },

        .end_search => return try self.endSearch(),

        .search => |text| return try self.setSearchQuery(text, .{}),

        .navigate_search => |nav| {
            const s: *Search = if (self.search) |*s| s else return false;
            s.state.send(
                .{ .select = switch (nav) {
                    .next => .next,
                    .previous => .prev,
                } },
            );
        },

        .copy_to_clipboard => |format| {
            const copied = copied: {
                self.renderer_state.mutex.lockUncancelable();
                defer self.renderer_state.mutex.unlock();

                if (self.copy_mode_active and
                    !try self.ensureCopyModeSelectionLocked())
                {
                    break :copied false;
                }
                const sel = self.io.terminal.screens.active.selection orelse break :copied false;
                const clipboard_written = try self.copySelectionToClipboards(
                    sel,
                    &.{.standard},
                    format,
                );
                if (!clipboard_written) break :copied false;

                // Clear the selection if configured to do so.
                if (self.config.selection_clear_on_copy) {
                    if (self.setSelection(null)) {
                        self.queueRender() catch |err| {
                            log.warn("failed to queue render after clear selection err={}", .{err});
                        };
                    } else |err| {
                        log.warn("failed to clear selection after copy err={}", .{err});
                    }
                }

                break :copied true;
            };
            if (!copied) return false;
            defer self.notifyCopied("Copied selection to clipboard");

            // Copy mode promises copy-and-exit, but only after the clipboard
            // write above succeeds. Keeping this in the action avoids an
            // unconditional chained toggle after a clipboard failure.
            if (self.copy_mode_active) _ = try self.toggleCopyMode();
            return true;
        },

        .copy_last_command_output => {
            // Runs after the unlock below.
            var copied = false;
            defer if (copied) self.notifyCopied("Copied last command output to clipboard");

            self.renderer_state.mutex.lockUncancelable();
            defer self.renderer_state.mutex.unlock();

            const output = try self.io.terminal.screens.active.lastCommandOutputString(
                self.alloc,
            ) orelse {
                log.info(
                    "copy last command output ignored: no complete OSC 133 C/D region is available",
                    .{},
                );
                return true;
            };
            defer self.alloc.free(output);

            if (output.len == 0) {
                log.info(
                    "copy last command output ignored: the completed command produced no output",
                    .{},
                );
                return true;
            }

            self.rt_surface.setClipboard(.standard, &.{.{
                .mime = "text/plain",
                .data = output,
            }}, false) catch |err| {
                log.err("error copying last command output err={}", .{err});
                return false;
            };
            copied = true;
            return true;
        },

        .insert_last_command => {
            const command = command: {
                self.renderer_state.mutex.lockUncancelable();
                defer self.renderer_state.mutex.unlock();

                // Never type into an alternate-screen program (a TUI) and
                // never type while a command is still running: in both cases
                // the bytes would land somewhere the user did not intend.
                if (self.io.terminal.screens.active_key != .primary) {
                    log.info(
                        "insert last command ignored: the alternate screen is active",
                        .{},
                    );
                    return true;
                }
                if (self.io.terminal.screens.active.semanticPromptCommandRunning()) {
                    log.info(
                        "insert last command ignored: a command is still running",
                        .{},
                    );
                    return true;
                }

                // Only write into something that has told us it is reading a
                // line of input. "No command is running" is not enough on its
                // own: a child that emits OSC 133;A without a following B
                // clears the running flag while still owning the pty, and we
                // would type into that child instead of a shell prompt. The
                // mark is also consumed the moment we write a submission
                // (`queueIo`), because an A/B-only shell such as the cmd.exe
                // PROMPT integration emits nothing between Enter and the next
                // prompt, and a B that survived our own Enter proves nothing.
                if (!self.io.terminal.screens.active.semanticPromptInputPending()) {
                    log.info(
                        "insert last command ignored: no OSC 133;B input mark is outstanding",
                        .{},
                    );
                    return true;
                }

                break :command try self.io.terminal.screens.active.lastCommandString(
                    self.alloc,
                );
            } orelse {
                log.info(
                    "insert last command ignored: no recoverable complete OSC 133 B/C region is available",
                    .{},
                );
                return true;
            };
            defer self.alloc.free(command);

            if (!insertCommandIsSafe(command)) {
                log.info(
                    "insert last command ignored: recovered command is empty, multiline, invalid UTF-8, or contains control characters",
                    .{},
                );
                return true;
            }

            // Deliberately no trailing carriage return. OSC 133 marks carry no
            // provenance: every byte the terminal sees is written by the child
            // PTY, so any program that can print can also forge a complete
            // A/B/C/D lifecycle around text of its choosing and have it
            // retained as "the last command". Submitting that text on a single
            // keypress would turn "display untrusted output" into "execute
            // attacker-chosen command". We hand the text to the shell's line
            // editor through the same encoder clipboard pastes use — bracketed
            // when the terminal asked for it — and let the user read it and
            // press Enter themselves.
            self.completeClipboardPaste(command, false) catch |err| switch (err) {
                error.UnsafePaste => {
                    log.info(
                        "insert last command ignored: recovered command failed paste protection",
                        .{},
                    );
                    return true;
                },
                else => return err,
            };

            return true;
        },

        .copy_url_to_clipboard => {
            // If the mouse isn't over a link, nothing we can do.
            if (!self.mouse.over_link) return false;
            const pos = try self.rt_surface.getCursorPos();

            self.renderer_state.mutex.lockUncancelable();
            defer self.renderer_state.mutex.unlock();
            if (try self.linkAtPos(pos)) |link_info| {
                const url_text = switch (link_info.action) {
                    .open => url_text: {
                        // For regex links, get the text from selection
                        break :url_text (self.io.terminal.screens.active.selectionString(self.alloc, .{
                            .sel = link_info.selection,
                            .trim = self.config.clipboard_trim_trailing_spaces,
                        })) catch |err| {
                            log.err("error reading url string err={}", .{err});
                            return false;
                        };
                    },

                    ._open_osc8 => url_text: {
                        // For OSC8 links, get the URI directly from hyperlink data
                        const uri = self.osc8URI(link_info.selection.start()) orelse {
                            log.warn("failed to get URI for OSC8 hyperlink", .{});
                            return false;
                        };
                        break :url_text try self.alloc.dupeSentinel(u8, uri, 0);
                    },
                };
                defer self.alloc.free(url_text);

                self.rt_surface.setClipboard(.standard, &.{.{
                    .mime = "text/plain",
                    .data = url_text,
                }}, false) catch |err| {
                    log.err("error copying url to clipboard err={}", .{err});
                    return false;
                };

                return true;
            }

            return false;
        },

        .copy_title_to_clipboard => return try self.rt_app.performAction(
            .{ .surface = self },
            .copy_title_to_clipboard,
            {},
        ),

        .paste_from_clipboard => return (try self.startClipboardRequest(
            .standard,
            .{ .paste = .standard },
        )) == .started,

        .paste_from_selection => return (try self.startClipboardRequest(
            .selection,
            .{ .paste = .selection },
        )) == .started,

        .increase_font_size => |delta| {
            // Max delta is somewhat arbitrary.
            const clamped_delta = @max(0, @min(255, delta));

            log.debug("increase font size={}", .{clamped_delta});

            // Max point size is somewhat arbitrary.
            var size = self.font_size;
            size.points = @min(size.points + clamped_delta, 255);
            try self.setFontSize(size, .zoom);
        },

        .decrease_font_size => |delta| {
            // Max delta is somewhat arbitrary.
            const clamped_delta = @max(0, @min(255, delta));

            log.debug("decrease font size={}", .{clamped_delta});

            var size = self.font_size;
            size.points = @max(1, size.points - clamped_delta);
            try self.setFontSize(size, .zoom);
        },

        .reset_font_size => {
            log.debug("reset font size", .{});

            var size = self.font_size;
            size.points = self.config.original_font_size;
            try self.setFontSize(size, .reset);
        },

        .set_font_size => |points| {
            log.debug("set font size={d}", .{points});

            var size = self.font_size;
            size.points = std.math.clamp(points, 1.0, 255.0);
            try self.setFontSize(size, .zoom);
        },

        .prompt_surface_title => return try self.rt_app.performAction(
            .{ .surface = self },
            .prompt_title,
            .surface,
        ),

        .prompt_tab_title => return try self.rt_app.performAction(
            .{ .surface = self },
            .prompt_title,
            .tab,
        ),

        .prompt_window_title => return try self.rt_app.performAction(
            .{ .surface = self },
            .prompt_title,
            .window,
        ),

        .set_surface_title => |v| {
            const title = try self.alloc.dupeSentinel(u8, v, 0);
            defer self.alloc.free(title);
            return try self.rt_app.performAction(
                .{ .surface = self },
                .set_title,
                .{ .title = title },
            );
        },

        .set_tab_title => |v| {
            const title = try self.alloc.dupeSentinel(u8, v, 0);
            defer self.alloc.free(title);
            return try self.rt_app.performAction(
                .{ .surface = self },
                .set_tab_title,
                .{ .title = title },
            );
        },

        .set_window_title => |v| {
            const title = try self.alloc.dupeSentinel(u8, v, 0);
            defer self.alloc.free(title);
            return try self.rt_app.performAction(
                .{ .surface = self },
                .set_window_title,
                .{ .title = title },
            );
        },

        .clear_screen => {
            // This is a duplicate of some of the logic in termio.clearScreen
            // but we need to do this here so we can know the answer before
            // we send the message. If the currently active screen is on the
            // alternate screen then clear screen does nothing so we want to
            // return false so the keybind can be unconsumed.
            {
                self.renderer_state.mutex.lockUncancelable();
                defer self.renderer_state.mutex.unlock();
                if (self.io.terminal.screens.active_key == .alternate) return false;
            }

            if (comptime @hasDecl(@TypeOf(self.rt_surface.*), "captureUndoClearScreen")) {
                self.rt_surface.captureUndoClearScreen() catch |err| {
                    log.warn("undo capture failed for clear_screen err={}", .{err});
                    if (comptime @hasDecl(@TypeOf(self.rt_surface.*), "invalidateRedoForSnapshotlessLocalAction")) {
                        self.rt_surface.invalidateRedoForSnapshotlessLocalAction();
                    }
                };
            }
            self.queueIo(.{
                .clear_screen = .{ .history = true },
            }, .unlocked);
        },

        .scroll_to_top => {
            self.queueIo(.{
                .scroll_viewport = .{ .top = {} },
            }, .unlocked);
        },

        .scroll_to_bottom => {
            self.queueIo(.{
                .scroll_viewport = .{ .bottom = {} },
            }, .unlocked);
        },

        .scroll_to_row => |n| {
            {
                self.renderer_state.mutex.lockUncancelable();
                defer self.renderer_state.mutex.unlock();
                const t: *terminal.Terminal = self.renderer_state.terminal;
                t.screens.active.scroll(.{ .row = n });
            }

            try self.queueRender();
        },

        .scroll_to_selection => {
            {
                self.renderer_state.mutex.lockUncancelable();
                defer self.renderer_state.mutex.unlock();
                const sel = self.io.terminal.screens.active.selection orelse return false;
                const tl = sel.topLeft(self.io.terminal.screens.active);
                self.io.terminal.screens.active.scroll(.{ .pin = tl });
            }

            try self.queueRender();
        },

        .scroll_page_up => {
            const rows: isize = @intCast(self.size.grid().rows);
            self.queueIo(.{
                .scroll_viewport = .{ .delta = -1 * rows },
            }, .unlocked);
        },

        .scroll_page_down => {
            const rows: isize = @intCast(self.size.grid().rows);
            self.queueIo(.{
                .scroll_viewport = .{ .delta = rows },
            }, .unlocked);
        },

        .scroll_page_fractional => |fraction| {
            const rows: f32 = @floatFromInt(self.size.grid().rows);
            // A config can name any float, `nan` and `inf` included.
            const delta = std.math.lossyCast(isize, @trunc(fraction * rows));
            self.queueIo(.{
                .scroll_viewport = .{ .delta = delta },
            }, .unlocked);
        },

        .scroll_page_lines => |lines| {
            self.queueIo(.{
                .scroll_viewport = .{ .delta = lines },
            }, .unlocked);
        },

        .jump_to_prompt => |delta| {
            self.queueIo(.{
                .jump_to_prompt = @intCast(delta),
            }, .unlocked);
        },

        .write_screen_file => |v| try self.writeScreenFile(
            .screen,
            v,
        ),

        .write_scrollback_file => |v| try self.writeScreenFile(
            .history,
            v,
        ),

        .write_selection_file => |v| try self.writeScreenFile(
            .selection,
            v,
        ),

        .new_tab => return try self.rt_app.performAction(
            .{ .surface = self },
            .new_tab,
            {},
        ),

        .close_tab => |v| return try self.rt_app.performAction(
            .{ .surface = self },
            .close_tab,
            switch (v) {
                .this => .this,
                .other => .other,
                .right => .right,
            },
        ),

        inline .previous_tab,
        .next_tab,
        .last_tab,
        .goto_tab,
        => |v, tag| return try self.rt_app.performAction(
            .{ .surface = self },
            .goto_tab,
            switch (tag) {
                .previous_tab => .previous,
                .next_tab => .next,
                .last_tab => .last,
                .goto_tab => @fromBackingInt(@intCast(v)),
                else => comptime unreachable,
            },
        ),

        .move_tab => |position| return try self.rt_app.performAction(
            .{ .surface = self },
            .move_tab,
            .{ .amount = position },
        ),

        .move_tab_to_new_window => return try self.rt_app.performAction(
            .{ .surface = self },
            .move_tab_to_new_window,
            {},
        ),

        .new_split => |direction| return try self.rt_app.performAction(
            .{ .surface = self },
            .new_split,
            switch (direction) {
                .right => .right,
                .left => .left,
                .down => .down,
                .up => .up,
                .auto => if (self.size.screen.width > self.size.screen.height)
                    .right
                else
                    .down,
            },
        ),

        .goto_split => |direction| return try self.rt_app.performAction(
            .{ .surface = self },
            .goto_split,
            switch (direction) {
                inline else => |tag| @field(
                    apprt.action.GotoSplit,
                    @tagName(tag),
                ),
            },
        ),

        .goto_window => |direction| return try self.rt_app.performAction(
            .{ .surface = self },
            .goto_window,
            switch (direction) {
                .previous => .previous,
                .next => .next,
            },
        ),

        .goto_attention => return try self.rt_app.performAction(
            .{ .surface = self },
            .goto_attention,
            {},
        ),

        .cycle_focus_region => |direction| return try self.rt_app.performAction(
            .{ .surface = self },
            .cycle_focus_region,
            switch (direction) {
                .previous => .previous,
                .next => .next,
            },
        ),

        .resize_split => |value| return try self.rt_app.performAction(
            .{ .surface = self },
            .resize_split,
            .{
                .amount = value[1],
                .direction = switch (value[0]) {
                    inline else => |tag| @field(
                        apprt.action.ResizeSplit.Direction,
                        @tagName(tag),
                    ),
                },
            },
        ),

        .equalize_splits => return try self.rt_app.performAction(
            .{ .surface = self },
            .equalize_splits,
            {},
        ),

        .toggle_split_zoom => return try self.rt_app.performAction(
            .{ .surface = self },
            .toggle_split_zoom,
            {},
        ),

        .toggle_readonly => {
            self.readonly = !self.readonly;
            _ = try self.rt_app.performAction(
                .{ .surface = self },
                .readonly,
                if (self.readonly) .on else .off,
            );
            return true;
        },

        .reset_window_size => return try self.rt_app.performAction(
            .{ .surface = self },
            .reset_window_size,
            {},
        ),

        .toggle_maximize => return try self.rt_app.performAction(
            .{ .surface = self },
            .toggle_maximize,
            {},
        ),

        .toggle_fullscreen => return try self.rt_app.performAction(
            .{ .surface = self },
            .toggle_fullscreen,
            .native,
        ),

        .toggle_window_decorations => return try self.rt_app.performAction(
            .{ .surface = self },
            .toggle_window_decorations,
            {},
        ),

        .toggle_tab_overview => return try self.rt_app.performAction(
            .{ .surface = self },
            .toggle_tab_overview,
            {},
        ),

        .toggle_window_float_on_top => return try self.rt_app.performAction(
            .{ .surface = self },
            .float_window,
            .toggle,
        ),

        .toggle_secure_input => return try self.rt_app.performAction(
            .{ .surface = self },
            .secure_input,
            .toggle,
        ),

        .toggle_mouse_reporting => {
            self.config.mouse_reporting = !self.config.mouse_reporting;
            log.debug("mouse reporting toggled: {}", .{self.config.mouse_reporting});
        },

        .toggle_command_palette => return try self.rt_app.performAction(
            .{ .surface = self },
            .toggle_command_palette,
            {},
        ),

        .toggle_quick_select => return try self.rt_app.performAction(
            .{ .surface = self },
            .toggle_quick_select,
            {},
        ),

        .toggle_copy_mode => return try self.toggleCopyMode(),

        .toggle_background_opacity => return try self.rt_app.performAction(
            .{ .surface = self },
            .toggle_background_opacity,
            {},
        ),

        .show_on_screen_keyboard => return try self.rt_app.performAction(
            .{ .surface = self },
            .show_on_screen_keyboard,
            {},
        ),

        .select_all => {
            // Runs after the unlock below.
            var copied = false;
            defer if (copied) self.notifyCopied("Copied selection to clipboard");

            self.renderer_state.mutex.lockUncancelable();
            defer self.renderer_state.mutex.unlock();

            const sel = self.io.terminal.screens.active.selectAll();
            if (sel) |s| {
                // The program may have switched screens in copy mode, whose
                // selection then moves to this one.
                if (self.copy_mode_active) _ = try self.ensureCopyModeSelectionLocked();
                copied = try self.setSelectionAndCopy(s);
                try self.queueRender();
            }
        },

        .inspector => |mode| return try self.rt_app.performAction(
            .{ .surface = self },
            .inspector,
            switch (mode) {
                inline else => |tag| @field(
                    apprt.action.Inspector,
                    @tagName(tag),
                ),
            },
        ),

        .close_surface => self.close(),

        .close_window => return try self.rt_app.performAction(
            .{ .surface = self },
            .close_window,
            {},
        ),

        inline .activate_key_table,
        .activate_key_table_once,
        => |name, tag| {
            // `copy_mode` owns selection and lifecycle state in addition to
            // its key table. Route direct user activation through the same
            // entry path as `toggle_copy_mode`; once that path sets the flag,
            // its internal activation recurses here and performs the push.
            if (std.mem.eql(u8, name, copy_mode_table_name) and
                !self.copy_mode_active)
            {
                // Copy mode is an explicit modal lifecycle, so silently
                // converting one-shot activation into a persistent mode would
                // violate the requested key-table semantics. Users should
                // bind `toggle_copy_mode` (or persistent activation) instead.
                if (tag == .activate_key_table_once) return false;
                return try self.startCopyMode();
            }

            // Look up the table in our config
            const set = self.config.keybind.tables.getPtr(name) orelse {
                log.debug("key table not found: {s}", .{name});
                return false;
            };

            // If this is the same table as is currently active, then
            // do nothing.
            if (self.keyboard.table_stack.items.len > 0) {
                const items = self.keyboard.table_stack.items;
                const active = items[items.len - 1].set;
                if (active == set) {
                    log.debug("ignoring duplicate activate table: {s}", .{name});
                    return false;
                }
            }

            // If we're already at the max, ignore it.
            if (self.keyboard.table_stack.items.len >= max_active_key_tables) {
                log.info(
                    "ignoring activate table, max depth reached: {s}",
                    .{name},
                );
                return false;
            }

            // Add the table to the stack.
            try self.keyboard.table_stack.append(self.alloc, .{
                .set = set,
                .once = tag == .activate_key_table_once,
            });

            // Notify the UI.
            _ = self.rt_app.performAction(
                .{ .surface = self },
                .key_table,
                .{ .activate = name },
            ) catch |err| {
                log.warn(
                    "failed to notify app of key table err={}",
                    .{err},
                );
            };

            log.debug("key table activated: {s}", .{name});
        },

        .deactivate_key_table => {
            const leaving_copy_mode = self.copyModeTableIsActive();
            switch (self.keyboard.table_stack.items.len) {
                // No key table active. This does nothing.
                0 => return false,

                // Final key table active, clear our state.
                1 => self.keyboard.table_stack.clearAndFree(self.alloc),

                // Restore the prior key table. We don't free any memory in
                // this case because we assume it will be freed later when
                // we finish our key table.
                else => _ = self.keyboard.table_stack.pop(),
            }

            const copy_mode_remains = if (self.config.keybind.tables.getPtr(copy_mode_table_name)) |table|
                copyModeStackContains(self.keyboard.table_stack.items, table)
            else
                false;
            if (leaving_copy_mode and !copy_mode_remains) try self.finishCopyMode();

            // Notify the UI.
            _ = self.rt_app.performAction(
                .{ .surface = self },
                .key_table,
                .deactivate,
            ) catch |err| {
                log.warn(
                    "failed to notify app of key table err={}",
                    .{err},
                );
            };
        },

        .deactivate_all_key_tables => {
            return try self.deactivateAllKeyTables();
        },

        .end_key_sequence => {
            // End the key sequence and flush queued keys to the terminal,
            // but don't encode the key that triggered this action. This
            // will do that because leaf keys (keys with bindings) aren't
            // in the queued encoding list.
            self.endKeySequence(.flush, .retain);
        },

        .crash => |location| switch (location) {
            .main => @panic("crash binding action, crashing intentionally"),

            .render => {
                self.renderer_thread.send(.{ .crash = {} });
                self.queueRender() catch |err| {
                    // Not a big deal if this fails.
                    log.warn("failed to notify renderer of crash message err={}", .{err});
                };
            },

            .io => self.queueIo(.{ .crash = {} }, .unlocked),
        },

        .adjust_selection => |direction| {
            self.renderer_state.mutex.lockUncancelable();
            defer self.renderer_state.mutex.unlock();

            const screen: *terminal.Screen = self.io.terminal.screens.active;
            if (self.copy_mode_active and
                !try self.ensureCopyModeSelectionLocked())
            {
                return false;
            }
            const sel = if (screen.selection) |*sel| sel else {
                // If we don't have a selection we do not perform this
                // action, allowing the keybind to fall through to the
                // terminal.
                return false;
            };
            sel.adjust(screen, switch (direction) {
                .left => .left,
                .right => .right,
                .up => .up,
                .down => .down,
                .page_up => .page_up,
                .page_down => .page_down,
                .home => .home,
                .end => .end,
                .beginning_of_line => .beginning_of_line,
                .end_of_line => .end_of_line,
            });

            // If the selection endpoint is outside of the current viewpoint,
            // scroll it in to view. Note we always specifically use sel.end
            // because that is what adjust modifies.
            scroll: {
                const viewport_tl = screen.pages.getTopLeft(.viewport);
                const viewport_br = screen.pages.getBottomRight(.viewport).?;
                if (sel.end().isBetween(viewport_tl, viewport_br))
                    break :scroll;

                // Our end point is not within the viewport. If the end
                // point is after the br then we need to adjust the end so
                // that it is at the bottom right of the viewport.
                const target = if (sel.end().before(viewport_tl))
                    sel.end()
                else
                    sel.end().up(screen.pages.rows - 1) orelse sel.end();

                screen.scroll(.{ .pin = target });
            }

            // Queue a render so its shown
            screen.dirty.selection = true;
            try self.queueRender();
        },
    }

    return true;
}

pub fn endSearch(self: *Surface) !bool {
    // We only return that this was performed if we actually
    // stopped a search, but we also send the apprt end_search so
    // that GUIs can clean up stale stuff.
    const performed = self.search != null;

    if (self.search) |*s| {
        const generation = self.nextSearchGeneration();
        s.deinit();
        self.search = null;
        self.search_query_options = .{};
        self.renderer_thread.send(.{ .search_clear = generation });
    }

    // end_search goes before the cleared totals and rows, so a GUI hides
    // its search UI first and does not show (or announce) the clear as it
    // closes. Every way of ending a search comes here: the Win32 docked
    // search's own controls and the end_search binding alike.
    _ = try self.rt_app.performAction(
        .{ .surface = self },
        .end_search,
        {},
    );
    if (performed) try self.reportSearchCleared();

    return performed;
}

pub fn invalidateSearchResults(self: *Surface) !bool {
    const s: *Search = if (self.search) |*s| s else return false;
    const generation = self.nextSearchGeneration();
    try self.syncClearSearchState(generation);

    var req = try terminal.search.Thread.Message.WriteReq.init(self.alloc, "");
    errdefer req.deinit();
    s.state.send(
        .{ .change_query = .{
            .generation = generation,
            .options = self.search_query_options,
            .req = req,
        } },
    );
    return true;
}

fn syncClearSearchState(self: *Surface, generation: u64) !void {
    self.renderer_thread.send(.{ .search_clear = generation });
    try self.reportSearchCleared();
}

/// Tells the apprt that the search has no total, selection or match rows.
fn reportSearchCleared(self: *Surface) !void {
    _ = try self.rt_app.performAction(
        .{ .surface = self },
        .search_total,
        .{ .total = null },
    );
    _ = try self.rt_app.performAction(
        .{ .surface = self },
        .search_selected,
        .{ .selected = null },
    );
    _ = try self.rt_app.performAction(
        .{ .surface = self },
        .search_match_rows,
        .{ .rows = @as([]const u32, &.{}) },
    );
}

pub fn setSearchText(self: *Surface, text: []const u8) !bool {
    return try self.setSearchQuery(text, self.search_query_options);
}

pub fn setSearchQuery(
    self: *Surface,
    text: []const u8,
    query_options: terminal.search.QueryOptions,
) !bool {
    const s: *Search = if (self.search) |*s| s else init: {
        // If we're stopping the search and we had no prior search,
        // then there is nothing to do.
        if (text.len == 0) return false;

        // We need to assign directly to self.search because we need
        // a stable pointer back to the thread state.
        self.search = .{
            .surface = self,
            .state = undefined,
            .thread = undefined,
        };
        const state: *Search = &self.search.?;
        errdefer self.search = null;

        state.state = try .init(self.alloc, .{
            .mutex = self.renderer_state.mutex,
            .terminal = self.renderer_state.terminal,
            .event_cb = &searchCallback,
            .event_userdata = state,
            .visible = self.visible,
            .focused = self.focused,
        });
        errdefer state.state.deinit();

        state.thread = try .spawn(
            .{},
            terminal.search.Thread.threadMain,
            .{&state.state},
        );
        state.thread.setName(global.io(), "search") catch {};

        break :init state;
    };

    // Zero-length text means stop searching.
    if (text.len == 0) {
        const generation = self.nextSearchGeneration();
        s.deinit();
        self.search = null;
        self.search_query_options = .{};
        try self.syncClearSearchState(generation);
        return true;
    }

    self.search_query_options = query_options;

    var req = try terminal.search.Thread.Message.WriteReq.init(
        self.alloc,
        text,
    );
    errdefer req.deinit();
    const generation = self.nextSearchGeneration();

    s.state.send(
        .{ .change_query = .{
            .generation = generation,
            .options = query_options,
            .req = req,
        } },
    );
    return true;
}

/// The test stand-ins' model of an action that closes surfaces when it
/// runs across the app (`all:`, `global:`): `close_surface`,
/// `close_window` and every `close_tab`, since another surface's
/// `close_tab:other` can close this one. No production path decides by it:
/// the key handler asks whether the surface survived (`closeToken`), and on
/// one surface stops at `closesCaller` and `mayDetachCaller` actions.
fn closingAction(action: input.Binding.Action) bool {
    return switch (action) {
        .close_surface,
        .close_window,
        .close_tab,
        => true,

        else => false,
    };
}

/// Returns true if performing the given action on a surface can close
/// that surface itself: `close_surface`, `close_window` and
/// `close_tab:this`. `close_tab:other` and `close_tab:right` close only
/// the tabs beside it (on Win32, `App.closeTab`), so they are not, though
/// the test stand-ins' `closingAction` counts them as an app-wide close.
///
/// One that returns false had nothing to close, so the surface is still
/// there; one that performs or fails may have freed it (`performChain`).
fn closesCaller(action: input.Binding.Action) bool {
    return switch (action) {
        .close_surface, .close_window => true,
        .close_tab => |mode| mode == .this,
        else => false,
    };
}

/// Returns true if performing the given action on a surface can take that
/// surface out of every live tab without closing it: `undo` and `redo`
/// replay structural history, so an undo of the split that made this pane
/// (or a redo of its tab's close) detaches it, hidden, for the other
/// direction. A detached pane is freed by whatever disposes that history
/// next, and a later action in the same chain can (`reset`, `new_split`,
/// anything that clears redo), so the chain must not run on it
/// (`performChain`). Nothing else detaches the pane a key ran on: `move_tab`
/// reorders its tab in its window, and `move_tab_to_new_window` only queues
/// the move for the app's next pump turn (`App.requestTabMove`), so the pane
/// stays in a live tab for the rest of the chain; the quick terminal toggle
/// hides its window with the pane still in its tab, and `close_tab:this` is a
/// `closesCaller` action.
fn mayDetachCaller(action: input.Binding.Action) bool {
    return switch (action) {
        .undo, .redo => true,
        else => false,
    };
}

/// What running a key binding's actions on one surface came to.
const ChainRun = struct {
    /// An action that can close the surface ran and the surface is gone:
    /// neither it nor the binding storage may be read again.
    closed: bool = false,
    /// At least one action performed.
    performed: bool = false,
    /// How many of the actions ran, from the first: all of them, unless an
    /// action that can close the surface (`closesCaller`), or an undo or
    /// redo that detached it (`mayDetachCaller`), ended the chain (it
    /// counts as run).
    reached: usize,
};

/// Performs a binding's `actions` in order on `target` (the surface; a
/// stand-in in tests), each through `target.performBindingAction`. The
/// chain is performed if ANY of its actions performs; a failing action is
/// logged and the chain goes on.
///
/// The chain ends at its first action that can close this surface
/// (`closesCaller`), and the actions after it are dropped: the close can
/// free the surface before `performBindingAction` returns (on Win32 it
/// does, synchronously), so nothing may run on it afterwards. Whether it
/// did is not what the action returns: one that performed may have only
/// opened a confirmation (and a cancelled one leaves the surface), and one
/// that failed is usually rolled back (`close_tab:this`) but not always (a
/// rollback that fails disposes the detached tab). So a
/// `target.closeToken()` taken before the action asks the app's list of
/// surfaces afterwards, without reading the surface: gone is `closed`, and
/// neither `target` nor `actions` is read again; still there leaves the
/// result to what performed, with that action counted as reached. The
/// same check follows an action that can detach the surface
/// (`mayDetachCaller`): if it is gone, or still there but in no live tab
/// (`attached`), the chain ends there too.
fn performChain(
    target: anytype,
    actions: []const input.Binding.Action,
) ChainRun {
    var performed: bool = false;
    for (actions, 0..) |action, i| {
        const closing = closesCaller(action);
        const detaching = mayDetachCaller(action);
        // Taken before the action, so the surface's fate can be read
        // without reading the surface.
        const token = if (closing or detaching) target.closeToken() else null;
        const v = target.performBindingAction(action) catch |err| v: {
            log.info(
                "key binding action failed action={t} err={}",
                .{ action, err },
            );
            break :v false;
        };
        if (closing or detaching) {
            if (!token.?.survived()) return .{ .closed = true, .reached = i + 1 };
            // Still there, but out of every live tab: nothing more may run
            // on it, since the next action could free it.
            if (closing or !token.?.attached()) {
                return .{ .performed = performed or v, .reached = i + 1 };
            }
        }
        performed = performed or v;
    }

    return .{ .performed = performed, .reached = actions.len };
}

/// What the key handler does with a key whose binding ran and whose
/// surface is still there.
const BindingOutcome = enum {
    /// An `ignore` ran: swallow the key and its release.
    ignored,
    /// A `performable:` binding performed nothing: as if it were unbound.
    unbound,
    /// The binding consumes the key: swallow it and its release.
    consumed,
    /// The binding ran but does not consume the key: encode it too.
    encode,
};

/// The key handler's decision for a binding with `flags` whose
/// `reached` actions ran (only those count: an `ignore` a closing action
/// dropped was not run).
fn bindingOutcome(
    flags: input.Binding.Flags,
    performed: bool,
    reached: []const input.Binding.Action,
) BindingOutcome {
    if (performed) {
        for (reached) |action| if (action == .ignore) return .ignored;
    }
    if (flags.performable and !performed) return .unbound;
    // If the consumed flag is explicitly set, then we are consumed. If the
    // global or all flag is set, we always consume.
    if (flags.consumed or flags.global or flags.all) return .consumed;
    return .encode;
}

/// What `dispatchLeaf` left for the key handler.
const Dispatch = union(enum) {
    /// A closing action ran and the surface is gone.
    closed,
    done: struct {
        /// What the key handler does with the key.
        outcome: BindingOutcome,
        /// The actions that ran, copied: the binding's actions up to the
        /// closing action that ended the chain (or the undo or redo that
        /// detached the surface, `mayDetachCaller`), or all of them. None
        /// for a surface in no live tab, which runs no binding.
        reached: []const input.Binding.Action,
    },
};

/// Runs a binding's leaf on `target` (the surface; a stand-in in tests),
/// unless the surface is in no live tab (`CloseToken.attached`), when it
/// runs nothing. The binding's actions are copied into `alloc` (an arena)
/// first, then a
/// one-shot key table is deactivated (`pop_once_table`), the key state is
/// reset for an action (`target.beginBindingActions`), and the actions run,
/// across the app for a `global:` or `all:` binding
/// (`target.performAllChainedAction`) and through `performChain`
/// otherwise. It ends with the key handler's decision (`bindingOutcome`).
///
/// The copy comes first for two reasons. An action can free the binding
/// storage the leaf borrows while the chain still runs (a reload replaces
/// the config that owns it; on Win32 a closing action frees the surface and
/// its config, synchronously), and the key handler reads the actions again
/// afterwards. And a failed copy must change nothing the binding would:
/// the one-shot table stays up, `last_trigger` and the sequence stay as
/// the lookup left them (a press has already taken its own consumed-press
/// entry and its retained release by then), and no action has run.
fn dispatchLeaf(
    target: anytype,
    alloc: Allocator,
    leaf: input.Binding.Set.GenericLeaf,
    pop_once_table: bool,
) !Dispatch {
    // A key queued for a pane that is no longer in a live tab (an `undo`
    // detached it for redo before the key was handled) runs no action: one
    // that clears redo (`reset`, a single action too) would dispose the
    // pane while it runs, and what follows would read it freed. No action
    // runs, no one-shot table is deactivated, and the key state is not
    // reset for one; the key is then handled as a consumed one (`.consumed`
    // in `maybeHandleBinding`), which drops a pending sequence and sets
    // `last_trigger` and the consumed press, so its release is swallowed
    // too.
    if (!target.closeToken().attached()) {
        log.debug("key binding refused: the surface is in no live tab", .{});
        return .{ .done = .{ .outcome = .consumed, .reached = &.{} } };
    }

    const actions = try leaf.cloneActions(alloc);

    // If this is a one-shot activation AND its the currently active
    // table, then we deactivate it now that the binding will run.
    if (pop_once_table) _ = try target.performBindingAction(.deactivate_key_table);

    target.beginBindingActions();

    // Attempt to perform the action
    log.debug("key event binding flags={} action={any}", .{
        leaf.flags,
        actions,
    });

    // If this is a global or all action, then we perform it on the app and
    // it applies to every surface. "All" actions are always performed
    // since they are global. The chain may close this surface with the
    // others (another surface's `close_tab:other` can), or close nothing
    // (`all:close_tab:right` in a window with one tab), so a token taken
    // before it asks the app afterwards whether the surface is still there.
    if (leaf.flags.global or leaf.flags.all) {
        const token = target.closeToken();
        target.performAllChainedAction(actions);
        if (!token.survived()) return .closed;
        return .{ .done = .{
            .outcome = bindingOutcome(leaf.flags, true, actions),
            .reached = actions,
        } };
    }

    const run = performChain(target, actions);
    if (run.closed) return .closed;
    const reached = actions[0..run.reached];
    return .{ .done = .{
        .outcome = bindingOutcome(leaf.flags, run.performed, reached),
        .reached = reached,
    } };
}

/// Starts a key sequence at a leader key on `target` (the surface; a
/// stand-in in tests): the sequence is set up first
/// (`target.startSequence(sequence)`: the key encoded and queued, the next
/// set entered), and only then is a one-shot key table deactivated
/// (`pop_once_table`), so a setup that fails (an encoding or queue
/// allocation) leaves the table up and no sequence entered.
fn startLeader(
    target: anytype,
    sequence: anytype,
    pop_once_table: bool,
) !void {
    try target.startSequence(sequence);

    // A one-shot table ends when one of its keys is used, a leader key
    // included.
    if (pop_once_table) _ = try target.performBindingAction(.deactivate_key_table);
}

/// What a leader key needs to start its sequence (`startLeader`).
const LeaderSequence = struct {
    set: *input.Binding.Set,
    event: input.KeyEvent,
    insp_ev: ?*inspectorpkg.KeyEvent,
};

/// Sets up the next set we'll look at, storing this event so that we can
/// drain and encode on invalid. We don't need to cap this because it is
/// naturally capped by the config validation.
fn startSequence(self: *Surface, sequence: LeaderSequence) !void {
    try self.keyboard.enterSequence(
        self.alloc,
        sequence.set,
        try self.encodeKey(sequence.event, sequence.insp_ev),
    );
}

/// The write a `cursor_key` binding queues for the pty. It owns its bytes:
/// the action's are the key handler's copy of the binding
/// (`dispatchLeaf`), which goes when the handler returns, while the IO
/// thread may read the write later (a `write_stable` borrowed them).
fn cursorKeyWrite(
    alloc: Allocator,
    ck: input.Binding.Action.CursorKey,
    normal: bool,
) !termio.Message {
    return try termio.Message.writeReq(alloc, if (normal) ck.normal else ck.application);
}

test "a cursor_key write owns its bytes past the binding's copy" {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    // The key handler's copy of the binding, as `dispatchLeaf` makes it.
    const source = [_]input.Binding.Action{.{ .cursor_key = .{
        .normal = "[A",
        .application = "OA-application-mode-sequence-long-enough-to-allocate",
    } }};
    const leaf: input.Binding.Set.GenericLeaf = .{ .flags = .{}, .actions = .{ .many = &source } };
    const copy = try leaf.cloneActions(arena.allocator());

    const small = try cursorKeyWrite(testing.allocator, copy[0].cursor_key, true);
    defer small.deinit();
    const large = try cursorKeyWrite(testing.allocator, copy[0].cursor_key, false);
    defer large.deinit();

    // The handler returns: its copy is overwritten and freed before the IO
    // thread gets to the writes.
    @memset(@constCast(copy[0].cursor_key.normal), 'x');
    @memset(@constCast(copy[0].cursor_key.application), 'x');
    arena.deinit();

    try testing.expectEqualStrings("[A", testMessageBytes(&small));
    try testing.expectEqualStrings(
        "OA-application-mode-sequence-long-enough-to-allocate",
        testMessageBytes(&large),
    );
}

fn testMessageBytes(message: *const termio.Message) []const u8 {
    return switch (message.*) {
        .write_small => |*v| v.data[0..v.len],
        .write_stable => |v| v,
        .write_alloc => |v| v.data,
        else => unreachable,
    };
}

/// The tags (names) of `actions`, owned by the caller, for the inspector.
fn bindingTags(
    alloc: Allocator,
    actions: []const input.Binding.Action,
) Allocator.Error![]const std.meta.Tag(input.Binding.Action) {
    const tags = try alloc.alloc(std.meta.Tag(input.Binding.Action), actions.len);
    for (actions, tags) |action, *tag| tag.* = action;
    return tags;
}

/// Resets the key state for a binding whose actions are about to run.
fn beginBindingActions(self: *Surface) void {
    // We have an action, so at this point we're handling SOMETHING so
    // we reset the last trigger to null. We only set this if we actually
    // perform an action (below)
    self.keyboard.last_trigger = null;

    // An action also always resets the sequence set.
    self.keyboard.sequence_set = null;
}

/// Who this surface is, to ask the app after a closing action whether it
/// is still there, without reading the surface (`performChain`).
pub const CloseToken = struct {
    app: *App,
    rt_surface: *apprt.Surface,
    id: u64,

    pub fn survived(self: CloseToken) bool {
        return self.app.hasSurfaceInstance(self.rt_surface, self.id);
    }

    /// Still there and in a live tab: not detached for undo or redo. On a
    /// runtime with no such tabs, still there is enough.
    pub fn attached(self: CloseToken) bool {
        if (!self.survived()) return false;
        if (comptime @hasDecl(apprt.Surface, "receivesAppWideActions")) {
            return self.rt_surface.receivesAppWideActions();
        }
        return true;
    }
};

/// Public for the runtime tests that check `attached` against real tabs.
pub fn closeToken(self: *Surface) CloseToken {
    return .{ .app = self.app, .rt_surface = self.rt_surface, .id = self.id };
}

/// Runs a `global:` or `all:` binding's actions across the app, from the
/// key handler's own copy (`dispatchLeaf`), which is not copied again.
fn performAllChainedAction(
    self: *Surface,
    actions: []const input.Binding.Action,
) void {
    self.app.performAllOwnedChain(self.rt_app, actions);
}

/// A stand-in surface for `dispatchLeaf` and `performChain` tests. A
/// closing action or a reload frees the binding storage the leaf borrows,
/// as the real ones can, by overwriting it with another action (`poison`:
/// a free that leaves valid values behind, so a reader that should not be
/// there fails an assertion instead of crashing the test binary). A
/// closing action that performs also frees the surface: a later call is
/// counted, not performed.
const TestChainTarget = struct {
    const Tag = std.meta.Tag(input.Binding.Action);
    const poison: input.Binding.Action = .clear_screen;

    storage: []input.Binding.Action = undefined,
    /// The actions that close this surface when they perform here, listed
    /// rather than taken from `closesCaller`, so the tests pin that.
    frees: []const input.Binding.Action = &.{
        .close_surface,
        .close_window,
        .{ .close_tab = .this },
    },
    closes: bool = true,
    /// The actions that take this surface out of its tab when they perform
    /// here (an undo of the split that made it), listed rather than taken
    /// from `mayDetachCaller`.
    detaches: []const input.Binding.Action = &.{},
    detached: bool = false,
    /// A close that performs but leaves the surface (a confirmation that
    /// was cancelled).
    keeps: bool = false,
    fails: bool = false,
    /// A leader key whose sequence cannot be set up.
    sequence_fails: bool = false,
    sequence_started: bool = false,
    /// A failed close that freed the surface anyway (a rollback that
    /// failed).
    fail_frees: bool = false,
    freed: bool = false,
    began: bool = false,
    calls_after_free: usize = 0,
    seen: [8]Tag = undefined,
    seen_len: usize = 0,

    fn performBindingAction(
        self: *TestChainTarget,
        action: input.Binding.Action,
    ) !bool {
        if (self.freed) {
            self.calls_after_free += 1;
            return error.SurfaceFreed;
        }
        self.seen[self.seen_len] = action;
        self.seen_len += 1;

        if (self.freesOn(action)) {
            if (self.fails) {
                if (self.fail_frees) {
                    @memset(self.storage, poison);
                    self.freed = true;
                }
                return error.TestCloseFailed;
            }
            if (!self.closes) return false;
            if (self.keeps) return true;
            @memset(self.storage, poison);
            self.freed = true;
            return true;
        }
        if (action == .reload_config) @memset(self.storage, poison);
        for (self.detaches) |detaches| {
            if (std.meta.eql(detaches, action)) self.detached = true;
        }
        // Clearing redo history disposes a detached pane: a `reset` frees it.
        if (self.detached and action == .reset) {
            @memset(self.storage, poison);
            self.freed = true;
        }
        return true;
    }

    fn beginBindingActions(self: *TestChainTarget) void {
        self.began = true;
    }

    fn freesOn(self: *const TestChainTarget, action: input.Binding.Action) bool {
        for (self.frees) |frees| {
            if (std.meta.eql(frees, action)) return true;
        }
        return false;
    }

    const Token = struct {
        target: *const TestChainTarget,

        fn survived(self: Token) bool {
            return !self.target.freed;
        }

        fn attached(self: Token) bool {
            return self.survived() and !self.target.detached;
        }
    };

    fn closeToken(self: *TestChainTarget) Token {
        return .{ .target = self };
    }

    /// As `App.performAllChainedAction`: every action, across the app (so
    /// not on this freed surface after a close).
    fn performAllChainedAction(
        self: *TestChainTarget,
        actions: []const input.Binding.Action,
    ) void {
        for (actions) |action| {
            self.seen[self.seen_len] = action;
            self.seen_len += 1;
            if (action == .reload_config) @memset(self.storage, poison);
            // A close across the app closes this surface too, unless there
            // is nothing for it to close (`closes = false`).
            if (closingAction(action) and self.closes) {
                @memset(self.storage, poison);
                self.freed = true;
            }
        }
    }

    fn startSequence(self: *TestChainTarget, sequence: void) !void {
        _ = sequence;
        if (self.sequence_fails) return error.OutOfMemory;
        self.sequence_started = true;
    }

    fn seenTags(self: *const TestChainTarget) []const Tag {
        return self.seen[0..self.seen_len];
    }
};

/// What `testDispatch` saw: the dispatch, with its reached actions as tags
/// (the copies they point into go with the arena).
const TestDispatch = struct {
    closed: bool,
    outcome: BindingOutcome = .encode,
    reached: [8]TestChainTarget.Tag = undefined,
    reached_len: usize = 0,

    fn reachedTags(self: *const TestDispatch) []const TestChainTarget.Tag {
        return self.reached[0..self.reached_len];
    }
};

/// Dispatches `chain` the way `maybeHandleBinding` does, from binding
/// storage the leaf borrows (the copy is `dispatchLeaf`'s own).
fn testDispatch(
    target: *TestChainTarget,
    chain: []const input.Binding.Action,
    flags: input.Binding.Flags,
) !TestDispatch {
    const alloc = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();

    // The binding storage the chain borrows, as a config's set holds it.
    const storage = try alloc.dupe(input.Binding.Action, chain);
    defer alloc.free(storage);
    target.storage = storage;

    const leaf: input.Binding.Set.GenericLeaf = .{
        .flags = flags,
        .actions = .{ .many = storage },
    };
    return switch (try dispatchLeaf(target, arena.allocator(), leaf, false)) {
        .closed => .{ .closed = true },
        .done => |done| done: {
            var out: TestDispatch = .{ .closed = false, .outcome = done.outcome };
            for (done.reached) |action| {
                out.reached[out.reached_len] = action;
                out.reached_len += 1;
            }
            break :done out;
        },
    };
}

test "a binding chain whose closing action comes last ends closed without reading the binding again" {
    const testing = std.testing;
    var target: TestChainTarget = .{};
    const result = try testDispatch(&target, &.{ .ignore, .close_window }, .{});
    try testing.expectEqualSlices(
        TestChainTarget.Tag,
        &.{ .ignore, .close_window },
        target.seenTags(),
    );
    try testing.expectEqual(@as(usize, 0), target.calls_after_free);
    try testing.expect(result.closed);
}

test "a binding chain drops the actions after a closing action" {
    const testing = std.testing;
    const closes = [_]input.Binding.Action{
        .close_window,
        .close_surface,
        .{ .close_tab = .this },
    };
    for (closes) |closing| {
        var target: TestChainTarget = .{};
        const result = try testDispatch(&target, &.{ closing, .ignore, .scroll_to_top }, .{});
        try testing.expectEqual(@as(usize, 0), target.calls_after_free);
        try testing.expectEqualSlices(
            TestChainTarget.Tag,
            &.{std.meta.activeTag(closing)},
            target.seenTags(),
        );
        try testing.expect(result.closed);
    }
}

test "a binding chain whose closing action fails keeps the surface and what came before it" {
    const testing = std.testing;
    // A `close_tab:this` that fails: the key handler must do its usual
    // release bookkeeping, so the dispatch must not report a close.
    var target: TestChainTarget = .{ .fails = true };
    const result = try testDispatch(
        &target,
        &.{ .scroll_to_top, .{ .close_tab = .this }, .ignore },
        .{},
    );
    try testing.expect(!result.closed);
    try testing.expectEqual(BindingOutcome.consumed, result.outcome);
    try testing.expectEqualSlices(
        TestChainTarget.Tag,
        &.{ .scroll_to_top, .close_tab },
        result.reachedTags(),
    );

    // Alone, it performed nothing, and the key is still consumed: its
    // release is swallowed with it.
    target = .{ .fails = true };
    const alone = try testDispatch(&target, &.{.{ .close_tab = .this }}, .{});
    try testing.expect(!alone.closed);
    try testing.expectEqual(BindingOutcome.consumed, alone.outcome);
}

test "a binding chain whose closing action fails after freeing the surface ends closed" {
    const testing = std.testing;
    var target: TestChainTarget = .{ .fails = true, .fail_frees = true };
    const result = try testDispatch(
        &target,
        &.{ .{ .close_tab = .this }, .scroll_to_top },
        .{},
    );
    try testing.expect(result.closed);
    try testing.expectEqual(@as(usize, 0), target.calls_after_free);
}

test "a binding chain whose closing action closes nothing keeps what came before it" {
    const testing = std.testing;
    // The chain `scroll_to_top>close_window>ignore` on an unconsumed key
    // (in a config: `keybind = unconsumed:a=scroll_to_top`, then
    // `keybind = chain=close_window` and `keybind = chain=ignore`; a `>`
    // inside a keybind separates the keys of a sequence), where the close
    // finds nothing to close: the dropped `ignore` must not make the key
    // ignored.
    var target: TestChainTarget = .{ .closes = false };
    const result = try testDispatch(
        &target,
        &.{ .scroll_to_top, .close_window, .ignore },
        .{ .consumed = false },
    );
    try testing.expect(!result.closed);
    // The key gets past the binding to the program.
    try testing.expectEqual(BindingOutcome.encode, result.outcome);
    try testing.expectEqualSlices(
        TestChainTarget.Tag,
        &.{ .scroll_to_top, .close_window },
        result.reachedTags(),
    );
    try testing.expectEqualSlices(
        TestChainTarget.Tag,
        &.{ .scroll_to_top, .close_window },
        target.seenTags(),
    );

    target = .{ .closes = false };
    const alone = try testDispatch(&target, &.{.close_window}, .{});
    try testing.expect(!alone.closed);
    try testing.expectEqual(BindingOutcome.consumed, alone.outcome);
}

test "a binding chain reads the actions after a reload from its own copy" {
    const testing = std.testing;
    var target: TestChainTarget = .{};
    const result = try testDispatch(
        &target,
        &.{ .reload_config, .scroll_to_top, .ignore },
        .{},
    );
    try testing.expectEqualSlices(
        TestChainTarget.Tag,
        &.{ .reload_config, .scroll_to_top, .ignore },
        target.seenTags(),
    );
    // What the key handler reads after the chain is the copy too.
    try testing.expectEqualSlices(
        TestChainTarget.Tag,
        &.{ .reload_config, .scroll_to_top, .ignore },
        result.reachedTags(),
    );
}

test "an all: binding chain that closes ends closed after the reload it ran" {
    const testing = std.testing;
    var target: TestChainTarget = .{};
    const result = try testDispatch(
        &target,
        &.{ .reload_config, .close_window, .new_window },
        .{ .all = true },
    );
    try testing.expect(result.closed);
    try testing.expectEqualSlices(
        TestChainTarget.Tag,
        &.{ .reload_config, .close_window, .new_window },
        target.seenTags(),
    );

    // Another surface's `close_tab:other` can close this one.
    target = .{};
    const others = try testDispatch(
        &target,
        &.{ .{ .close_tab = .other }, .scroll_to_top },
        .{ .all = true },
    );
    try testing.expect(others.closed);
}

test "a binding chain goes on after closing the tabs beside it" {
    const testing = std.testing;
    // `close_tab:other` and `close_tab:right` leave the calling surface.
    const besides = [_]input.Binding.Action{
        .{ .close_tab = .other },
        .{ .close_tab = .right },
    };
    for (besides) |beside| {
        var target: TestChainTarget = .{};
        const result = try testDispatch(&target, &.{ beside, .scroll_to_top, .ignore }, .{});
        try testing.expect(!result.closed);
        try testing.expectEqual(BindingOutcome.ignored, result.outcome);
        try testing.expectEqualSlices(
            TestChainTarget.Tag,
            &.{ .close_tab, .scroll_to_top, .ignore },
            result.reachedTags(),
        );
        try testing.expectEqual(@as(usize, 0), target.calls_after_free);
    }
}

test "a binding chain without a closing action runs every action" {
    const testing = std.testing;
    var target: TestChainTarget = .{};
    const result = try testDispatch(
        &target,
        &.{ .ignore, .scroll_to_top, .{ .text = "x" } },
        .{},
    );
    try testing.expectEqualSlices(
        TestChainTarget.Tag,
        &.{ .ignore, .scroll_to_top, .text },
        target.seenTags(),
    );
    try testing.expectEqual(BindingOutcome.ignored, result.outcome);
    try testing.expect(target.began);
}

test "closesCaller names every action that can close the surface it runs on" {
    const testing = std.testing;
    const cases = [_]struct { action: input.Binding.Action, closes: bool }{
        .{ .action = .close_surface, .closes = true },
        .{ .action = .close_window, .closes = true },
        .{ .action = .{ .close_tab = .this }, .closes = true },
        .{ .action = .{ .close_tab = .other }, .closes = false },
        .{ .action = .{ .close_tab = .right }, .closes = false },
        // App-scoped: they never close one surface from its key (`quit`
        // and `close_all_windows` post on Win32).
        .{ .action = .quit, .closes = false },
        .{ .action = .close_all_windows, .closes = false },
        .{ .action = .new_window, .closes = false },
        .{ .action = .ignore, .closes = false },
    };
    for (cases) |case| {
        try testing.expectEqual(case.closes, closesCaller(case.action));
        // Every action that can close its surface is a closing action.
        if (case.closes) try testing.expect(closingAction(case.action));
    }
    try testing.expect(mayDetachCaller(.undo));
    try testing.expect(mayDetachCaller(.redo));
    try testing.expect(!mayDetachCaller(.{ .move_tab = 1 }));
    try testing.expect(!mayDetachCaller(.toggle_quick_terminal));
    try testing.expect(!mayDetachCaller(.reset));
    // And every closing action is in the table.
    for (std.enums.values(std.meta.Tag(input.Binding.Action))) |tag| {
        const closing = switch (tag) {
            .close_surface, .close_window, .close_tab => true,
            else => false,
        };
        const named = for (cases) |case| {
            if (std.meta.activeTag(case.action) == tag) break true;
        } else false;
        if (closing) try testing.expect(named);
    }
}

test "a binding whose actions cannot be copied leaves the key state and the one-shot table" {
    const testing = std.testing;
    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
    var target: TestChainTarget = .{};
    var storage = [_]input.Binding.Action{ .ignore, .{ .text = "x" } };
    target.storage = &storage;
    const leaf: input.Binding.Set.GenericLeaf = .{
        .flags = .{},
        .actions = .{ .many = &storage },
    };
    try testing.expectError(
        error.OutOfMemory,
        dispatchLeaf(&target, failing.allocator(), leaf, true),
    );
    // No `deactivate_key_table`, no key state reset, nothing performed.
    try testing.expectEqual(@as(usize, 0), target.seen_len);
    try testing.expect(!target.began);
}

test "a binding chain ends where an undo detaches its surface" {
    const testing = std.testing;
    // `undo>reset>scroll_to_top` on the pane a split made: the undo
    // detaches it for redo, and the `reset` would clear redo and free it.
    for ([_]input.Binding.Action{ .undo, .redo }) |replay| {
        var target: TestChainTarget = .{ .detaches = &.{replay} };
        const result = try testDispatch(&target, &.{ replay, .reset, .scroll_to_top }, .{});
        try testing.expectEqual(@as(usize, 0), target.calls_after_free);
        try testing.expect(!target.freed);
        try testing.expect(!result.closed);
        try testing.expectEqual(BindingOutcome.consumed, result.outcome);
        try testing.expectEqualSlices(
            TestChainTarget.Tag,
            &.{std.meta.activeTag(replay)},
            target.seenTags(),
        );
    }

    // An undo that leaves this pane in its tab: the chain goes on.
    var target: TestChainTarget = .{};
    _ = try testDispatch(&target, &.{ .undo, .reset, .scroll_to_top }, .{});
    try testing.expectEqualSlices(
        TestChainTarget.Tag,
        &.{ .undo, .reset, .scroll_to_top },
        target.seenTags(),
    );
}

test "a binding on a pane an undo detached runs nothing" {
    const testing = std.testing;
    // A key queued for the pane before the undo took it out of its tab.
    // `reset` would clear redo and free it while it runs; the
    // `scroll_to_top` after it would then run on freed memory.
    var target: TestChainTarget = .{ .detached = true };
    const result = try testDispatch(&target, &.{ .reset, .scroll_to_top }, .{});
    try testing.expectEqual(@as(usize, 0), target.calls_after_free);
    try testing.expect(!target.freed);
    try testing.expect(!result.closed);
    try testing.expectEqual(BindingOutcome.consumed, result.outcome);
    try testing.expectEqual(@as(usize, 0), target.seen_len);
    try testing.expect(!target.began);

    // A single `reset`: the surface would be freed under the key handler.
    target = .{ .detached = true };
    const single = try testDispatch(&target, &.{.reset}, .{});
    try testing.expect(!target.freed);
    try testing.expectEqual(@as(usize, 0), single.reached_len);

    // Across the app too.
    target = .{ .detached = true };
    _ = try testDispatch(&target, &.{.reset}, .{ .all = true });
    try testing.expectEqual(@as(usize, 0), target.seen_len);
}

test "a binding chain whose close leaves the surface keeps the key's release" {
    const testing = std.testing;
    // A consumed `close_surface` that opens a confirmation which is then
    // cancelled: it performed, and the surface is still there.
    var target: TestChainTarget = .{ .keeps = true };
    const result = try testDispatch(&target, &.{ .close_surface, .scroll_to_top }, .{});
    try testing.expect(!result.closed);
    try testing.expectEqual(BindingOutcome.consumed, result.outcome);
    // The chain still ends at the close.
    try testing.expectEqualSlices(
        TestChainTarget.Tag,
        &.{.close_surface},
        target.seenTags(),
    );
}

test "an all: binding chain that closes nothing keeps the key's release" {
    const testing = std.testing;
    // `all:close_tab:right` in a window with one tab.
    var target: TestChainTarget = .{ .closes = false };
    const result = try testDispatch(&target, &.{.{ .close_tab = .right }}, .{ .all = true });
    try testing.expect(!result.closed);
    try testing.expectEqual(BindingOutcome.consumed, result.outcome);
}

test "a leader key whose sequence cannot start leaves the one-shot table" {
    const testing = std.testing;
    var target: TestChainTarget = .{ .sequence_fails = true };
    try testing.expectError(error.OutOfMemory, startLeader(&target, {}, true));
    try testing.expectEqual(@as(usize, 0), target.seen_len);

    target = .{};
    try startLeader(&target, {}, true);
    try testing.expect(target.sequence_started);
    try testing.expectEqualSlices(
        TestChainTarget.Tag,
        &.{.deactivate_key_table},
        target.seenTags(),
    );
}

test "a one-shot table is deactivated before the binding's actions run" {
    const testing = std.testing;
    var target: TestChainTarget = .{};
    var storage = [_]input.Binding.Action{.scroll_to_top};
    target.storage = &storage;
    const leaf: input.Binding.Set.GenericLeaf = .{
        .flags = .{},
        .actions = .{ .many = &storage },
    };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    _ = try dispatchLeaf(&target, arena.allocator(), leaf, true);
    try testing.expectEqualSlices(
        TestChainTarget.Tag,
        &.{ .deactivate_key_table, .scroll_to_top },
        target.seenTags(),
    );
}

/// The portion of the screen to write for writeScreenFile.
const WriteScreenLoc = enum {
    screen, // Full screen
    history, // History (scrollback)
    selection, // Selected text
};

fn writeScreenFile(
    self: *Surface,
    loc: WriteScreenLoc,
    write_screen: input.Binding.Action.WriteScreen,
) !void {
    // Create a temporary directory to store our scrollback.
    var tmp_dir = try internal_os.TempDir.init();
    var retain_tmp_dir = false;
    defer if (retain_tmp_dir) tmp_dir.close(.retain) else tmp_dir.deinit();

    var filename_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const filename = try std.mem.print(
        &filename_buf,
        "{s}.{s}",
        .{
            @tagName(loc),
            switch (write_screen.emit) {
                .plain, .vt => "txt",
                .html => "html",
            },
        },
    );

    // Open our scrollback file
    var file = try tmp_dir.dir.createFile(
        global.io(),
        filename,
        switch (builtin.target.os.tag) {
            .windows => .{},
            else => .{ .permissions = .fromMode(0o600) },
        },
    );
    defer file.close(global.io());

    // Screen.dumpString writes byte-by-byte, so buffer it
    var buf: [4096]u8 = undefined;
    var file_writer = file.writer(global.io(), &buf);
    var buf_writer = &file_writer.interface;

    // Write the scrollback contents. This requires a lock.
    {
        self.renderer_state.mutex.lockUncancelable();
        defer self.renderer_state.mutex.unlock();

        // We only dump history if we have history. We still keep
        // the file and write the empty file to the pty so that this
        // command always works on the primary screen.
        const pages = &self.io.terminal.screens.active.pages;
        const sel_: ?terminal.Selection = switch (loc) {
            .history => history: {
                // We do not support this for alternate screens
                // because they don't have scrollback anyways.
                if (self.io.terminal.screens.active_key == .alternate) {
                    break :history null;
                }

                break :history terminal.Selection.init(
                    pages.getTopLeft(.history),
                    pages.getBottomRight(.history) orelse
                        break :history null,
                    false,
                );
            },

            .screen => screen: {
                break :screen terminal.Selection.init(
                    pages.getTopLeft(.screen),
                    pages.getBottomRight(.screen) orelse
                        break :screen null,
                    false,
                );
            },

            .selection => self.io.terminal.screens.active.selection,
        };

        const sel = sel_ orelse {
            // If we have no selection we have no data so we do nothing.
            return;
        };

        const ScreenFormatter = terminal.formatter.ScreenFormatter;
        var formatter: ScreenFormatter = .init(self.io.terminal.screens.active, .{
            .emit = switch (write_screen.emit) {
                .plain => .plain,
                .vt => .vt,
                .html => .html,
            },
            .unwrap = true,
            .trim = false,
            .background = self.io.terminal.colors.background.get(),
            .foreground = self.io.terminal.colors.foreground.get(),
            .palette = &self.io.terminal.colors.palette.current,
        });
        formatter.content = .{ .selection = sel.ordered(
            self.io.terminal.screens.active,
            .forward,
        ) };
        try formatter.format(buf_writer);
    }
    try buf_writer.flush();

    // Get the final path
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = path_buf[0..try tmp_dir.dir.realPathFile(
        global.io(),
        filename,
        &path_buf,
    )];

    switch (write_screen.action) {
        .copy => {
            const pathZ = try self.alloc.dupeSentinel(u8, path, 0);
            defer self.alloc.free(pathZ);
            try self.rt_surface.setClipboard(.standard, &.{.{
                .mime = "text/plain",
                .data = pathZ,
            }}, false);
        },
        .open => try self.openUrl(.{
            .kind = switch (write_screen.emit) {
                .plain, .vt => .text,
                .html => .html,
            },
            .url = path,
        }),
        .paste => self.queueIo(try termio.Message.writeReq(
            self.alloc,
            path,
        ), .unlocked),
    }

    // The action accepted the path, so retain the file for its consumer.
    retain_tmp_dir = true;
}

/// The payload for completing a clipboard request with
/// completeClipboardRequest.
pub const CompleteClipboard = struct {
    /// The representations the apprt could serve for the request's MIME
    /// types. These are immediately copied as needed so they only need
    /// to live for the duration of the completion call. Requesters that
    /// only carry text (paste, OSC 52) use the first text-like
    /// representation.
    contents: []const terminal.clipboard.Content = &.{},

    /// The listing of MIME types available on the clipboard, only
    /// gathered when the request asked for it.
    available: []const []const u8 = &.{},

    /// True if any clipboard confirmation prompt was already answered
    /// by the user, skipping further prompts:
    ///
    ///   - For "regular" pasting this means that unsafe pastes are
    ///     allowed. Unsafe data is defined as data that contains
    ///     line terminators (newlines or carriage returns), though
    ///     this definition may change later to detect other scenarios.
    ///
    ///   - For OSC 52 and Kitty clipboard protocol reads and writes no
    ///     prompt is shown to the user when this is true.
    confirmed: bool = false,

    /// True if the user asked to remember their decision. This is only
    /// honored by request types that support session grants (Kitty
    /// clipboard protocol requests carrying a password).
    remember: bool = false,
};

/// Call this to complete a clipboard request sent to apprt. This should
/// only be called once for each request.
///
/// If `complete.confirmed` is false then this may return either an
/// UnsafePaste or UnauthorizedPaste error, depending on the type of
/// clipboard request. The request state remains alive in that case so
/// the apprt can run its confirmation flow.
pub fn completeClipboardRequest(
    self: *Surface,
    req: apprt.ClipboardRequest,
    complete: CompleteClipboard,
) !void {
    switch (req) {
        .paste => try self.completeClipboardPaste(
            clipboardTextContent(complete.contents) orelse "",
            complete.confirmed,
        ),

        .list => |clipboard| if (!try self.completeClipboardPasteEvent(
            clipboard,
            complete.available,
        )) {
            log.debug("mode 5522 paste event was not written", .{});
        },

        .osc_52_read => |clipboard| try self.completeClipboardReadOSC52(
            clipboardTextContent(complete.contents) orelse "",
            clipboard,
            complete.confirmed,
        ),

        .osc_52_write => |clipboard| {
            // The write API wants sentinel-terminated data; the write
            // text round-tripped through the apprt confirmation flow as
            // a plain representation.
            const data = try self.alloc.dupeSentinel(
                u8,
                clipboardTextContent(complete.contents) orelse "",
                0,
            );
            defer self.alloc.free(data);
            const backing = self.osc52ClipboardBacking(clipboard);
            try self.rt_surface.setClipboard(backing, &.{.{
                .mime = "text/plain",
                .data = data,
            }}, !complete.confirmed);
        },

        .kitty_read => |kitty| {
            // If we need confirmation we return an error without
            // consuming the request state; the apprt keeps it alive
            // for the confirmation flow. A session grant carried by
            // the request skips the prompt, and a request with no
            // data types is exempt from prompting entirely; see
            // readPromptExempt.
            if (self.config.clipboard_read == .ask and
                !complete.confirmed and
                !kitty.granted and
                !terminal.kitty.clipboard.readPromptExempt(kitty.mimes.len))
            {
                return error.UnauthorizedPaste;
            }

            // Past the confirmation check the request is consumed:
            // every path from here, including errors, must destroy it.
            defer kitty.destroy();

            // Record a session grant when the user asked to remember
            // their decision and the request carried a usable
            // password. The grants live with the terminal state on
            // the IO thread.
            if (complete.remember and kitty.pw.len > 0) {
                const pw = try self.alloc.dupe(u8, kitty.pw);
                self.queueIo(.{ .kitty_clipboard_grant_read = .{
                    .alloc = self.alloc,
                    .pw = pw,
                } }, .unlocked);
            }

            try self.completeKittyClipboardRead(
                kitty,
                complete.contents,
                complete.available,
            );
        },

        .kitty_write => |kitty| {
            // If we need confirmation we return an error without
            // consuming the request state; the apprt keeps it alive
            // for the confirmation flow. A session grant carried by
            // the request skips the prompt.
            if (self.config.clipboard_write == .ask and
                !complete.confirmed and
                !kitty.granted)
            {
                return error.UnauthorizedPaste;
            }

            // Past the confirmation check the request is consumed:
            // every path from here, including errors, must destroy it.
            defer kitty.destroy();

            // Record a session grant when the user asked to remember
            // their decision and the request carried a usable
            // password. The grants live with the terminal state on
            // the IO thread.
            if (complete.remember and kitty.pw.len > 0) {
                const pw = try self.alloc.dupe(u8, kitty.pw);
                self.queueIo(.{ .kitty_clipboard_grant_write = .{
                    .alloc = self.alloc,
                    .pw = pw,
                } }, .unlocked);
            }

            // Apply the committed representations carried by the
            // request itself; any contents echoed back by the apprt
            // are only what its confirmation prompt displayed. An
            // empty commit clears the clipboard, which the apprt
            // write API expresses as a single empty text entry.
            self.rt_surface.setClipboard(
                kitty.location,
                if (kitty.contents.len > 0) kitty.contents else &.{.{
                    .mime = "text/plain",
                    .data = "",
                }},
                false,
            ) catch |err| {
                log.err("error setting clipboard err={}", .{err});
                try self.kittyClipboardStatus(
                    .write,
                    kitty.id,
                    kitty.terminator,
                    .EIO,
                );
                return;
            };

            try self.kittyClipboardStatus(
                .write,
                kitty.id,
                kitty.terminator,
                .DONE,
            );
        },
    }
}

/// The first text-like representation of the contents, if any.
fn clipboardTextContent(contents: []const terminal.clipboard.Content) ?[]const u8 {
    for (contents) |content| {
        if (terminal.clipboard.isTextMime(content.mime)) return content.data;
    }
    return null;
}

/// Deny an in-flight clipboard request. This consumes the request: for
/// request types whose protocol expects an answer, the denial reply is
/// written to the pty.
pub fn denyClipboardRequest(self: *Surface, req: apprt.ClipboardRequest) void {
    switch (req) {
        // A denied paste simply doesn't happen.
        .paste, .list => {},

        // OSC 52 has no error responses, but the client is waiting on
        // a reply, so a denied read is answered with empty contents.
        .osc_52_read => |clipboard| self.completeClipboardReadOSC52(
            "",
            clipboard,
            true,
        ) catch |err| {
            log.warn("error replying to OSC 52 clipboard read err={}", .{err});
        },

        // A denied write simply doesn't happen.
        .osc_52_write => {},

        // The Kitty clipboard protocol reports denial explicitly.
        .kitty_read => |kitty| {
            defer kitty.destroy();
            self.kittyClipboardStatus(
                .read,
                kitty.id,
                kitty.terminator,
                .EPERM,
            ) catch |err| {
                log.warn("error replying to kitty clipboard read err={}", .{err});
            };
        },

        .kitty_write => |kitty| {
            defer kitty.destroy();
            self.kittyClipboardStatus(
                .write,
                kitty.id,
                kitty.terminator,
                .EPERM,
            ) catch |err| {
                log.warn("error replying to kitty clipboard write err={}", .{err});
            };
        },
    }
}

fn osc52ClipboardBacking(self: *const Surface, requested: apprt.Clipboard) apprt.Clipboard {
    return resolveOSC52ClipboardBacking(
        requested,
        self.rt_surface.supportsClipboard(.selection),
        self.rt_surface.supportsClipboard(.primary),
    );
}

fn resolveOSC52ClipboardBacking(
    requested: apprt.Clipboard,
    supports_selection: bool,
    supports_primary: bool,
) apprt.Clipboard {
    return switch (requested) {
        .standard => .standard,
        .selection => if (supports_selection) .selection else .standard,
        .primary => if (supports_primary) .primary else .standard,
    };
}

/// This starts a clipboard request, with some basic validation. For example,
/// an OSC 52 request is not actually requested if OSC 52 is disabled.
///
/// The result reports whether the request was started; requests that
/// weren't started never complete. Callers own reacting to that, e.g.
/// performable paste keybinds pass through and Kitty clipboard reads
/// answer the program.
fn startClipboardRequest(
    self: *Surface,
    loc: apprt.Clipboard,
    req: apprt.ClipboardRequest,
) !apprt.ClipboardReadResult {
    const effective_req: apprt.ClipboardRequest = switch (req) {
        .paste => |clipboard| effective: {
            // Snapshot the mode before asking the apprt for clipboard data.
            // Event pastes request only a MIME listing, while ordinary
            // pastes request the text representation as before.
            self.renderer_state.mutex.lockUncancelable();
            const event = self.io.terminal.modes.get(.kitty_paste_events);
            self.renderer_state.mutex.unlock();

            break :effective if (event)
                .{ .list = clipboard }
            else
                req;
        },
        else => req,
    };

    switch (effective_req) {
        .paste, .list => {}, // always allowed
        .osc_52_read => if (self.config.clipboard_read == .deny) {
            log.info(
                "application attempted to read clipboard, but 'clipboard-read' is set to deny",
                .{},
            );
            return .unsupported;
        },

        // The clipboard access policies were already applied by
        // kittyClipboardRead and kittyClipboardWrite, which own
        // replying on denial.
        .kitty_read, .kitty_write => {},

        // OSC 52 writes don't travel through this function; they go
        // straight to the apprt setClipboard API.
        .osc_52_write => unreachable,
    }

    return try self.rt_surface.clipboardRequest(loc, effective_req);
}

fn completeClipboardPaste(
    self: *Surface,
    data: []const u8,
    allow_unsafe: bool,
) !void {
    if (data.len == 0) return;

    const encode_opts: input.paste.Options = encode_opts: {
        self.renderer_state.mutex.lockUncancelable();
        defer self.renderer_state.mutex.unlock();
        const opts: input.paste.Options = .fromTerminal(&self.io.terminal);

        // If we have paste protection enabled, we detect unsafe pastes and return
        // an error. The error approach allows apprt to attempt to complete the paste
        // before falling back to requesting confirmation.
        //
        // We do not do this for bracketed pastes because bracketed pastes are
        // by definition safe since they're framed.
        const unsafe = unsafe: {
            // If we've disabled paste protection then we always allow the paste.
            if (!self.config.clipboard_paste_protection) break :unsafe false;

            // If we're allowed to paste unsafe data then we always allow the paste.
            // This is set during confirmation usually.
            if (allow_unsafe) break :unsafe false;

            if (opts.bracketed) {
                // If we're bracketed and the paste contains and ending
                // bracket then something naughty might be going on and we
                // never trust it.
                if (std.mem.indexOf(u8, data, "\x1B[201~") != null) break :unsafe true;

                // If we are bracketed and configured to trust that then the
                // paste is not unsafe.
                if (self.config.clipboard_paste_bracketed_safe) break :unsafe false;
            }

            break :unsafe !input.paste.isSafe(data);
        };

        if (unsafe) {
            log.info("potentially unsafe paste detected, rejecting until confirmation", .{});
            return error.UnsafePaste;
        }

        // With the lock held, we must scroll to the bottom.
        // We always scroll to the bottom for these inputs.
        self.scrollToBottom() catch |err| {
            log.warn("error scrolling to bottom err={}", .{err});
        };

        break :encode_opts opts;
    };

    // Encode the data. In most cases this doesn't require any
    // copies, so we optimize for that case.
    var data_duped: ?[]u8 = null;
    const vecs = input.paste.encode(data, encode_opts) catch |err| switch (err) {
        error.MutableRequired => vecs: {
            const buf: []u8 = try self.alloc.dupe(u8, data);
            errdefer self.alloc.free(buf);
            data_duped = buf;
            break :vecs input.paste.encode(buf, encode_opts);
        },
    };
    defer if (data_duped) |v| {
        // This code path means the data did require a copy and mutation.
        // We must free it.
        self.alloc.free(v);
    };

    for (vecs) |vec| if (vec.len > 0) {
        self.queueIo(try termio.Message.writeReq(
            self.alloc,
            vec,
        ), .unlocked);
    };
}

/// What a program with bracketed paste on receives for a user paste that found
/// no text on the clipboard: the two fences and nothing between them. It tells
/// a program that reads the clipboard itself (an image, say) that the user
/// pasted, which is what Windows Terminal sends in the same case.
const empty_bracketed_paste = "\x1b[200~\x1b[201~";

/// A user's paste found no text on the clipboard. Writes an empty bracketed
/// paste if the program turned bracketed paste (DECSET 2004) on and returns
/// true; otherwise writes nothing and returns false, so the caller can report
/// "nothing was pasted" and a `performable:` binding falls through to the
/// program as a key.
///
/// This is not `completeClipboardPaste` with empty data on purpose: that
/// function ignores empty data, and the callers that share it (`textCallback`,
/// automation `send_text`, drops, quick select, insert-last-command) must keep
/// sending nothing for empty input. Only the apprt knows a user gesture found
/// the clipboard without text, and it must never call this for an OSC 52 read.
pub fn completeClipboardPasteWithoutText(self: *Surface) !bool {
    if (self.readonly) return false;

    {
        self.renderer_state.mutex.lockUncancelable();
        defer self.renderer_state.mutex.unlock();

        const opts: input.paste.Options = .fromTerminal(&self.io.terminal);
        if (!opts.bracketed) return false;

        // Like every paste, jump to the bottom (lock held).
        self.scrollToBottom() catch |err| {
            log.warn("error scrolling to bottom err={}", .{err});
        };
    }

    // One write, so the pair cannot be split by other input.
    self.queueIo(.{ .write_stable = empty_bracketed_paste }, .unlocked);
    return true;
}

/// Insert uses the same unsafe-paste detector as clipboard paste, then applies
/// a stricter contract than a normal paste: one non-empty UTF-8 line with no
/// control or Unicode line-separator characters. The recovered text is never
/// submitted for the user, but it still has to reach the prompt as exactly the
/// one line they can see.
fn insertCommandIsSafe(data: []const u8) bool {
    if (data.len == 0 or data.len > insert_command_max_len) return false;
    if (!input.paste.isSafe(data)) return false;

    const view = std.unicode.Utf8View.init(data) catch return false;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp < 0x20 or
            (cp >= 0x7F and cp <= 0x9F) or
            cp == 0x2028 or
            cp == 0x2029 or
            // Bidi and other invisible formatting controls: they can make the
            // command the user sees differ from the command that runs.
            (cp >= 0x200B and cp <= 0x200F) or
            (cp >= 0x202A and cp <= 0x202E) or
            (cp >= 0x2060 and cp <= 0x2064) or
            (cp >= 0x2066 and cp <= 0x2069) or
            cp == 0xFEFF)
        {
            return false;
        }
    }

    return true;
}

/// Recovered command text longer than this is rejected rather than inserted.
/// A recovered line that long is far more likely to be a mis-parse than
/// something the user actually typed.
const insert_command_max_len: usize = 4096;

test "Surface: last-command insert safety reuses paste protection and rejects controls" {
    const testing = std.testing;

    try testing.expect(insertCommandIsSafe("Write-Output 'safe'"));
    try testing.expect(!insertCommandIsSafe(""));
    try testing.expect(!insertCommandIsSafe("one\ntwo"));
    try testing.expect(!insertCommandIsSafe("one\rtwo"));
    try testing.expect(!insertCommandIsSafe("one\ttwo"));
    try testing.expect(!insertCommandIsSafe("one\x1b[201~two"));
    try testing.expect(!insertCommandIsSafe("one\xC2\x85two"));
    try testing.expect(!insertCommandIsSafe("one\xE2\x80\xA8two"));
    try testing.expect(!insertCommandIsSafe("one\xE2\x80\xA9two"));
    try testing.expect(!insertCommandIsSafe("one\xC0two"));
    try testing.expect(!insertCommandIsSafe("one\xE2\x80\xAEtwo"));
    try testing.expect(!insertCommandIsSafe("one\xE2\x81\xA6two"));
    try testing.expect(!insertCommandIsSafe("one\xEF\xBB\xBFtwo"));

    const too_long = &@as([insert_command_max_len + 1]u8, @splat('e'));
    try testing.expect(!insertCommandIsSafe(too_long));
    const at_limit = &@as([insert_command_max_len]u8, @splat('e'));
    try testing.expect(insertCommandIsSafe(at_limit));
}

/// Send a Kitty clipboard-protocol paste event when mode 5522 is enabled.
/// The event only lists the available MIME types; it does not read any of
/// their data. The shared terminal paste implementation generates and records
/// the one-time password used by the program's follow-up OSC 5522 read.
fn completeClipboardPasteEvent(
    self: *Surface,
    clipboard: apprt.Clipboard,
    available: []const []const u8,
) !bool {
    if (self.readonly) return false;

    const kitty_clipboard = terminal.kitty.clipboard;
    const location: terminal.clipboard.Location = switch (clipboard) {
        .standard => .standard,
        .selection => .selection,
        .primary => .primary,
    };

    // The protocol implementation caps listings at this size too. Cap here
    // so the temporary Content array stays on the stack.
    var contents_buf: [kitty_clipboard.max_listing_mimes]terminal.clipboard.Content = undefined;
    const contents_len = @min(available.len, contents_buf.len);
    for (available[0..contents_len], contents_buf[0..contents_len]) |mime, *content| {
        content.* = .{ .mime = mime, .data = "" };
    }

    var aw: std.Io.Writer.Allocating = .init(self.alloc);
    defer aw.deinit();

    self.renderer_state.mutex.lockUncancelable();
    defer self.renderer_state.mutex.unlock();

    const pasted = try terminal.paste.paste(.{
        .terminal = &self.io.terminal,
        .alloc = self.alloc,
        .writer = &aw.writer,
        .kitty_clipboard = .{
            .grants = &self.io.terminal_stream.handler.kitty_clipboard_grants,
            .io = global.io(),
        },
    }, .{
        .source = .{ .clipboard = location },
        .contents = .{ .memory = contents_buf[0..contents_len] },
        // A paste event discloses no clipboard data, so unsafe-text
        // confirmation does not apply. If mode 5522 is reset, the empty
        // stand-in representations cause the shared helper to write nothing.
        .allow_unsafe = true,
    });
    if (!pasted) return false;

    self.queueIo(.{ .write_alloc = .{
        .alloc = self.alloc,
        .data = try aw.toOwnedSlice(),
    } }, .locked);
    return true;
}

fn completeClipboardReadOSC52(
    self: *Surface,
    data: []const u8,
    clipboard_type: apprt.Clipboard,
    confirmed: bool,
) !void {
    // We should never get here if clipboard-read is set to deny
    assert(self.config.clipboard_read != .deny);

    // If clipboard-read is set to ask and we haven't confirmed with the user,
    // do that now
    if (self.config.clipboard_read == .ask and !confirmed) {
        return error.UnauthorizedPaste;
    }

    // Even if the clipboard data is empty we reply, since presumably
    // the client app is expecting a reply. We first allocate our buffer.
    // This must hold the base64 encoded data PLUS the OSC code surrounding it.
    const enc = std.base64.standard.Encoder;
    const size = enc.calcSize(data.len);
    const buf = try self.alloc.alloc(u8, size + 9); // const for OSC
    errdefer self.alloc.free(buf);

    const kind: u8 = switch (clipboard_type) {
        .standard => 'c',
        .selection => 's',
        .primary => 'p',
    };

    // Wrap our data with the OSC code
    const prefix = try std.mem.print(buf, "\x1b]52;{c};", .{kind});
    assert(prefix.len == 7);
    buf[buf.len - 2] = '\x1b';
    buf[buf.len - 1] = '\\';

    // Do the base64 encoding
    const encoded = enc.encode(buf[prefix.len..], data);
    assert(encoded.len == size);

    self.queueIo(.{ .write_alloc = .{
        .alloc = self.alloc,
        .data = buf,
    } }, .unlocked);
}

/// Handle a Kitty clipboard protocol (OSC 5522) read request forwarded
/// by the IO thread. This takes ownership of the request state.
fn kittyClipboardRead(
    self: *Surface,
    req: *apprt.ClipboardRequest.KittyRead,
) !void {
    // A read denied by policy answers EPERM so clients degrade
    // gracefully instead of waiting on a response that never comes.
    if (self.config.clipboard_read == .deny) {
        defer req.destroy();
        log.info("application attempted to read clipboard, but 'clipboard-read' is set to deny", .{});
        try self.kittyClipboardStatus(.read, req.id, req.terminator, .EPERM);
        return;
    }

    const result = self.startClipboardRequest(
        req.location,
        .{ .kitty_read = req },
    ) catch |err| {
        defer req.destroy();
        self.kittyClipboardStatus(.read, req.id, req.terminator, .EIO) catch {};
        return err;
    };

    switch (result) {
        // The request completes asynchronously.
        .started => {},

        // The clipboard has nothing we can serve, which is a
        // successful read that serves no representations. This never
        // prompts even under an ask policy since there are no contents
        // to disclose.
        .unavailable => {
            defer req.destroy();
            try self.completeKittyClipboardRead(req, &.{}, &.{});
        },

        // The apprt can't serve this clipboard at all, e.g. an
        // unsupported primary selection.
        .unsupported => {
            defer req.destroy();
            try self.kittyClipboardStatus(.read, req.id, req.terminator, .ENOSYS);
        },
    }
}

/// Handle a committed Kitty clipboard protocol (OSC 5522) write
/// transaction forwarded by the IO thread. This takes ownership of the
/// request state.
fn kittyClipboardWrite(
    self: *Surface,
    req: *apprt.ClipboardRequest.KittyWrite,
) !void {
    // A write denied by policy answers EPERM so clients degrade
    // gracefully instead of waiting on a response that never comes.
    // The IO thread already fails transactions that begin under a
    // deny policy, but the policy may have changed mid-transaction.
    if (self.config.clipboard_write == .deny) {
        defer req.destroy();
        log.info("application attempted to write clipboard, but 'clipboard-write' is set to deny", .{});
        try self.kittyClipboardStatus(.write, req.id, req.terminator, .EPERM);
        return;
    }

    const result = self.startClipboardRequest(
        req.location,
        .{ .kitty_write = req },
    ) catch |err| {
        defer req.destroy();
        self.kittyClipboardStatus(.write, req.id, req.terminator, .EIO) catch {};
        return err;
    };

    switch (result) {
        // The request completes asynchronously.
        .started => {},

        // The apprt can't write this clipboard at all, e.g. an
        // unsupported primary selection. Writes carry their own
        // contents so there is no meaningful unavailable state; treat
        // it the same.
        .unavailable, .unsupported => {
            defer req.destroy();
            try self.kittyClipboardStatus(.write, req.id, req.terminator, .ENOSYS);
        },
    }
}

/// Reply to a Kitty clipboard request with a single status packet.
fn kittyClipboardStatus(
    self: *Surface,
    op: terminal.kitty.clipboard.Operation,
    id: []const u8,
    terminator: terminal.osc.Terminator,
    status: terminal.kitty.clipboard.Status,
) error{ OutOfMemory, WriteFailed }!void {
    var aw: std.Io.Writer.Allocating = .init(self.alloc);
    defer aw.deinit();
    try (terminal.kitty.clipboard.Response{
        .op = op,
        .status = status,
        .id = id,
        .terminator = terminator,
    }).encode(&aw.writer);

    self.queueIo(.{ .write_alloc = .{
        .alloc = self.alloc,
        .data = try aw.toOwnedSlice(),
    } }, .unlocked);
}

/// Complete a Kitty clipboard protocol read with the clipboard
/// contents.
fn completeKittyClipboardRead(
    self: *Surface,
    req: *const apprt.ClipboardRequest.KittyRead,
    contents: []const terminal.clipboard.Content,
    available: []const []const u8,
) !void {
    const kitty_clipboard = terminal.kitty.clipboard;

    // Serve the requested representations in request order under their
    // requested names. Text-like MIME aliases all match the canonical
    // text representation, since that is the only name the apprt
    // serves text under. Requested types without a representation are
    // simply never served, which is how the protocol communicates an
    // unavailable representation.
    var contents_buf: [kitty_clipboard.max_read_mimes]terminal.clipboard.Content = undefined;
    var contents_len: usize = 0;
    for (req.mimes) |mime| {
        const data: []const u8 = data: {
            for (contents) |content| {
                if (std.mem.eql(u8, content.mime, mime)) break :data content.data;
                if (terminal.clipboard.isTextMime(mime) and
                    terminal.clipboard.isTextMime(content.mime))
                {
                    break :data content.data;
                }
            }

            continue;
        };

        contents_buf[contents_len] = .{ .mime = mime, .data = data };
        contents_len += 1;
    }

    // Encode the full success sequence: the OK packet, the targets
    // listing if it was requested, DATA chunks for each served
    // representation, and the final DONE packet.
    var aw: std.Io.Writer.Allocating = .init(self.alloc);
    defer aw.deinit();
    try (kitty_clipboard.ReadSuccess{
        .primary = req.location == .primary,
        .id = req.id,
        .list = req.list,
        .available = available,
        .contents = contents_buf[0..contents_len],
        .terminator = req.terminator,
    }).encode(&aw.writer);

    self.queueIo(.{ .write_alloc = .{
        .alloc = self.alloc,
        .data = try aw.toOwnedSlice(),
    } }, .unlocked);
}

fn showDesktopNotification(self: *Surface, title: [:0]const u8, body: [:0]const u8) !void {
    // Wyhash is used to hash the contents of the desktop notification to limit
    // how fast identical notifications can be sent sequentially.
    const hash_algorithm = std.hash.Wyhash;

    const now: std.Io.Timestamp = .now(global.io(), .awake);

    // Set a limit of one desktop notification per second so that the OS
    // doesn't kill us when we run out of resources.
    if (self.app.last_notification_time) |last| {
        if (last.durationTo(now).toSeconds() < 1) {
            log.warn("rate limiting desktop notifications", .{});
            return;
        }
    }

    const new_digest = d: {
        var hash = hash_algorithm.init(0);
        hash.update(title);
        hash.update(body);
        break :d hash.final();
    };

    // Set a limit of one notification per five seconds for desktop
    // notifications with identical content.
    if (self.app.last_notification_time) |last| {
        if (self.app.last_notification_digest == new_digest) {
            if (last.durationTo(now).toSeconds() < 5) {
                log.warn("suppressing identical desktop notification", .{});
                return;
            }
        }
    }

    self.app.last_notification_time = now;
    self.app.last_notification_digest = new_digest;
    _ = try self.rt_app.performAction(
        .{ .surface = self },
        .desktop_notification,
        .{
            .title = title,
            .body = body,
        },
    );
}

fn showAppNotification(self: *Surface, title: [:0]const u8, body: [:0]const u8) !void {
    try self.showDesktopNotification(title, body);
}

fn crashThreadState(self: *Surface) crash.sentry.ThreadState {
    return .{
        .type = .main,
        .surface = self,
    };
}

/// Tell the surface to present itself to the user. This may involve raising the
/// window and switching tabs.
fn presentSurface(self: *Surface) !void {
    _ = try self.rt_app.performAction(
        .{ .surface = self },
        .present_terminal,
        {},
    );
}

/// Utility function for the unit tests for mouse selection logic.
///
/// Tests a click and drag on a 10x5 cell grid, x positions are given in
/// fractional cells, e.g. 3.1 would be 10% through the cell at x = 3.
///
/// NOTE: The size tested with has 10px wide cells, meaning only one digit
///       after the decimal place has any meaning, e.g. 3.14 is equal to 3.1.
///
/// The provided start_x/y and end_x/y are the expected start and end points
/// of the resulting selection.
fn testMouseSelection(
    click_x: f64,
    click_y: u32,
    drag_x: f64,
    drag_y: u32,
    start_x: terminal.size.CellCountInt,
    start_y: u32,
    end_x: terminal.size.CellCountInt,
    end_y: u32,
    rect: bool,
) !void {
    assert(builtin.is_test);

    // Our screen size is 10x5 cells that are
    // 10x20 px, with 5px padding on all sides.
    const size: rendererpkg.Size = .{
        .cell = .{ .width = 10, .height = 20 },
        .padding = .{ .left = 5, .top = 5, .right = 5, .bottom = 5 },
        .screen = .{ .width = 110, .height = 110 },
    };
    var screen = try terminal.Screen.init(std.testing.io, std.testing.allocator, .{ .cols = 10, .rows = 5, .max_scrollback_bytes = 0 });
    defer screen.deinit();

    // We hold both ctrl and alt for rectangular
    // select so that this test is platform agnostic.
    const mods: input.Mods = .{
        .ctrl = rect,
        .alt = rect,
    };

    try std.testing.expectEqual(rect, SurfaceMouse.isRectangleSelectState(mods));

    const click_pin = screen.pages.pin(.{
        .viewport = .{ .x = @intFromFloat(@floor(click_x)), .y = click_y },
    }) orelse unreachable;
    const drag_pin = screen.pages.pin(.{
        .viewport = .{ .x = @intFromFloat(@floor(drag_x)), .y = drag_y },
    }) orelse unreachable;

    const cell_width_f64: f64 = @floatFromInt(size.cell.width);
    const click_x_pos: u32 =
        @as(u32, @intFromFloat(@floor(click_x * cell_width_f64))) +
        size.padding.left;
    const drag_x_pos: u32 =
        @as(u32, @intFromFloat(@floor(drag_x * cell_width_f64))) +
        size.padding.left;

    const start_pin = screen.pages.pin(.{
        .viewport = .{ .x = start_x, .y = start_y },
    }) orelse unreachable;
    const end_pin = screen.pages.pin(.{
        .viewport = .{ .x = end_x, .y = end_y },
    }) orelse unreachable;

    try std.testing.expectEqualDeep(terminal.Selection{
        .bounds = .{ .untracked = .{
            .start = start_pin,
            .end = end_pin,
        } },
        .rectangle = rect,
    }, mouseSelection(
        click_pin,
        drag_pin,
        click_x_pos,
        drag_x_pos,
        mods,
        size,
    ));
}

/// Like `testMouseSelection` but checks that the resulting selection is null.
///
/// See `testMouseSelection` for more details.
fn testMouseSelectionIsNull(
    click_x: f64,
    click_y: u32,
    drag_x: f64,
    drag_y: u32,
    rect: bool,
) !void {
    assert(builtin.is_test);

    // Our screen size is 10x5 cells that are
    // 10x20 px, with 5px padding on all sides.
    const size: rendererpkg.Size = .{
        .cell = .{ .width = 10, .height = 20 },
        .padding = .{ .left = 5, .top = 5, .right = 5, .bottom = 5 },
        .screen = .{ .width = 110, .height = 110 },
    };
    var screen = try terminal.Screen.init(std.testing.io, std.testing.allocator, .{ .cols = 10, .rows = 5, .max_scrollback_bytes = 0 });
    defer screen.deinit();

    // We hold both ctrl and alt for rectangular
    // select so that this test is platform agnostic.
    const mods: input.Mods = .{
        .ctrl = rect,
        .alt = rect,
    };

    try std.testing.expectEqual(rect, SurfaceMouse.isRectangleSelectState(mods));

    const click_pin = screen.pages.pin(.{
        .viewport = .{ .x = @intFromFloat(@floor(click_x)), .y = click_y },
    }) orelse unreachable;
    const drag_pin = screen.pages.pin(.{
        .viewport = .{ .x = @intFromFloat(@floor(drag_x)), .y = drag_y },
    }) orelse unreachable;

    const cell_width_f64: f64 = @floatFromInt(size.cell.width);
    const click_x_pos: u32 =
        @as(u32, @intFromFloat(@floor(click_x * cell_width_f64))) +
        size.padding.left;
    const drag_x_pos: u32 =
        @as(u32, @intFromFloat(@floor(drag_x * cell_width_f64))) +
        size.padding.left;

    try std.testing.expectEqual(
        null,
        mouseSelection(
            click_pin,
            drag_pin,
            click_x_pos,
            drag_x_pos,
            mods,
            size,
        ),
    );
}

/// Get information about the process(es) running within the surface. Returns
/// `null` if there was an error getting the information or the information is
/// not available on a particular platform.
pub fn getProcessInfo(self: *Surface, comptime info: ProcessInfo) ?ProcessInfo.Type(info) {
    return self.io.getProcessInfo(info);
}

test "Surface: selection logic" {
    // We disable format to make these easier to
    // read by pairing sets of coordinates per line.
    // zig fmt: off

    // -- LTR
    // single cell selection
    try testMouseSelection(
        3.0, 3, // click
        3.9, 3, // drag
        3, 3, // expected start
        3, 3, // expected end
        false, // regular selection
    );
    // including click and drag pin cells
    try testMouseSelection(
        3.0, 3, // click
        5.9, 3, // drag
        3, 3, // expected start
        5, 3, // expected end
        false, // regular selection
    );
    // including click pin cell but not drag pin cell
    try testMouseSelection(
        3.0, 3, // click
        5.0, 3, // drag
        3, 3, // expected start
        4, 3, // expected end
        false, // regular selection
    );
    // including drag pin cell but not click pin cell
    try testMouseSelection(
        3.9, 3, // click
        5.9, 3, // drag
        4, 3, // expected start
        5, 3, // expected end
        false, // regular selection
    );
    // including neither click nor drag pin cells
    try testMouseSelection(
        3.9, 3, // click
        5.0, 3, // drag
        4, 3, // expected start
        4, 3, // expected end
        false, // regular selection
    );
    // empty selection (single cell on only left half)
    try testMouseSelectionIsNull(
        3.0, 3, // click
        3.1, 3, // drag
        false, // regular selection
    );
    // empty selection (single cell on only right half)
    try testMouseSelectionIsNull(
        3.8, 3, // click
        3.9, 3, // drag
        false, // regular selection
    );
    // empty selection (between two cells, not crossing threshold)
    try testMouseSelectionIsNull(
        3.9, 3, // click
        4.0, 3, // drag
        false, // regular selection
    );

    // -- RTL
    // single cell selection
    try testMouseSelection(
        3.9, 3, // click
        3.0, 3, // drag
        3, 3, // expected start
        3, 3, // expected end
        false, // regular selection
    );
    // including click and drag pin cells
    try testMouseSelection(
        5.9, 3, // click
        3.0, 3, // drag
        5, 3, // expected start
        3, 3, // expected end
        false, // regular selection
    );
    // including click pin cell but not drag pin cell
    try testMouseSelection(
        5.9, 3, // click
        3.9, 3, // drag
        5, 3, // expected start
        4, 3, // expected end
        false, // regular selection
    );
    // including drag pin cell but not click pin cell
    try testMouseSelection(
        5.0, 3, // click
        3.0, 3, // drag
        4, 3, // expected start
        3, 3, // expected end
        false, // regular selection
    );
    // including neither click nor drag pin cells
    try testMouseSelection(
        5.0, 3, // click
        3.9, 3, // drag
        4, 3, // expected start
        4, 3, // expected end
        false, // regular selection
    );
    // empty selection (single cell on only left half)
    try testMouseSelectionIsNull(
        3.1, 3, // click
        3.0, 3, // drag
        false, // regular selection
    );
    // empty selection (single cell on only right half)
    try testMouseSelectionIsNull(
        3.9, 3, // click
        3.8, 3, // drag
        false, // regular selection
    );
    // empty selection (between two cells, not crossing threshold)
    try testMouseSelectionIsNull(
        4.0, 3, // click
        3.9, 3, // drag
        false, // regular selection
    );

    // -- Wrapping
    // LTR, wrap excluded cells
    try testMouseSelection(
        9.9, 2, // click
        0.0, 4, // drag
        0, 3, // expected start
        9, 3, // expected end
        false, // regular selection
    );
    // RTL, wrap excluded cells
    try testMouseSelection(
        0.0, 4, // click
        9.9, 2, // drag
        9, 3, // expected start
        0, 3, // expected end
        false, // regular selection
    );
}

test "Surface: OSC 52 clipboard backing falls back without selection clipboard support" {
    try std.testing.expectEqual(
        apprt.Clipboard.standard,
        resolveOSC52ClipboardBacking(.standard, false, false),
    );
    try std.testing.expectEqual(
        apprt.Clipboard.standard,
        resolveOSC52ClipboardBacking(.selection, false, false),
    );
    try std.testing.expectEqual(
        apprt.Clipboard.standard,
        resolveOSC52ClipboardBacking(.primary, false, false),
    );
}

test "Surface: OSC 52 clipboard backing preserves supported selectors" {
    try std.testing.expectEqual(
        apprt.Clipboard.selection,
        resolveOSC52ClipboardBacking(.selection, true, false),
    );
    try std.testing.expectEqual(
        apprt.Clipboard.primary,
        resolveOSC52ClipboardBacking(.primary, false, true),
    );
    try std.testing.expectEqual(
        apprt.Clipboard.standard,
        resolveOSC52ClipboardBacking(.primary, true, false),
    );
}

test "Surface: rectangle selection logic" {
    // We disable format to make these easier to
    // read by pairing sets of coordinates per line.
    // zig fmt: off

    // -- LTR
    // single column selection
    try testMouseSelection(
        3.0, 2, // click
        3.9, 4, // drag
        3, 2, // expected start
        3, 4, // expected end
        true, //rectangle selection
    );
    // including click and drag pin columns
    try testMouseSelection(
        3.0, 2, // click
        5.9, 4, // drag
        3, 2, // expected start
        5, 4, // expected end
        true, //rectangle selection
    );
    // including click pin column but not drag pin column
    try testMouseSelection(
        3.0, 2, // click
        5.0, 4, // drag
        3, 2, // expected start
        4, 4, // expected end
        true, //rectangle selection
    );
    // including drag pin column but not click pin column
    try testMouseSelection(
        3.9, 2, // click
        5.9, 4, // drag
        4, 2, // expected start
        5, 4, // expected end
        true, //rectangle selection
    );
    // including neither click nor drag pin columns
    try testMouseSelection(
        3.9, 2, // click
        5.0, 4, // drag
        4, 2, // expected start
        4, 4, // expected end
        true, //rectangle selection
    );
    // empty selection (single column on only left half)
    try testMouseSelectionIsNull(
        3.0, 2, // click
        3.1, 4, // drag
        true, //rectangle selection
    );
    // empty selection (single column on only right half)
    try testMouseSelectionIsNull(
        3.8, 2, // click
        3.9, 4, // drag
        true, //rectangle selection
    );
    // empty selection (between two columns, not crossing threshold)
    try testMouseSelectionIsNull(
        3.9, 2, // click
        4.0, 4, // drag
        true, //rectangle selection
    );

    // -- RTL
    // single column selection
    try testMouseSelection(
        3.9, 2, // click
        3.0, 4, // drag
        3, 2, // expected start
        3, 4, // expected end
        true, //rectangle selection
    );
    // including click and drag pin columns
    try testMouseSelection(
        5.9, 2, // click
        3.0, 4, // drag
        5, 2, // expected start
        3, 4, // expected end
        true, //rectangle selection
    );
    // including click pin column but not drag pin column
    try testMouseSelection(
        5.9, 2, // click
        3.9, 4, // drag
        5, 2, // expected start
        4, 4, // expected end
        true, //rectangle selection
    );
    // including drag pin column but not click pin column
    try testMouseSelection(
        5.0, 2, // click
        3.0, 4, // drag
        4, 2, // expected start
        3, 4, // expected end
        true, //rectangle selection
    );
    // including neither click nor drag pin columns
    try testMouseSelection(
        5.0, 2, // click
        3.9, 4, // drag
        4, 2, // expected start
        4, 4, // expected end
        true, //rectangle selection
    );
    // empty selection (single column on only left half)
    try testMouseSelectionIsNull(
        3.1, 2, // click
        3.0, 4, // drag
        true, //rectangle selection
    );
    // empty selection (single column on only right half)
    try testMouseSelectionIsNull(
        3.9, 2, // click
        3.8, 4, // drag
        true, //rectangle selection
    );
    // empty selection (between two columns, not crossing threshold)
    try testMouseSelectionIsNull(
        4.0, 2, // click
        3.9, 4, // drag
        true, //rectangle selection
    );

    // -- Wrapping
    // LTR, do not wrap
    try testMouseSelection(
        9.9, 2, // click
        0.0, 4, // drag
        9, 2, // expected start
        0, 4, // expected end
        true, //rectangle selection
    );
    // RTL, do not wrap
    try testMouseSelection(
        0.0, 4, // click
        9.9, 2, // drag
        0, 4, // expected start
        9, 2, // expected end
        true, //rectangle selection
    );
}

test "Surface: interactive zoom limits growth without blocking recovery" {
    const small: rendererpkg.GridSize = .{ .columns = 160, .rows = 45 };
    const limit: rendererpkg.GridSize = .{ .columns = 1024, .rows = 256 };
    const large: rendererpkg.GridSize = .{ .columns = 2556, .rows = 1348 };
    try std.testing.expect(!exceedsZoomLimit(small, limit));
    try std.testing.expect(exceedsZoomLimit(limit, .{ .columns = 1025, .rows = 256 }));
    try std.testing.expect(!exceedsZoomLimit(small, .{ .columns = 790, .rows = 237 }));
    try std.testing.expect(exceedsZoomLimit(small, .{ .columns = 1278, .rows = 337 }));
    try std.testing.expect(exceedsZoomLimit(small, large));
    try std.testing.expect(!exceedsZoomLimit(large, large));
    try std.testing.expect(!exceedsZoomLimit(large, .{ .columns = 2556, .rows = 1200 }));
}

test "Surface: rejected zoom leaves the installed font and grid intact" {
    const alloc = std.testing.allocator;
    var config = try configpkg.Config.default(alloc);
    defer config.deinit();
    var font_config = try font.SharedGridSet.DerivedConfig.init(alloc, &config);
    defer font_config.deinit();
    var app: App = undefined;
    app.font_grid_set = try font.SharedGridSet.init(alloc);
    defer app.font_grid_set.deinit();

    var surface: Surface = undefined;
    surface.app = &app;
    surface.config.font = font_config;
    surface.config.window_padding_balance = .false;
    surface.font_size = .{ .points = 12, .xdpi = 96, .ydpi = 96 };
    surface.size = .{
        .screen = .{ .width = 3840, .height = 2088 },
        .cell = .{ .width = 10, .height = 21 },
        .padding = .{},
    };
    const original = surface.size;
    // No renderer or IO thread is installed. The rejected candidate must
    // release its font reference before trying to notify either thread.
    surface.config.original_font_size = 1;
    for ([_]input.Binding.Action{ .{ .decrease_font_size = 11 }, .{ .set_font_size = 1 }, .reset_font_size }) |action| {
        const adjusted = action == .reset_font_size;
        surface.font_size_adjusted = adjusted;
        try std.testing.expect(try surface.performBindingAction(action));
        try std.testing.expectEqual(original, surface.size);
        try std.testing.expectEqual(@as(f32, 12), surface.font_size.points);
        try std.testing.expectEqual(adjusted, surface.font_size_adjusted);
        try std.testing.expectEqual(@as(usize, 0), app.font_grid_set.map.count());
    }
}

test "Surface: font size preserves DPI after failed grid allocation" {
    const alloc = std.testing.allocator;
    var config = try configpkg.Config.default(alloc);
    defer config.deinit();
    var font_config = try font.SharedGridSet.DerivedConfig.init(alloc, &config);
    defer font_config.deinit();
    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    var app: App = undefined;
    app.font_grid_set = try font.SharedGridSet.init(alloc);
    defer app.font_grid_set.deinit();
    app.font_grid_set.alloc = failing.allocator();
    var surface: Surface = undefined;
    surface.app = &app;
    surface.config.font = font_config;
    const original: font.face.DesiredSize = .{ .points = 12, .xdpi = 96, .ydpi = 96 };
    surface.font_size = original;
    const next: font.face.DesiredSize = .{ .points = 12, .xdpi = 144, .ydpi = 144 };

    // Keeping the installed DPI lets contentScaleCallback try again rather
    // than returning early as though the new grid had already been installed.
    try std.testing.expectError(error.OutOfMemory, surface.setFontSize(next, .automatic));
    try std.testing.expectEqual(original, surface.font_size);
    try std.testing.expectError(error.OutOfMemory, surface.setFontSize(next, .automatic));
    try std.testing.expectEqual(original, surface.font_size);
    try std.testing.expectEqual(@as(usize, 0), app.font_grid_set.map.count());
}

test "Surface: a failed DPI change keeps the old DPI's padding" {
    const alloc = std.testing.allocator;
    var config = try configpkg.Config.default(alloc);
    defer config.deinit();
    var font_config = try font.SharedGridSet.DerivedConfig.init(alloc, &config);
    defer font_config.deinit();
    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    var app: App = undefined;
    app.font_grid_set = try font.SharedGridSet.init(alloc);
    defer app.font_grid_set.deinit();
    app.font_grid_set.alloc = failing.allocator();
    var surface: Surface = undefined;
    surface.app = &app;
    surface.config.font = font_config;
    surface.config.window_padding_top = 2;
    surface.config.window_padding_bottom = 2;
    surface.config.window_padding_left = 2;
    surface.config.window_padding_right = 2;
    surface.config.window_padding_balance = .false;
    const original: font.face.DesiredSize = .{ .points = 12, .xdpi = 96, .ydpi = 96 };
    surface.font_size = original;
    surface.size.padding = surface.config.scaledPadding(96, 96);
    const padding = surface.size.padding;

    // The new padding is installed before the font so the window size
    // recomputed from the new cell size uses it; when the font cannot
    // change, the DPI did not change either.
    try std.testing.expectError(error.OutOfMemory, surface.contentScaleCallback(.{ .x = 1.5, .y = 1.5 }));
    try std.testing.expectEqual(original, surface.font_size);
    try std.testing.expectEqual(padding, surface.size.padding);
}

test "Surface: lock keys alone do not count as a mouse mods change" {
    // `Surface.mouse.mods` is stored as a binding()-reduced value, so an
    // incoming event that only differs in a lock key or a modifier side must
    // not repaint. Regression test for #134: this branch used to be taken on
    // every mouse move on any machine with Num Lock on.
    const stored: input.Mods = (input.Mods{ .ctrl = true }).binding();

    try std.testing.expect(!mouseModsChanged(stored, .{ .ctrl = true }));
    try std.testing.expect(!mouseModsChanged(stored, .{ .ctrl = true, .num_lock = true }));
    try std.testing.expect(!mouseModsChanged(stored, .{ .ctrl = true, .caps_lock = true }));
    try std.testing.expect(!mouseModsChanged(stored, .{
        .ctrl = true,
        .num_lock = true,
        .caps_lock = true,
        .sides = .{ .ctrl = .right },
    }));

    // A real binding modifier change still repaints.
    try std.testing.expect(mouseModsChanged(stored, .{}));
    try std.testing.expect(mouseModsChanged(stored, .{ .ctrl = true, .shift = true }));
    try std.testing.expect(mouseModsChanged(.{}, .{ .super = true, .num_lock = true }));
}

test "queueIo frees allocated writes in readonly mode" {
    const testing = std.testing;

    const surface = try testing.allocator.create(Surface);
    defer testing.allocator.destroy(surface);
    surface.readonly = true;

    // queueIo must free allocated writes in read-only mode.
    const data = try testing.allocator.dupe(u8, "\x1b]lGhostty\x1b\\");
    surface.queueIo(.{ .write_alloc = .{
        .alloc = testing.allocator,
        .data = data,
    } }, .unlocked);
}

test "Surface: scroll_page_fractional takes any float a config can name" {
    const testing = std.testing;

    const surface = try testing.allocator.create(Surface);
    defer testing.allocator.destroy(surface);
    @memset(std.mem.asBytes(surface), 0);
    surface.size = .{
        .screen = .{ .width = 400, .height = 120 },
        .cell = .{ .width = 10, .height = 20 },
        .padding = .{},
    };
    surface.io.mailbox = try termio.Mailbox.initSPSC(testing.allocator);
    defer surface.io.mailbox.deinit(testing.allocator);

    const Case = struct { action: []const u8, delta: isize };
    for ([_]Case{
        .{ .action = "scroll_page_fractional:-1.5", .delta = -9 },
        .{ .action = "scroll_page_fractional:nan", .delta = 0 },
        .{ .action = "scroll_page_fractional:-inf", .delta = std.math.minInt(isize) },
        .{ .action = "scroll_page_fractional:1e30", .delta = std.math.maxInt(isize) },
    }) |case| {
        const action = try input.Binding.Action.parse(case.action);
        try testing.expect(try surface.performBindingAction(action));
        const message = surface.io.mailbox.spsc.queue.pop(testing.io).?;
        try testing.expectEqual(case.delta, message.scroll_viewport.delta);
    }
}

test "Mouse.click_state holds every button" {
    var mouse: Mouse = .{};
    inline for (@typeInfo(input.MouseButton).@"enum".field_values) |value| {
        mouse.click_state[@intCast(value)] = .press;
    }
    for (mouse.click_state) |state| {
        try std.testing.expectEqual(.press, state);
    }
}

test "promptClickRelativeRow" {
    const testing = std.testing;
    const Case = struct {
        layout: enum { no_history, offset, cross_page, prompt_above_viewport },
        click_y: u32,
        expected: u32,
    };
    const cases = [_]Case{
        .{ .layout = .no_history, .click_y = 1, .expected = 1 },
        .{ .layout = .offset, .click_y = 3, .expected = 3 },
        .{ .layout = .cross_page, .click_y = 3, .expected = 3 },
        .{ .layout = .prompt_above_viewport, .click_y = 0, .expected = 3 },
    };
    for (cases) |case| {
        var pages = try terminal.PageList.init(testing.allocator, .{
            .cols = 80,
            .rows = 5,
        });
        defer pages.deinit();
        const scroll_rows: u32 = switch (case.layout) {
            .no_history => 0,
            .offset, .prompt_above_viewport => 10,
            .cross_page => pages.pages.first.?.capacity().rows - 2,
        };
        for (0..scroll_rows) |_| _ = try pages.grow();

        const prompt_y = if (case.layout == .prompt_above_viewport)
            scroll_rows - 2
        else
            scroll_rows + 1;
        const prompt = pages.pin(.{ .screen = .{ .y = prompt_y } }).?;
        const click = pages.pin(.{ .viewport = .{ .x = 7, .y = case.click_y } }).?;
        try testing.expectEqual(case.layout == .cross_page, prompt.node != click.node);
        try testing.expectEqual(
            case.layout == .prompt_above_viewport,
            pages.pointFromPin(.viewport, prompt) == null,
        );
        try testing.expectEqual(case.expected, promptClickRelativeRow(&pages, prompt, click));
    }
}

test "Surface: the Win32 runtime declares every hook this file probes by name" {
    // `@hasDecl` is false for a declaration that is not `pub`, so a hook
    // that loses `pub`, or its name, turns its call off without a compile
    // error (tooling.md: 2026-11-06 FACADE-S8-HASDECL, 2026-11-26
    // HASDECL-PRIVATE-017). `noteBenchmarkFocusChange` is probed too and
    // has never been declared (FACADE-S8-HASDECL).
    if (comptime build_config.app_runtime != .win32) return error.SkipZigTest;
    inline for (.{
        "setBenchmarkMemoryGeometry",
        "noteBenchmarkIoReaderSpawned",
        "noteBenchmarkIoThreadSpawned",
        "noteBenchmarkMemoryStage",
        "publishBenchmarkMemorySurfaceId",
        "noteBenchmarkRendererThreadSpawned",
        "requestWindowVisibility",
        "noteRendererCoreWakeupNotify",
        "receivesAppWideActions",
        "captureUndoReset",
        "captureUndoClearScreen",
        "invalidateRedoForSnapshotlessLocalAction",
    }) |name| {
        errdefer std.debug.print("apprt.Surface does not declare the hook {s}\n", .{name});
        try std.testing.expect(@hasDecl(apprt.Surface, name));
    }
}
