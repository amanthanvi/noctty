//! Overlay and confirmation lifecycle. Host and Surface retain coordination.
const win32 = @import("../win32.zig");
const runtime = win32.overlay_session_runtime;
const Allocator = runtime.Allocator;
const HWND = runtime.HWND;
const Host = runtime.Host;
const HostOverlayMode = runtime.HostOverlayMode;
const LONG_PTR = runtime.LONG_PTR;
const WPARAM = runtime.WPARAM;
const appendOwnedString = paint_text.appendOwnedString;
const applyChildVisibility = child_window.applyChildVisibility;
const c = runtime.c;
const child_window = @import("child_window.zig");
const chromeSyncOrLog = runtime.chromeSyncOrLog;
const confirm_text = @import("confirm_text.zig");
const confirmPromptUiaName = runtime.confirmPromptUiaName;
const editSnapshot = child_window.editSnapshot;
const hostButtonProc = runtime.hostButtonProc;
const host_overlay_height = runtime.host_overlay_height;
const lastError = child_window.lastError;
const log = runtime.log;
const nativeEditSelection = child_window.nativeEditSelection;
const overlayEditProc = runtime.overlayEditProc;
const overlayPromptTextProc = runtime.overlayPromptTextProc;
const overlay_view = @import("overlay_view.zig");
const paint_text = @import("text.zig");
const palette_list_class_name = runtime.palette_list_class_name;
const palette_max_visible_rows = runtime.palette_max_visible_rows;
const palette_row_height = runtime.palette_row_height;
const program_confirm_arming_ms = runtime.program_confirm_arming_ms;
const prompt_button_class = child_window.prompt_button_class;
const prompt_edit_class = child_window.prompt_edit_class;
const prompt_label_class = child_window.prompt_label_class;
const readWindowTextUtf8Alloc = child_window.readWindowTextUtf8Alloc;
const refocusActiveSurface = runtime.refocusActiveSurface;
const runUiActionOrLog = runtime.runUiActionOrLog;
const selectNativeEditRange = child_window.selectNativeEditRange;
const setWindowData = child_window.setWindowData;
const shouldRefocusAfterOverlayHide = runtime.shouldRefocusAfterOverlayHide;
const std = runtime.std;
const syncWindowTextUtf8Cached = child_window.syncWindowTextUtf8Cached;
const syncWindowTextUtf8CachedAfterSet = child_window.syncWindowTextUtf8CachedAfterSet;
const sys = runtime.sys;
const win32_uia = runtime.win32_uia;
const App = test_runtime.App;
const Surface = test_runtime.Surface;
const test_runtime = if (@import("builtin").is_test) win32.overlay_session_test_runtime else struct {};
const CoreApp = test_runtime.CoreApp;
const TestSession = test_runtime.TestSession;
const builtin = test_runtime.builtin;

/// Style for the confirm prompt's title and body STATICs.
///
/// Owner-drawn rather than a plain text STATIC so both renderers of those
/// two lines stay one function: `WM_DRAWITEM` runs the same
/// `gdi.drawTextWz` call with the same `DrawText` flags chrome paint uses
/// for the fallback. A stock STATIC would have to re-derive the vertical
/// position, and `SS_CENTERIMAGE` rounds its half-leading up where
/// `DT_VCENTER` truncates, which measurably moved the body line by a
/// pixel at 150% DPI.
const prompt_text_static_style: u32 = c.SS_OWNERDRAW;

const prompt_ok_label = std.unicode.utf8ToUtf16LeStringLiteral("OK");

const prompt_cancel_label = std.unicode.utf8ToUtf16LeStringLiteral("Cancel");

const host_overlay_command_palette_label = std.unicode.utf8ToUtf16LeStringLiteral("Command:");

pub const ConfirmCancelReason = enum { explicit, dismissed };

/// Payload for a non-modal confirm overlay. The callbacks receive the
/// `userdata` pointer passed at construction time so the issuer can
/// bind state (e.g. which Surface's close is pending). Callbacks are
/// invoked exactly once — either `on_accept` or `on_cancel` — and the
/// payload is dropped immediately after. Owned byte slices
/// (`title`, `body`, `accept_label`, `cancel_label`) live on the Host's
/// allocator; `deinit` frees them.
pub const ConfirmPayload = struct {
    title: []u8,
    body: []u8,
    accept_label: []u8,
    cancel_label: []u8,
    /// Rendered once when the prompt opens, for the eyes only: Accept
    /// delivers the Surface's pending clipboard op, never these bytes.
    preview: ?confirm_text.Preview = null,
    program_request: bool = false,
    /// A banner raised behind it is kept, not shown in its line
    /// (`confirm_text.Prompt.keeps_body`; every program prompt).
    keeps_body: bool = false,
    /// `GetTickCount64` before which Allow does nothing; 0 for prompts
    /// the user's own action raised.
    armed_at_ms: u64 = 0,
    on_accept: *const fn (userdata: ?*anyopaque) void,
    on_cancel: ?*const fn (userdata: ?*anyopaque, reason: ConfirmCancelReason) void = null,
    userdata: ?*anyopaque = null,
    /// What a close prompt (`Host.askBeforeClosing`) would close; null for
    /// every other prompt.
    close_scope: ?confirm_text.CloseScope = null,

    fn confirmFacts(self: ConfirmPayload) overlay_view.Facts.Confirm {
        return .{
            .title = self.title,
            .body = self.body,
            .accept = self.accept_label,
            .cancel = self.cancel_label,
            .caption = if (self.preview) |preview| preview.caption else "",
            .keeps_body = self.keeps_body,
        };
    }

    pub fn deinit(self: *ConfirmPayload, alloc: std.mem.Allocator) void {
        alloc.free(self.title);
        alloc.free(self.body);
        alloc.free(self.accept_label);
        alloc.free(self.cancel_label);
        if (self.preview) |*preview| preview.deinit(alloc);
    }
};

fn beginConfirmOverlay(host: *Host, payload: ConfirmPayload) !void {
    // Lazy control creation finishes by resetting the overlay to its hidden
    // baseline. Do that before installing the confirm payload so first-use
    // initialization cannot discard the labels, body, and callbacks.
    try host.ensureOverlayControls();
    var previous = host.confirm_payload;
    if (previous == null) {
        host.confirm_payload = payload;
        errdefer {
            // The caller still owns the failed prompt.
            host.confirm_payload = null;
            host.hideOverlay();
        }
        return host.showOverlay(.confirm, null);
    }

    host.showConfirmOverlay(payload) catch |err| {
        // Never leave Allow armed for bytes the preview may no longer
        // show. The original payload and operation are still installed.
        if (err == error.ConfirmRestoreFailed) host.invokeConfirmCancel();
        return err;
    };

    // As in hideOverlay, dismiss only after the prompt is gone. The
    // requester installs its new operation when showConfirm returns.
    if (previous) |*old| {
        const cancel = old.on_cancel;
        const userdata = old.userdata;
        old.deinit(host.app.core_app.alloc);
        if (cancel) |cb| cb(userdata, .dismissed);
    }
}

pub fn overlayEditText(self: *Host) ![]const u8 {
    const edit_hwnd = self.overlay_edit_hwnd orelse return "";
    if (self.cached_overlay_edit) |value| return value;

    const raw = try readWindowTextUtf8Alloc(self.app.core_app.alloc, edit_hwnd);
    defer self.app.core_app.alloc.free(raw);
    try appendOwnedString(self.app.core_app.alloc, &self.cached_overlay_edit, raw);
    return self.cached_overlay_edit orelse "";
}

/// The overlay's text now, for a sync that writes one of its controls. A
/// confirm prompt has no query, so it reads no EDIT.
fn overlayText(self: *Host, arena: Allocator) !overlay_view.Text {
    const query = if (self.overlay_mode == .confirm) "" else try overlayEditText(self);
    return overlay_view.compose(arena, self.overlayFacts(query));
}

fn overlayEditNameThunk(ctx: *anyopaque, buf: []u8) []const u8 {
    _ = buf;
    const host: *const Host = @ptrCast(@alignCast(ctx));
    return switch (host.overlay_mode) {
        .command_palette => "Command palette query",
        .profile => "Profile filter",
        .search => "Search query",
        .surface_title => "Surface title",
        .tab_title => "Tab title",
        .save_layout => "Layout name",
        .tab_overview => "Tab overview filter",
        .none, .confirm => "Overlay input",
    };
}

fn overlayEditValueThunk(ctx: *anyopaque, alloc: Allocator) ![]u8 {
    const host: *Host = @ptrCast(@alignCast(ctx));
    const value = try overlayEditText(host);
    return alloc.dupe(u8, value);
}

fn overlayEditSnapshotThunk(ctx: *anyopaque, alloc: Allocator) !win32_uia.TerminalSnapshot {
    const host: *Host = @ptrCast(@alignCast(ctx));
    const hwnd = host.overlay_edit_hwnd orelse return error.ElementNotAvailable;
    const value = try overlayEditText(host);
    return editSnapshot(alloc, hwnd, value);
}

fn overlayEditFocusedThunk(ctx: *anyopaque) bool {
    const host: *const Host = @ptrCast(@alignCast(ctx));
    const hwnd = host.overlay_edit_hwnd orelse return false;
    return sys.GetFocus() == hwnd;
}

fn overlayEditSetValueThunk(ctx: *anyopaque, value: []const u8) !void {
    const host: *Host = @ptrCast(@alignCast(ctx));
    const hwnd = host.overlay_edit_hwnd orelse return error.ElementNotAvailable;
    const value_w = try std.unicode.utf8ToUtf16LeAllocZ(host.app.core_app.alloc, value);
    defer host.app.core_app.alloc.free(value_w);
    if (sys.SetWindowTextW(hwnd, value_w.ptr) == 0) return lastError();
}

fn overlayEditSelectRangeThunk(
    ctx: *anyopaque,
    snapshot_text: []const u8,
    range: win32_uia.OffsetRange,
) !void {
    const host: *Host = @ptrCast(@alignCast(ctx));
    const hwnd = host.overlay_edit_hwnd orelse return error.ElementNotAvailable;
    selectNativeEditRange(hwnd, snapshot_text, range);
}

test "win32 palette EN_CHANGE re-entry guard: suppress_edit_events gates sync cascade" {
    // Sentinel test — the Host struct MUST carry the
    // `suppress_edit_events: bool = false` flag. The palette edit
    // path relies on it gating the EN_CHANGE handler at
    // `hostWindowProc` (command_id 2002) and on `setOverlayEditText`
    // flipping it around programmatic `SetWindowTextW` calls. If a
    // refactor removes or renames the field this test fails
    // at compile time before anyone else hits the crash again.
    try std.testing.expect(@hasField(Host, "suppress_edit_events"));
    try std.testing.expectEqual(bool, @FieldType(Host, "suppress_edit_events"));
}

test "win32 a prompt that replaces another dismisses it" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;

    var core_app: CoreApp = undefined;
    var app: App = undefined;
    var host: Host = undefined;
    var surface_a: Surface = undefined;
    var surface_b: Surface = undefined;
    var session: TestSession = .{};
    try session.init(.{
        .core_app = &core_app,
        .app = &app,
        .hosts = &.{.{ .storage = &host, .register = true }},
        .surfaces = &.{
            .{ .storage = &surface_a, .host = &host, .register = true },
            .{ .storage = &surface_b, .host = &host, .register = true },
        },
        .tabs = &.{
            .{ .host = &host, .surface = &surface_a, .id = 1 },
            .{ .host = &host, .surface = &surface_b, .id = 2 },
        },
    });
    defer session.deinit();

    try surface_a.requestPasteConfirm(.{ .osc_52_read = .standard }, "secret", null);
    try std.testing.expect(surface_a.pending_clipboard_op != null);

    // The user's own paste in the other tab replaces it: the read's payload
    // is released, not parked until that tab's next request. The user's
    // prompt keeps its wording, opens armed and keeps its payload.
    try surface_b.requestPasteConfirm(.{ .paste = .standard }, "a\nb", null);
    try std.testing.expect(surface_a.pending_clipboard_op == null);
    const payload = host.confirm_payload.?;
    try std.testing.expectEqualStrings("Allow clipboard paste?", payload.title);
    try std.testing.expect(!payload.program_request);
    try std.testing.expectEqual(@as(u64, 0), payload.armed_at_ms);
    try std.testing.expectEqualStrings("a\nb", surface_b.pending_clipboard_op.?.paste.data);

    // A tab replacing its own prompt keeps the new request.
    try surface_b.requestPasteConfirm(.{ .paste = .standard }, "c\nd", null);
    try std.testing.expectEqualStrings("c\nd", surface_b.pending_clipboard_op.?.paste.data);

    host.invokeConfirmCancel();
    try std.testing.expect(surface_b.pending_clipboard_op == null);

    // Anything else that closes a confirm dismisses it too: the
    // palette, search and rename hide the open overlay first.
    try surface_a.requestPasteConfirm(.{ .osc_52_read = .standard }, "secret", null);
    host.hideOverlay();
    try std.testing.expect(surface_a.pending_clipboard_op == null);

    // A user prompt has no arming to hold.
    try surface_b.requestPasteConfirm(.{ .paste = .standard }, "e\nf", null);
    host.holdProgramConfirm();
    try std.testing.expectEqual(@as(u64, 0), host.confirm_payload.?.armed_at_ms);
    host.invokeConfirmCancel();
    try std.testing.expect(surface_b.pending_clipboard_op == null);

    // A program does not close what the user is typing in either.
    try host.showOverlay(.surface_title, null);
    try std.testing.expectError(error.OverlayOpen, surface_a.requestPasteConfirm(.{ .osc_52_read = .standard }, "secret", null));
    try std.testing.expectEqual(HostOverlayMode.surface_title, host.overlay_mode);
    host.hideOverlay();

    // Closing the requester's tab into undo history takes its prompt with
    // it: Allow would answer a terminal that is now only history.
    try surface_b.requestPasteConfirm(.{ .osc_52_read = .standard }, "secret", null);
    var entry = host.detachTabForUndo(1).?;
    defer entry.dispose(&host, .host_destroy) catch {}; // Best-effort test teardown.
    try std.testing.expectEqual(HostOverlayMode.none, host.overlay_mode);
    try std.testing.expect(surface_b.pending_clipboard_op == null);
    try std.testing.expect(try host.restoreClosedTabEntry(&entry.payload.close_tab));

    // So does closing it again by redo.
    try surface_b.requestPasteConfirm(.{ .osc_52_read = .standard }, "secret", null);
    try std.testing.expect(try host.redoClosedTabEntry(&entry.payload.close_tab));
    try std.testing.expectEqual(HostOverlayMode.none, host.overlay_mode);
    try std.testing.expect(surface_b.pending_clipboard_op == null);
    try std.testing.expect(try host.restoreClosedTabEntry(&entry.payload.close_tab));
}

pub const HostControls = struct {
    /// Programmatically set the overlay EDIT's text and keep the
    /// cached UTF-8 view in sync. Wraps the write in
    /// `suppress_edit_events` so the synchronous `EN_CHANGE` that
    /// `SetWindowTextW` fires on the same thread does NOT re-run the
    /// cache-invalidate + sync cascade while the outer caller is
    /// mid-write. Callers must still drive their own
    /// `syncCommandPaletteBanner` / `syncOverlay*` after the write —
    /// the suppressed EN_CHANGE intentionally skips that default
    /// path. See AGENTS.md:75.
    pub fn setOverlayEditText(self: *Host, value: []const u8) !bool {
        const edit_hwnd = self.overlay_edit_hwnd orelse return false;
        self.suppress_edit_events = true;
        defer self.suppress_edit_events = false;
        const changed = try syncWindowTextUtf8CachedAfterSet(
            self.app.core_app.alloc,
            edit_hwnd,
            &self.cached_overlay_edit,
            value,
        );
        if (changed) {
            if (self.overlay_edit_uia_provider) |provider| {
                provider.raiseTextChanged();
                provider.raiseValueChanged();
            }
            self.raiseOverlayEditSelectionChangedIfNeeded();
        }
        return changed;
    }

    pub fn overlayEditUiaState(self: *const Host) win32_uia.TerminalState {
        return .{
            .ctx = @ptrCast(@constCast(self)),
            .name = &overlayEditNameThunk,
            .value = &overlayEditValueThunk,
            .snapshot = &overlayEditSnapshotThunk,
            .focused = &overlayEditFocusedThunk,
            .role = .edit,
            .use_com_threading = self.app.com_initialized,
            .set_value = &overlayEditSetValueThunk,
            .select_range = &overlayEditSelectRangeThunk,
        };
    }

    pub fn raiseOverlayEditSelectionChangedIfNeeded(self: *Host) void {
        const hwnd = self.overlay_edit_hwnd orelse return;
        const provider = self.overlay_edit_uia_provider orelse return;
        const selection = nativeEditSelection(hwnd);
        if (self.overlay_edit_uia_selection) |previous| {
            if (std.meta.eql(previous, selection)) return;
        }
        self.overlay_edit_uia_selection = selection;
        provider.raiseTextSelectionChanged();
    }

    /// An overlay opens on no message, except one kept from a program's
    /// prompt (`banner_kept_from_prompt`), which has not been on screen: a
    /// link prompt, the palette, the picker, a rename or a close prompt that
    /// replaces the prompt would otherwise drop it unseen. No overlay shows
    /// it in its line (`Host.overlayBannerText`); the banner does, once no
    /// overlay covers it.
    pub fn setOverlayDefaultBanner(self: *Host, mode: HostOverlayMode) !void {
        _ = mode;
        try self.clearOverlayBanner();
    }

    pub fn ensureOverlayControls(self: *Host) !void {
        const hwnd = self.hwnd orelse return;
        if (self.overlay_edit_hwnd != null) return;
        // Any `CreateWindowExW` below can fail. The guard above keys off
        // `overlay_edit_hwnd`, so a control kept from a partial run would
        // make every retry skip creation and leave the prompt without its
        // later controls (an edit with no accept button: `showOverlay`
        // returned without opening, and no later open could repair it).
        // Unwind every control made so far, with its provider and saved
        // wndproc, so the next open builds the whole set again.
        errdefer self.destroyOverlayControls();

        self.overlay_label_hwnd = sys.CreateWindowExW(
            0,
            prompt_label_class,
            host_overlay_command_palette_label,
            c.WS_CHILD | prompt_text_static_style,
            0,
            0,
            80,
            host_overlay_height - 8,
            hwnd,
            @ptrFromInt(2001),
            self.app.hinstance,
            null,
        ) orelse return lastError();
        self.initOverlayPromptText(
            self.overlay_label_hwnd.?,
            &self.overlay_label_prev_proc,
            &self.overlay_title_uia_provider,
            &confirmTitleUiaName,
        );

        self.overlay_edit_hwnd = sys.CreateWindowExW(
            0,
            prompt_edit_class,
            std.unicode.utf8ToUtf16LeStringLiteral(""),
            c.WS_CHILD | c.WS_TABSTOP | c.ES_AUTOHSCROLL,
            0,
            0,
            100,
            host_overlay_height - 8,
            hwnd,
            @ptrFromInt(2002),
            self.app.hinstance,
            null,
        ) orelse return lastError();

        const edit_hwnd = self.overlay_edit_hwnd.?;
        setWindowData(edit_hwnd, self);
        const previous = sys.SetWindowLongPtrW(
            edit_hwnd,
            c.GWLP_WNDPROC,
            @as(LONG_PTR, @intCast(@intFromPtr(&overlayEditProc))),
        );
        self.overlay_edit_prev_proc = if (previous == 0)
            null
        else
            @ptrFromInt(@as(usize, @intCast(previous)));
        const edit_margin = @as(u16, @intCast(@max(self.scaled(10), 6)));
        const packed_margins: isize = @intCast(@as(usize, edit_margin) | (@as(usize, edit_margin) << 16));
        _ = sys.SendMessageW(
            edit_hwnd,
            c.EM_SETMARGINS,
            c.EC_LEFTMARGIN | c.EC_RIGHTMARGIN,
            packed_margins,
        );
        self.overlay_edit_uia_provider = if (self.app.com_initialized)
            win32_uia.TerminalProvider.create(
                std.heap.page_allocator,
                edit_hwnd,
                self.overlayEditUiaState(),
            ) catch |err| blk: {
                log.warn("overlay edit UIA provider unavailable err={}", .{err});
                break :blk null;
            }
        else blk: {
            log.debug("overlay edit UIA provider disabled: UI thread is not a confirmed STA", .{});
            break :blk null;
        };

        self.overlay_hint_hwnd = sys.CreateWindowExW(
            0,
            prompt_label_class,
            std.unicode.utf8ToUtf16LeStringLiteral(""),
            c.WS_CHILD | prompt_text_static_style,
            0,
            0,
            100,
            18,
            hwnd,
            @ptrFromInt(2005),
            self.app.hinstance,
            null,
        ) orelse return lastError();
        self.initOverlayPromptText(
            self.overlay_hint_hwnd.?,
            &self.overlay_hint_prev_proc,
            &self.overlay_body_uia_provider,
            &confirmBodyUiaName,
        );

        // Confirm preview. Read-only so it cannot be edited, multiline
        // with a vertical scrollbar so a long payload can be inspected,
        // and a tab stop so keyboard users can reach and scroll it.
        // Deliberately NOT `ES_AUTOHSCROLL`: wrapping keeps a long
        // single-line paste visible instead of hiding its tail.
        self.overlay_preview_hwnd = sys.CreateWindowExW(
            0,
            prompt_edit_class,
            std.unicode.utf8ToUtf16LeStringLiteral(""),
            c.WS_CHILD | c.WS_TABSTOP | c.WS_BORDER | c.WS_VSCROLL |
                c.ES_MULTILINE | c.ES_READONLY | c.ES_AUTOVSCROLL,
            0,
            0,
            320,
            120,
            hwnd,
            @ptrFromInt(2007),
            self.app.hinstance,
            null,
        ) orelse return lastError();
        const preview_hwnd = self.overlay_preview_hwnd.?;
        setWindowData(preview_hwnd, self);
        // Share `overlayEditProc`. Both controls are the same EDIT
        // class, so the saved original proc is the same function, and
        // the pane needs the same Tab / Esc / Enter handling: without
        // it, clicking the pane to scroll would strand focus in a
        // control that swallows Tab and ignores Esc.
        const preview_previous = sys.SetWindowLongPtrW(
            preview_hwnd,
            c.GWLP_WNDPROC,
            @as(LONG_PTR, @intCast(@intFromPtr(&overlayEditProc))),
        );
        self.overlay_preview_prev_proc = if (preview_previous == 0)
            null
        else
            @ptrFromInt(@as(usize, @intCast(preview_previous)));
        if (self.preview_font) |font| {
            _ = sys.SendMessageW(preview_hwnd, c.WM_SETFONT, @intFromPtr(font), 1);
        }
        if (self.app.com_initialized) {
            if (win32_uia.SettingsControlProvider.create(
                std.heap.page_allocator,
                preview_hwnd,
                .edit,
                "Preview",
            )) |provider| {
                if (self.overlay_title_uia_provider) |title| provider.setLabeledBy(&title.base);
                self.overlay_preview_uia_provider = provider;
            } else |err| {
                log.warn("overlay preview UIA provider unavailable err={}", .{err});
            }
        }

        self.overlay_accept_hwnd = sys.CreateWindowExW(
            0,
            prompt_button_class,
            prompt_ok_label,
            c.WS_CHILD | c.WS_TABSTOP | c.BS_OWNERDRAW,
            0,
            0,
            70,
            host_overlay_height - 8,
            hwnd,
            @ptrFromInt(2003),
            self.app.hinstance,
            null,
        ) orelse return lastError();
        self.subclassButton(self.overlay_accept_hwnd.?, &hostButtonProc, &self.overlay_button_prev_proc);

        self.overlay_cancel_hwnd = sys.CreateWindowExW(
            0,
            prompt_button_class,
            prompt_cancel_label,
            c.WS_CHILD | c.WS_TABSTOP | c.BS_OWNERDRAW,
            0,
            0,
            80,
            host_overlay_height - 8,
            hwnd,
            @ptrFromInt(2004),
            self.app.hinstance,
            null,
        ) orelse return lastError();
        self.subclassButton(self.overlay_cancel_hwnd.?, &hostButtonProc, &self.overlay_button_prev_proc);

        if (self.app.com_initialized) {
            self.overlay_accept_uia_provider = win32_uia.SettingsControlProvider.create(
                std.heap.page_allocator,
                self.overlay_accept_hwnd.?,
                .button,
                null,
            ) catch |err| blk: {
                log.warn("overlay accept UIA provider unavailable err={}", .{err});
                break :blk null;
            };
            self.overlay_cancel_uia_provider = win32_uia.SettingsControlProvider.create(
                std.heap.page_allocator,
                self.overlay_cancel_hwnd.?,
                .button,
                null,
            ) catch |err| blk: {
                log.warn("overlay cancel UIA provider unavailable err={}", .{err});
                break :blk null;
            };
        } else {
            log.warn("overlay button UIA providers disabled: UI thread is not a confirmed STA", .{});
        }

        // Palette list — shown only when overlay_mode == .command_palette.
        // Stamped with a pointer to the Host via GWLP_USERDATA so the
        // wndproc can dispatch clicks back to `host.invokePaletteRow`.
        self.palette_list_hwnd = sys.CreateWindowExW(
            0,
            palette_list_class_name,
            std.unicode.utf8ToUtf16LeStringLiteral(""),
            c.WS_CHILD,
            0,
            0,
            320,
            palette_row_height * @as(i32, palette_max_visible_rows),
            hwnd,
            @ptrFromInt(2006),
            self.app.hinstance,
            null,
        ) orelse return lastError();
        setWindowData(self.palette_list_hwnd.?, self);
        self.palette_list_uia_provider = if (self.app.com_initialized)
            win32_uia.PaletteListProvider.create(
                std.heap.page_allocator,
                self.palette_list_hwnd.?,
                self.paletteListUiaState(),
            ) catch |err| blk: {
                log.warn("palette UIA provider unavailable err={}", .{err});
                break :blk null;
            }
        else blk: {
            log.debug("palette UIA provider disabled: UI thread is not a confirmed STA", .{});
            break :blk null;
        };

        self.hideOverlay();
    }

    /// UIA name for the confirm title. Reports the text the control was
    /// actually given rather than re-deriving it, so the spoken name and
    /// the drawn line can never disagree. Empty outside `.confirm`: the
    /// control is hidden there and still holds the previous overlay's
    /// label, which is not a name any client should read.
    fn confirmTitleUiaName(ctx: *anyopaque, _: usize, buf: []u8) []const u8 {
        const self: *Host = @ptrCast(@alignCast(ctx));
        return confirmPromptUiaName(self.overlay_mode, self.cached_overlay_label, buf, "Confirm");
    }

    fn confirmBodyUiaName(ctx: *anyopaque, _: usize, buf: []u8) []const u8 {
        const self: *Host = @ptrCast(@alignCast(ctx));
        return confirmPromptUiaName(self.overlay_mode, self.cached_overlay_hint, buf, "");
    }

    /// Announce a freshly opened confirm prompt. Runs after the text
    /// syncs and after `layout` has shown the controls: a provider whose
    /// HWND is still hidden reports `IsOffscreen`, and a live-region
    /// event on an offscreen element is dropped by readers.
    pub fn announceConfirmPrompt(self: *Host) void {
        if (self.overlay_mode != .confirm) return;
        // Title first: it is what the prompt is asking, and the body only
        // qualifies it. Each is raised only if its child is on screen --
        // a hidden HWND reports `IsOffscreen`, and readers drop live
        // regions that are, so raising there would be noise that hides
        // the fact that the line has no element at all.
        if (self.confirmTitleTextPlaced()) {
            if (self.overlay_title_uia_provider) |provider| provider.raiseLiveRegionChanged();
        }
        if (self.confirmBodyTextPlaced()) {
            if (self.overlay_body_uia_provider) |provider| provider.raiseLiveRegionChanged();
        }
    }

    /// Finish a confirm-prompt text STATIC: chrome font, host back-
    /// pointer, `WM_GETOBJECT` subclass and its UIA provider.
    ///
    /// The font matters now that these controls are drawn. `Host.init`
    /// builds `chrome_font` once and only `recreateChromeFont` re-sends
    /// `WM_SETFONT`, which fires on a DPI or theme change -- not on the
    /// lazy creation path that runs the first time an overlay opens. A
    /// control created here and never sent the font would render in the
    /// stock `SYSTEM_FONT` bitmap face until the user happened to move
    /// the window to another monitor.
    ///
    /// Both prompt lines are `live_text`. The suggestion on the issue
    /// was a plain text role for the title, but focus lands on the
    /// accept button when a confirm opens, and a non-live Text element
    /// nothing is focused on is never spoken -- which is the exact gap
    /// this exists to close. A polite live region is also honest: the
    /// title is a region whose content changes per prompt.
    pub fn initOverlayPromptText(
        self: *Host,
        hwnd: HWND,
        prev_proc: *?*const anyopaque,
        provider_slot: *?*win32_uia.ChromeControlProvider,
        name: *const fn (*anyopaque, usize, []u8) []const u8,
    ) void {
        if (self.chrome_font) |font| {
            _ = sys.SendMessageW(hwnd, c.WM_SETFONT, @intFromPtr(font), 1);
        }
        setWindowData(hwnd, self);
        const previous = sys.SetWindowLongPtrW(
            hwnd,
            c.GWLP_WNDPROC,
            @as(LONG_PTR, @intCast(@intFromPtr(&overlayPromptTextProc))),
        );
        prev_proc.* = if (previous == 0)
            null
        else
            @ptrFromInt(@as(usize, @intCast(previous)));
        provider_slot.* = self.createChromeUiaProvider(hwnd, .{
            .ctx = @ptrCast(self),
            .role = .live_text,
            .name = name,
        });
    }

    /// Provider for one of the two confirm prompt text STATICs.
    pub fn overlayPromptTextProvider(
        self: *Host,
        child: HWND,
    ) ?*win32_uia.ChromeControlProvider {
        if (self.overlay_label_hwnd) |label| {
            if (label == child) return self.overlay_title_uia_provider;
        }
        if (self.overlay_hint_hwnd) |hint| {
            if (hint == child) return self.overlay_body_uia_provider;
        }
        return null;
    }

    pub fn overlayPromptTextPrevProc(self: *Host, child: HWND) ?*const anyopaque {
        if (self.overlay_label_hwnd) |label| {
            if (label == child) return self.overlay_label_prev_proc;
        }
        if (self.overlay_hint_hwnd) |hint| {
            if (hint == child) return self.overlay_hint_prev_proc;
        }
        return null;
    }

    pub fn showOverlay(self: *Host, mode: HostOverlayMode, initial: ?[]const u8) !void {
        if (mode == .command_palette) {
            // Theme previews replace the app-global config while palette
            // catalogs borrow config strings. Keep exactly one palette live
            // across all host windows so closing the prior palette reverts its
            // preview and releases its catalog before this host builds one.
            for (self.app.registry.hosts.items) |other| {
                if (other != self and other.overlay_mode == .command_palette) {
                    other.hideOverlay();
                }
            }
        }
        try self.ensureOverlayControls();
        self.overlay_mode = mode;
        self.overlay_edit_uia_selection = null;
        if (self.overlay_edit_uia_provider) |provider| {
            win32_uia.events.raiseNameChanged(&provider.base);
        }
        self.clearOverlayCompletion();
        try self.setOverlayDefaultBanner(mode);

        // Visibility of the title / body STATICs belongs to `layout`:
        // they are shown for `.confirm` and hidden for every other mode.
        // Force-hiding them here would make a confirm open flash them
        // off and straight back on.
        const edit_hwnd = self.overlay_edit_hwnd orelse return;
        if (self.overlay_preview_hwnd) |preview_hwnd| {
            _ = applyChildVisibility(preview_hwnd, &self.overlay_preview_placement, false);
        }
        const accept_hwnd = self.overlay_accept_hwnd orelse return;
        const cancel_hwnd = self.overlay_cancel_hwnd orelse return;

        // Confirm overlays are message-only: they carry the payload's
        // body as read-only explanatory text (the hint HWND) rather
        // than an editable query. Hiding the EDIT removes the blank-
        // textbox-UX-trap and puts keyboard focus on the Accept
        // button by default (Enter = accept, Esc = cancel per the
        // overlayEditProc key handlers; we still capture keys there
        // so focus on the button is just the initial landing spot).
        const is_confirm = mode == .confirm;
        const shape = overlay_view.shape(mode);
        _ = applyChildVisibility(edit_hwnd, &self.overlay_edit_placement, shape.edit_visible);
        _ = applyChildVisibility(accept_hwnd, &self.overlay_accept_placement, shape.accept_visible);
        _ = applyChildVisibility(cancel_hwnd, &self.overlay_cancel_placement, true);
        self.invalidateOverlayTransitionPlacementCache();

        const initial_text = initial orelse "";
        _ = try self.setOverlayEditText(initial_text);
        self.overlay_text_surface = if (shape.follows_active_surface) self.activeSurface() else null;
        self.save_layout_source_host_id = if (mode == .save_layout) self.id else null;

        // Keep the syncs: their return values still drive `refreshChrome`,
        // and the control text they write is what the confirm prompt's
        // hint HWND shows. Do NOT gate the invalidation on them here.
        // A sync only reports a change against the control text it wrote
        // last, and other sites (`stepTabOverviewSelection` and the plain
        // `EN_CHANGE` arm) run the same
        // syncs and drop the result, so the control text can already
        // have advanced past what the paint cache holds. The next open
        // would then see "unchanged", skip the invalidate, and paint the
        // PREVIOUS overlay's cached strings — `hideOverlay` never frees
        // those, and the forced transition paint below is synchronous
        // and clears `chrome_repaint_dirty`, so the stale text persists
        // rather than merely flickering.
        _ = try self.syncOverlayLabel();
        _ = try self.syncOverlayHint();
        _ = try self.syncOverlayPreview();
        _ = try self.syncOverlayButtons();
        // The command palette gets a scrollable list below the EDIT;
        // rebuild it for the initial (usually empty) query so the
        // ranker's "show all" path has something visible to draw.
        if (mode == .command_palette) self.rebuildPaletteList();
        // Unconditional, and after `rebuildPaletteList`: opening an
        // overlay is once per gesture, so the cost is one repaint, and
        // the rebuild mutates the palette state the painted label reads.
        self.invalidateOverlayText();
        try self.layout();
        if (is_confirm) return finishConfirmOverlay(self, accept_hwnd, cancel_hwnd);
        _ = sys.SetFocus(edit_hwnd);
        _ = sys.SendMessageW(edit_hwnd, c.EM_SETSEL, 0, -1);
        self.forceOverlayTransitionPaint();
    }

    fn finishConfirmOverlay(self: *Host, accept_hwnd: HWND, cancel_hwnd: HWND) void {
        // Show body as hint label. Prefer the visible Accept button,
        // then the visible Cancel button, as the keyboard-focus target.
        // The destructive action remains one explicit click/Enter away.
        // A program's prompt prefers Cancel: the key the user was
        // typing when it opened then declines it.
        const program = if (self.confirm_payload) |payload| payload.program_request else false;
        const first = if (program) cancel_hwnd else accept_hwnd;
        const second = if (program) accept_hwnd else cancel_hwnd;
        const initial_target = if (sys.IsWindowVisible(first) != 0)
            first
        else if (sys.IsWindowVisible(second) != 0)
            second
        else {
            self.announceConfirmPrompt();
            return;
        };
        _ = sys.SetFocus(initial_target);
        // After the focus move, so a reader queues the prompt text
        // behind "Allow, button" rather than having it cut off.
        self.announceConfirmPrompt();
        self.forceOverlayTransitionPaint();
    }

    pub fn hideOverlay(self: *Host) void {
        const was_confirm = self.overlay_mode == .confirm;
        const was_palette = self.overlay_mode == .command_palette;
        const restore_terminal_focus = shouldRefocusAfterOverlayHide(
            sys.GetFocus(),
            self.overlay_edit_hwnd,
            self.overlay_accept_hwnd,
            self.overlay_cancel_hwnd,
            self.palette_list_hwnd,
        );
        self.revertPaletteThemePreview();
        self.overlay_mode = .none;
        self.overlay_text_surface = null;
        self.save_layout_source_host_id = null;
        self.clearOverlayCompletion();
        // A message raised while the overlay was open showed in its line and
        // goes with it, except one kept from a program's prompt
        // (`banner_kept_from_prompt`), which has not been on screen: it stays
        // for the banner, which announces it at its first paint
        // (`Host.bannerPainted`), however many overlays close first.
        runUiActionOrLog("overlay banner clear failed", self.clearOverlayBanner());
        // Drop any active confirm payload. Both accept and cancel
        // paths route through hideOverlay, so this is the one place
        // the owned byte slices get freed. Accept/cancel callbacks
        // snapshot their callback data before reaching this point and
        // dispatch only after hideOverlay returns.
        //
        // Displacement still releases the pending operation, but is not
        // the user's explicit Cancel. Allow, explicit Cancel and owner
        // teardown clear `on_cancel` first. The callers of hideOverlay
        // go on using Host, so dismissal callbacks must not destroy it.
        const dropped_cancel = if (self.confirm_payload) |p| p.on_cancel else null;
        const dropped_userdata = if (self.confirm_payload) |p| p.userdata else null;
        if (self.confirm_payload) |*p| {
            p.deinit(self.app.core_app.alloc);
            self.confirm_payload = null;
        }
        // Clear the preview pane now rather than on the next overlay
        // open. A hidden EDIT still answers WM_GETTEXT, and a denied
        // clipboard write was never placed on the clipboard, so its
        // bytes must not stay readable from the control after the
        // prompt is gone. Mode is already `.none`, so this writes "".
        _ = chromeSyncOrLog("overlay preview clear failed", self.syncOverlayPreview());
        if (self.overlay_label_hwnd) |hwnd| _ = applyChildVisibility(hwnd, &self.overlay_label_placement, false);
        if (self.overlay_edit_hwnd) |hwnd| _ = applyChildVisibility(hwnd, &self.overlay_edit_placement, false);
        if (self.overlay_hint_hwnd) |hwnd| _ = applyChildVisibility(hwnd, &self.overlay_hint_placement, false);
        if (self.overlay_preview_hwnd) |hwnd| _ = applyChildVisibility(hwnd, &self.overlay_preview_placement, false);
        if (self.overlay_accept_hwnd) |hwnd| _ = applyChildVisibility(hwnd, &self.overlay_accept_placement, false);
        if (self.overlay_cancel_hwnd) |hwnd| _ = applyChildVisibility(hwnd, &self.overlay_cancel_placement, false);
        if (self.palette_list_hwnd) |hwnd| _ = applyChildVisibility(hwnd, &self.palette_list_placement, false);
        self.palette_list_ranked_count = 0;
        self.palette_list_visible_rows = 0;
        self.palette_list_scroll = 0;
        self.palette_wheel_steps = .{};
        if (self.palette_catalog) |*catalog| catalog.reset();
        self.resetPaletteCatalogConfigOwner();
        self.clearPaletteInstalledThemes();
        self.clearPaletteLayoutNames();
        self.invalidateOverlayTransitionPlacementCache();
        self.forceHostCompositionPaint();
        if (was_confirm or was_palette) {
            runUiActionOrLog("overlay hide layout failed", self.layout());
            self.forceVisibleSurfaceRepaintsNow();
        }
        if (restore_terminal_focus) {
            refocusActiveSurface(self);
        }
        // `clearOverlayBanner` above does nothing when only the update
        // notice is up or a kept message waits, and not every caller
        // relayouts after this.
        self.syncBannerChild();
        if (dropped_cancel) |cancel| cancel(dropped_userdata, .dismissed);
    }

    /// Bring up a non-modal confirmation prompt. Ownership of the
    /// four string slices (`title`, `body`, `accept_label`,
    /// `cancel_label`) transfers to the Host — the Host frees them
    /// when the overlay closes. A confirmation replaces another one
    /// only on success. Other overlays close before it opens.
    pub fn showConfirm(
        self: *Host,
        prompt: confirm_text.Prompt,
        on_accept: *const fn (userdata: ?*anyopaque) void,
        on_cancel: ?*const fn (userdata: ?*anyopaque, reason: ConfirmCancelReason) void,
        userdata: ?*anyopaque,
    ) !void {
        const alloc = self.app.core_app.alloc;
        // Deep-copy every string so the caller doesn't need to keep
        // the source alive.
        const title_owned = try alloc.dupe(u8, prompt.title);
        errdefer alloc.free(title_owned);
        const body_owned = try alloc.dupe(u8, prompt.body);
        errdefer alloc.free(body_owned);
        const accept_owned = try alloc.dupe(u8, prompt.accept_label);
        errdefer alloc.free(accept_owned);
        const cancel_owned = try alloc.dupe(u8, prompt.cancel_label);
        errdefer alloc.free(cancel_owned);

        // Render the preview once, here, so a megabyte paste costs one
        // capped copy rather than a rebuild on every chrome repaint.
        var preview: ?confirm_text.Preview = null;
        errdefer if (preview) |*value| value.deinit(alloc);
        if (prompt.contents) |contents| preview = try confirm_text.preview(alloc, contents);

        // Keep an open confirmation until its replacement is ready.
        if (self.overlay_mode != .none and self.overlay_mode != .confirm) self.hideOverlay();

        try beginConfirmOverlay(self, .{
            .title = title_owned,
            .body = body_owned,
            .accept_label = accept_owned,
            .cancel_label = cancel_owned,
            .preview = preview,
            .program_request = prompt.program_request,
            .keeps_body = prompt.program_request or prompt.keeps_body,
            .armed_at_ms = if (prompt.program_request) sys.GetTickCount64() + program_confirm_arming_ms else 0,
            .on_accept = on_accept,
            .on_cancel = on_cancel,
            .userdata = userdata,
        });
    }

    fn writeConfirmText(self: *Host, hwnd: HWND, text: [:0]const u16) !void {
        if (@import("builtin").is_test) {
            if (self.test_confirm_write) |write| return write(self, hwnd, text);
        }
        if (sys.SetWindowTextW(hwnd, text.ptr) == 0) return lastError();
    }

    pub fn showConfirmOverlay(self: *Host, payload: ConfirmPayload) !void {
        // The existing controls are already in confirm mode. Prepare all
        // their new text before changing any of them: restoring an old
        // prompt after an allocation failure must not need another allocation.
        const alloc = self.app.core_app.alloc;
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const scratch = arena.allocator();
        // Dismissal and opening together clear the feedback line. Kept
        // messages wait for the banner and never appear in a prompt.
        const text = try overlay_view.compose(scratch, .{ .mode = .confirm, .confirm = payload.confirmFacts() });
        const preview = payload.preview;
        const Change = struct {
            hwnd: ?HWND,
            cache: *?[:0]const u8,
            value: []const u8,
            owned: ?[:0]u8 = null,
            wide: [:0]u16 = undefined,
            previous: [:0]const u16 = undefined,
        };
        var changes = [_]Change{
            .{ .hwnd = self.overlay_label_hwnd, .cache = &self.cached_overlay_label, .value = text.label.? },
            .{ .hwnd = self.overlay_hint_hwnd, .cache = &self.cached_overlay_hint, .value = text.hint },
            .{ .hwnd = self.overlay_preview_hwnd, .cache = &self.cached_overlay_preview, .value = if (preview) |p| p.text else "" },
            .{ .hwnd = self.overlay_accept_hwnd, .cache = &self.cached_overlay_accept, .value = text.buttons.?.accept },
            .{ .hwnd = self.overlay_cancel_hwnd, .cache = &self.cached_overlay_cancel, .value = text.buttons.?.cancel },
        };
        errdefer for (changes) |change| {
            if (change.owned) |owned| alloc.free(owned);
        };
        for (&changes) |*change| {
            if (change.hwnd == null or paint_text.ownedStringEquals(change.cache.*, change.value)) continue;
            change.owned = try alloc.dupeSentinel(u8, change.value, 0);
            change.wide = try std.unicode.utf8ToUtf16LeAllocZ(scratch, change.value);
            change.previous = try std.unicode.utf8ToUtf16LeAllocZ(scratch, change.cache.* orelse "");
        }

        for (changes, 0..) |change, i| {
            if (change.owned == null) continue;
            writeConfirmText(self, change.hwnd.?, change.wide) catch |err| {
                // Include the failing HWND. It may have changed its text
                // before reporting failure. Try every restore even if one fails.
                var restored = true;
                for (changes[0 .. i + 1]) |written| {
                    if (written.owned == null) continue;
                    writeConfirmText(self, written.hwnd.?, written.previous) catch {
                        if (written.cache.*) |old| alloc.free(old);
                        written.cache.* = null;
                        restored = false;
                    };
                }
                if (!restored) return error.ConfirmRestoreFailed;
                return err;
            };
        }
        for (changes) |change| {
            const owned = change.owned orelse continue;
            if (change.cache.*) |old| alloc.free(old);
            change.cache.* = owned;
        }
        self.confirm_payload = payload;
        self.commitConfirmBanners();
        self.invalidateOverlayText();
        // Both prompts reserve the same band. The preview floats over
        // the panes, so place it only now, without a fallible pane layout.
        if (self.last_layout_client_rect) |rect| {
            var changed = false;
            _ = self.layoutChromeForRect(rect, &changed);
        }
        finishConfirmOverlay(self, self.overlay_accept_hwnd orelse return, self.overlay_cancel_hwnd orelse return);
    }

    /// Fire the accept callback and close the overlay. Critical
    /// ordering: hide the overlay + free the payload FIRST, then
    /// dispatch the callback. The accept handler can synchronously
    /// destroy this Host (e.g. the confirm-close-surface path calls
    /// `DestroyWindow` which triggers the Host's `WM_DESTROY` +
    /// teardown) — touching `self` after that is a use-after-free.
    /// Snapshot the callback into locals, null out the payload,
    /// hide the overlay state, THEN call the callback.
    pub fn invokeConfirmAccept(self: *Host) void {
        const captured = self.confirm_payload orelse {
            self.hideOverlay();
            return;
        };
        // Every way to press Allow ends here (keys, a click, UIA Invoke,
        // Enter in the preview pane), so this is where a program's prompt
        // stays unarmed. A press too early is itself a key or click on
        // the prompt, so it pushes the arming back (`holdProgramConfirm`).
        if (sys.GetTickCount64() < captured.armed_at_ms) {
            self.holdProgramConfirm();
            return;
        }
        const cb = captured.on_accept;
        const userdata = captured.userdata;
        // Allow answers it: hideOverlay must not also run its cancel.
        self.confirm_payload.?.on_cancel = null;
        // hideOverlay deinits the payload (frees the owned byte
        // slices) and clears `confirm_payload = null`. After this
        // point, do not touch Host state before the callback: confirm
        // teardown repaint/focus restoration happens inside
        // hideOverlay while the Host is still owned by this path.
        self.hideOverlay();
        cb(userdata);
    }

    /// Explicit Cancel/Escape. Consume the callback before hiding, just
    /// like Allow, and dispatch only once the overlay is down.
    pub fn invokeConfirmCancel(self: *Host) void {
        const captured = self.confirm_payload orelse {
            self.hideOverlay();
            return;
        };
        const cb = captured.on_cancel;
        const userdata = captured.userdata;
        self.confirm_payload.?.on_cancel = null;
        self.hideOverlay();
        if (cb) |cancel| cancel(userdata, .explicit);
    }

    /// Any key a program's prompt receives starts its arming over, so
    /// Allow takes a key after `program_confirm_arming_ms` of quiet: the
    /// prompt opens on Cancel, but the Tab, Left or Enter of someone still
    /// typing can move focus to Allow or the preview pane, and a fresh
    /// Enter there would otherwise accept once the first half second had
    /// passed. Prompts the user raised are not armed.
    pub fn holdProgramConfirm(self: *Host) void {
        const payload = if (self.confirm_payload) |*p| p else return;
        if (payload.program_request) payload.armed_at_ms = sys.GetTickCount64() + program_confirm_arming_ms;
    }

    /// `holdProgramConfirm` for a key, except a modifier: a held Shift or
    /// Ctrl repeats its keydown, which kept a Shift+click on Allow from
    /// ever landing, and the keys typed with a modifier hold it anyway.
    pub fn holdProgramConfirmForKey(self: *Host, vk: WPARAM) void {
        switch (vk) {
            c.VK_SHIFT, c.VK_CONTROL, c.VK_MENU, c.VK_LWIN, c.VK_RWIN => {},
            else => self.holdProgramConfirm(),
        }
    }

    pub fn programConfirmOpen(self: *const Host) bool {
        const payload = self.confirm_payload orelse return false;
        return payload.program_request;
    }

    /// An open prompt keeps its body line from a banner
    /// (`ConfirmPayload.keeps_body`): a program's, or a user's paste.
    pub fn confirmKeepsBody(self: *const Host) bool {
        const payload = self.confirm_payload orelse return false;
        return payload.keeps_body;
    }

    /// If an active confirm overlay was opened with `ud` as its
    /// userdata, hide + deinit it WITHOUT dispatching the cancel
    /// callback. Called from `Surface.destroy` so a close-while-
    /// confirming doesn't leave the overlay with a dangling Surface
    /// pointer — a later Accept click would otherwise UAF into the
    /// freed surface. Skipping the cancel callback is correct here:
    /// the Surface is already tearing down, nothing to roll back.
    pub fn cancelConfirmIfOwnedBy(self: *Host, ud: *anyopaque) void {
        const payload = self.confirm_payload orelse return;
        const payload_ud = payload.userdata orelse return;
        if (payload_ud != ud) return;
        // `hideOverlay` deinits the payload (frees owned string
        // bytes and clears `confirm_payload = null`), and with
        // `on_cancel` cleared it invokes neither callback.
        // layout/repaint/refocus are handled inside hideOverlay for
        // the confirm case.
        self.confirm_payload.?.on_cancel = null;
        self.hideOverlay();
    }

    /// What the overlay's text is made of, for `overlay_view.compose`: the
    /// one reader of Host, App and terminal state for it. `query` is the
    /// caller's read of the query EDIT; the facts hold it trimmed.
    pub fn overlayFacts(self: *Host, query: []const u8) overlay_view.Facts {
        const surface = self.activeSurface();
        return .{
            .mode = self.overlay_mode,
            .typed = std.mem.trim(u8, query, " \t\r\n"),
            .raw_typed = query,
            .banner_kind = self.banner_kind,
            .banner = self.overlayBannerText(),
            .tab = if (surface) |value| self.app.hostTabStatus(value) else .{},
            .pane_count = if (self.activeTab()) |tab| tab.leafCount() else 1,
            .palette = self.palettePresentation(),
            .palette_hint = self.app.config.@"command-palette-hint",
            .recent = for (self.app.palette_mru) |slot| {
                if (slot) |action| break action;
            } else null,
            // An empty list is no list to the picker; discovery state is
            // only read here, never set.
            .profiles = if (self.shownProfiles()) |list|
                if (list.len > 0) .{ .shown = .{
                    .list = list,
                    .selected = self.selectedProfileIndex() orelse 0,
                    .target = self.app.launcher_profile_target,
                    .pinned = self.app.launcher_quick_slot_keys,
                } } else .unavailable
            else if (self.profiles_requested) .detecting else .unavailable,
            .confirm = if (self.confirm_payload) |payload| payload.confirmFacts() else null,
        };
    }

    pub fn syncOverlayLabel(self: *Host) !bool {
        const label_hwnd = self.overlay_label_hwnd orelse return false;
        // The search overlay leaves its label as it is.
        if (self.overlay_mode == .search) return false;
        // Asking for the list starts discovery when no window has one.
        if (self.overlay_mode == .profile) _ = self.profilesForChrome();
        const alloc = self.app.core_app.alloc;
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const text = try overlayText(self, arena.allocator());
        const label = text.label orelse return false;
        return try syncWindowTextUtf8Cached(alloc, label_hwnd, &self.cached_overlay_label, label);
    }

    pub fn syncOverlayButtons(self: *Host) !bool {
        const accept_hwnd = self.overlay_accept_hwnd orelse return false;
        const cancel_hwnd = self.overlay_cancel_hwnd orelse return false;
        const alloc = self.app.core_app.alloc;
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const text = try overlayText(self, arena.allocator());
        // A confirm prompt's words are its payload's; with the payload gone
        // the buttons keep their last words.
        const words = text.buttons orelse return false;
        var changed = try syncWindowTextUtf8Cached(alloc, accept_hwnd, &self.cached_overlay_accept, words.accept);
        changed = (try syncWindowTextUtf8Cached(alloc, cancel_hwnd, &self.cached_overlay_cancel, words.cancel)) or changed;
        return changed;
    }

    /// True when the active confirm prompt has something to show in the
    /// preview pane. The close-surface prompt does not: it is about a
    /// running process, not a payload.
    pub fn confirmHasPreview(self: *const Host) bool {
        if (self.overlay_mode != .confirm) return false;
        const payload = self.confirm_payload orelse return false;
        const preview = payload.preview orelse return false;
        return preview.text.len > 0;
    }

    /// Push the confirm payload's rendered preview into the preview
    /// EDIT. Visibility and geometry belong to `layout`, following the
    /// palette list, so the control is never shown at its creation rect
    /// before the first layout pass places it.
    pub fn syncOverlayPreview(self: *Host) !bool {
        const preview_hwnd = self.overlay_preview_hwnd orelse return false;
        const alloc = self.app.core_app.alloc;
        const text: []const u8 = text: {
            if (self.overlay_mode != .confirm) break :text "";
            const payload = self.confirm_payload orelse break :text "";
            const preview = payload.preview orelse break :text "";
            break :text preview.text;
        };
        return try syncWindowTextUtf8Cached(
            alloc,
            preview_hwnd,
            &self.cached_overlay_preview,
            text,
        );
    }

    pub fn syncOverlayHint(self: *Host) !bool {
        const hint_hwnd = self.overlay_hint_hwnd orelse return false;
        const alloc = self.app.core_app.alloc;
        // Confirm overlays show this control: `layout` gives it the rect
        // chrome paint used for the body line. It carries the same string
        // that paint would have drawn -- payload body, preview caption,
        // and a banner override when one is live -- because the UIA name
        // is read straight back off the control, so anything this writes
        // is also what a screen reader says.
        //
        // Visibility still belongs to `layout`, never to this function:
        // the control must not appear at its 100x18 creation rect at
        // client (0,0) before the first layout pass places it.
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const text = try overlayText(self, arena.allocator());
        return try syncWindowTextUtf8Cached(alloc, hint_hwnd, &self.cached_overlay_hint, text.hint);
    }

    pub fn isOverlayButton(self: *const Host, child: HWND) bool {
        return (self.overlay_accept_hwnd != null and child == self.overlay_accept_hwnd.?) or
            (self.overlay_cancel_hwnd != null and child == self.overlay_cancel_hwnd.?);
    }

    pub fn overlayFocusSlot(self: *const Host, child: HWND) ?overlay_view.Slot {
        if (self.overlay_edit_hwnd != null and child == self.overlay_edit_hwnd.?) return .edit;
        if (self.overlay_preview_hwnd != null and child == self.overlay_preview_hwnd.?) return .preview;
        if (self.overlay_accept_hwnd != null and child == self.overlay_accept_hwnd.?) return .accept;
        if (self.overlay_cancel_hwnd != null and child == self.overlay_cancel_hwnd.?) return .cancel;
        return null;
    }

    pub fn focusRelativeOverlayControl(self: *Host, current: HWND, reverse: bool) bool {
        const current_slot = self.overlayFocusSlot(current) orelse return false;
        const target_slot = overlay_view.nextFocus(self.overlay_mode, current_slot, reverse, .{
            .edit = self.overlay_edit_hwnd != null and sys.IsWindowVisible(self.overlay_edit_hwnd.?) != 0,
            .preview = self.overlay_preview_hwnd != null and sys.IsWindowVisible(self.overlay_preview_hwnd.?) != 0,
            .accept = self.overlay_accept_hwnd != null and sys.IsWindowVisible(self.overlay_accept_hwnd.?) != 0,
            .cancel = self.overlay_cancel_hwnd != null and sys.IsWindowVisible(self.overlay_cancel_hwnd.?) != 0,
        }) orelse return false;
        const target = switch (target_slot) {
            .edit => self.overlay_edit_hwnd,
            .preview => self.overlay_preview_hwnd,
            .accept => self.overlay_accept_hwnd,
            .cancel => self.overlay_cancel_hwnd,
        } orelse return false;
        _ = sys.SetFocus(target);
        return sys.GetFocus() == target;
    }
};
