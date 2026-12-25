const std = @import("std");
const win32_sys = @import("sys.zig");
const win32_types = @import("../win32_types.zig");
const builtin = @import("builtin");

const apprt = @import("../../apprt.zig");
const CoreSurface = @import("../../Surface.zig");
const input = @import("../../input.zig");

const sys = @import("sys.zig");
const c = @import("consts.zig");
const docked_search = @import("docked_search.zig");

const log = std.log.scoped(.win32);

const windows = std.os.windows;
const UINT = sys.UINT;
const WPARAM = sys.WPARAM;
const LPARAM = sys.LPARAM;

pub const SystemWheelSettings = struct {
    lines: u32 = 3,
    chars: u32 = 3,
};

const MouseWheelAxis = enum {
    horizontal,
    vertical,
};

pub const WheelNormalizationContext = struct {
    settings: SystemWheelSettings = .{},
    cell_size: apprt.action.CellSize = .{ .width = 0, .height = 0 },
    viewport: apprt.SurfaceSize = .{ .width = 0, .height = 0 },
};

pub const NormalizedWheelScroll = struct {
    xoff: f64 = 0,
    yoff: f64 = 0,
    mods: input.ScrollMods = .{},
};

/// Whole chrome rows/tabs, retaining precision-wheel fractions between events.
pub const WheelSteps = struct {
    // Native wheel deltas are integral 120ths of a notch. Keep those units
    // after normalization: summing 120 floating-point 1/120 values can
    // round below one and lose a complete step.
    remainder: i32 = 0,
    last_ms: ?u64 = null,

    pub fn add(self: *WheelSteps, delta: f64, now_ms: u64) i32 {
        const units: i32 = @intFromFloat(@round(delta * c.WHEEL_DELTA));
        if (units == 0) return 0;
        if (self.last_ms) |last| {
            if (now_ms -| last >= 500 or
                (self.remainder < 0 and units > 0) or
                (self.remainder > 0 and units < 0)) self.remainder = 0;
        }
        self.last_ms = now_ms;
        self.remainder += units;
        const steps = @divTrunc(self.remainder, c.WHEEL_DELTA);
        self.remainder = @rem(self.remainder, c.WHEEL_DELTA);
        return steps;
    }
};

/// Chrome uses fixed logical units rather than terminal cells. Positive
/// horizontal messages mean right/next, the opposite of vertical up/previous.
pub fn chromeWheelDelta(horizontal: bool, delta: i16, units_per_notch: u32) f64 {
    const normalized = normalizeWheelDelta(.{
        .settings = .{ .lines = 1, .chars = 1 },
        .cell_size = .{ .width = units_per_notch, .height = units_per_notch },
    }, if (horizontal) .horizontal else .vertical, delta);
    return if (horizontal) -normalized.xoff else normalized.yoff;
}

pub fn tabDragThresholdExceeded(dx: i32, dy: i32, width: i32, height: i32) bool {
    // SM_CXDRAG / SM_CYDRAG are the allowed distance on EACH side of
    // the press point (GetSystemMetrics), not the full rectangle width.
    return dx > @max(1, width) or dy > @max(1, height);
}

test "win32 chrome pointer wheel retains fractions and resets a gesture" {
    var steps: WheelSteps = .{};
    try std.testing.expectEqual(@as(i32, 0), steps.add(0.25, 0));
    try std.testing.expectEqual(@as(i32, 0), steps.add(0.25, 10));
    try std.testing.expectEqual(@as(i32, 0), steps.add(0.25, 20));
    try std.testing.expectEqual(@as(i32, 1), steps.add(0.25, 30));
    try std.testing.expectEqual(@as(i32, -2), steps.add(-2.5, 40));
    try std.testing.expectEqual(@as(i32, 0), steps.add(0.75, 50));
    try std.testing.expectEqual(@as(i32, 1), steps.add(0.25, 60));
    try std.testing.expectEqual(@as(i32, 0), steps.add(0.75, 70));
    try std.testing.expectEqual(@as(i32, 0), steps.add(0.25, 600));
    try std.testing.expectEqual(@as(i32, 0), steps.add(0, 610));
    try std.testing.expectEqual(@as(i32, 1), steps.add(0.75, 620));
}

test "win32 chrome pointer drag uses each DPI metric axis" {
    try std.testing.expect(!tabDragThresholdExceeded(3, 3, 12, 16));
    try std.testing.expect(!tabDragThresholdExceeded(12, 16, 12, 16));
    try std.testing.expect(tabDragThresholdExceeded(13, 0, 12, 16));
    try std.testing.expect(tabDragThresholdExceeded(0, 17, 12, 16));
    try std.testing.expect(!tabDragThresholdExceeded(0, 0, 0, 0));
}

test "win32 chrome pointer wheel keeps complete notches made of single units" {
    var steps: WheelSteps = .{};
    for (0..119) |i| try std.testing.expectEqual(@as(i32, 0), steps.add(chromeWheelDelta(false, 1, 1), i));
    try std.testing.expectEqual(@as(i32, 1), steps.add(chromeWheelDelta(false, 1, 1), 119));
    try std.testing.expectEqual(@as(i32, 0), steps.remainder);
    for (0..119) |i| try std.testing.expectEqual(@as(i32, 0), steps.add(chromeWheelDelta(false, -1, 1), i + 120));
    try std.testing.expectEqual(@as(i32, -1), steps.add(chromeWheelDelta(false, -1, 1), 239));
    try std.testing.expectEqual(@as(i32, 0), steps.remainder);
}

test "win32 chrome pointer wheel normalizes horizontal direction and palette rows" {
    try std.testing.expectEqual(@as(f64, 1), chromeWheelDelta(false, 120, 1));
    try std.testing.expectEqual(@as(f64, -1), chromeWheelDelta(true, 120, 1));
    try std.testing.expectEqual(@as(f64, 1), chromeWheelDelta(true, -120, 1));
    try std.testing.expectEqual(@as(f64, 3), chromeWheelDelta(false, 120, 3));
    var steps: WheelSteps = .{};
    for (0..3) |i| try std.testing.expectEqual(@as(i32, 0), steps.add(chromeWheelDelta(false, 10, 3), i));
    try std.testing.expectEqual(@as(i32, 1), steps.add(chromeWheelDelta(false, 10, 3), 3));
}

pub const GlobalHotkeySpec = struct {
    modifiers: UINT,
    vk: UINT,
};

pub const RegisteredGlobalHotkey = struct {
    id: i32,
    trigger: input.Binding.Trigger,
    spec: GlobalHotkeySpec,
    binding: *const input.Binding.Set.Value,
};

/// The most UTF-16 units kept from the character messages of one key press. A
/// keyboard layout ligature is at most four characters, and a dead key that
/// cannot combine with the key after it adds its accent in front.
const max_typed_units = 8;

/// UTF-8 room for the text of one key press. No UTF-16 unit needs more than
/// three bytes (a surrogate pair is two units for four), and the four-unit
/// `ToUnicode` probe needs less than the typed units do.
const text_capacity = max_typed_units * 3;

/// The character messages `TranslateMessage` queued for one key press.
///
/// The pump translates every key message before dispatching it, so when a
/// `WM_KEYDOWN` reaches the surface the characters it produced are already
/// in the queue, and nothing from a later key can be there yet: posted
/// messages are retrieved before the next input message. Taking them from
/// the queue is the only reliable way to learn what the key typed. A
/// `ToUnicode` probe at this point sees the layout after translation, so a
/// dead key reads as its accent typed twice and the key after it reads as
/// its bare letter (measured on US-International, German and French).
pub const TypedChars = struct {
    units: [max_typed_units]u16 = undefined,
    len: usize = 0,
    /// Translation posted `WM_DEADCHAR`: the key latched a dead key, and the
    /// character it composes arrives with the next key.
    dead: bool = false,

    pub fn slice(self: *const TypedChars) []const u16 {
        return self.units[0..self.len];
    }

    /// Whether translation queued anything at all. Nothing means a key that
    /// types nothing, or a key message that never went through
    /// `TranslateMessage`, such as one sent straight to the window.
    fn translated(self: *const TypedChars) bool {
        return self.len > 0 or self.dead;
    }

    /// The text a pending dead key left in front of this key's own control
    /// character: after `'` on US-International, Enter queues `'` then CR,
    /// Backspace `'` then BS and Ctrl+[ `'` then ESC (measured).
    fn accentBeforeControl(self: *const TypedChars) []const u16 {
        for (self.slice(), 0..) |unit, i| {
            if (isControlCodepoint(unit)) return self.units[0..i];
        }
        return &.{};
    }
};

/// Remove the `WM_CHAR` and `WM_DEADCHAR` messages `TranslateMessage` queued
/// for the key message being dispatched to `hwnd`. `WM_SYSCHAR` stays queued:
/// the window procedure swallows it except for Alt+Space, which has to reach
/// `DefWindowProc` to open the window menu.
///
/// `PeekMessageW` runs cross-thread sent messages while it looks (measured,
/// `PM_QS_POSTMESSAGE` does not prevent it), so call this before resolving
/// anything such a message could free.
pub fn takeTypedChars(hwnd: sys.HWND) TypedChars {
    var typed: TypedChars = .{};
    var msg: sys.MSG = undefined;
    while (takeCharMessage(hwnd, &msg)) {
        switch (msg.message) {
            c.WM_CHAR => if (typed.len < typed.units.len) {
                typed.units[typed.len] = @truncate(msg.wParam);
                typed.len += 1;
            },
            c.WM_DEADCHAR => typed.dead = true,
            else => {},
        }
    }
    return typed;
}

/// Remove the next `WM_CHAR` .. `WM_DEADCHAR` message queued for `hwnd` into
/// `msg`; false when there is none, or when a quit ends the drain.
fn takeCharMessage(hwnd: sys.HWND, msg: *sys.MSG) bool {
    if (sys.PeekMessageW(msg, hwnd, c.WM_CHAR, c.WM_DEADCHAR, c.PM_REMOVE) == 0) return false;
    if (msg.message == c.WM_QUIT) {
        // A filtered PeekMessage still returns WM_QUIT, and removes
        // it (measured). Put it back for the pump.
        sys.PostQuitMessage(@bitCast(@as(u32, @truncate(msg.wParam))));
        return false;
    }
    return true;
}

const KeyText = struct {
    /// UTF-8 for every code unit the layout produced for this key, not just
    /// the first one: an accent that cannot combine with the key that
    /// follows it yields both characters in one translation.
    utf8: [text_capacity]u8 = @as([text_capacity]u8, @splat(0)),
    len: usize = 0,
    consumed_mods: input.Mods = .{},
    unshifted_codepoint: u21 = 0,
    deferred_utf16_units: usize = 0,
    /// The layout reported a dead key. There is no text yet; the composed
    /// character arrives with the next key.
    dead_key: bool = false,
};

/// Which character units reach the core as text.
///
/// The pump's own key presses take their characters straight from the queue
/// (`takeTypedChars`), so a `WM_CHAR` that still arrives belongs either to a
/// key message that never went through `TranslateMessage` -- one sent
/// straight to the window, which is how the interactive harnesses type -- or
/// to nothing typed on this surface (IME text, injected characters), which
/// is refused. Each key press states how many units may follow it, replacing
/// whatever an earlier key left: an allowance that accumulated across keys is
/// how a dead key used to leave a unit behind that let the next Enter,
/// Backspace or Ctrl chord through a second time.
pub const DeferredCharState = struct {
    pending_units: usize = 0,
    /// The high half of a surrogate pair whose low half comes with the next
    /// key press: `SendInput` delivers an astral character as two VK_PACKET
    /// keys.
    high_surrogate: ?u16 = null,
    /// The key whose press only latched a dead key. That press sent nothing,
    /// so its release is not sent either: a Kitty `report_events` client
    /// would see a release for a key it never saw pressed.
    dead_key_vk: ?UINT = null,
    /// Under Win32 input records, the key whose press was a dead key. Its
    /// release record carries the accent once, as Windows Terminal's does
    /// (`_CharacterFromKeyEvent` keeps the first unit): the layout reads the
    /// latched accent back twice at that point (measured on
    /// US-International, `''`), and the console host's own break records
    /// for it are two, one of them attributed to the next key.
    dead_record_vk: ?UINT = null,

    pub fn expect(self: *DeferredCharState, units: usize) void {
        self.pending_units = units;
        if (units == 0) self.high_surrogate = null;
    }

    pub fn clear(self: *DeferredCharState) void {
        self.* = .{};
    }

    pub fn consumeCodeUnit(
        self: *DeferredCharState,
        code_unit: u16,
        ime_composing: bool,
    ) ?u21 {
        if (ime_composing) {
            self.clear();
            return null;
        }
        if (self.pending_units == 0) {
            self.high_surrogate = null;
            return null;
        }
        self.pending_units -= 1;

        if (self.high_surrogate) |high| {
            if (!std.unicode.utf16IsLowSurrogate(code_unit)) {
                self.clear();
                return null;
            }
            const codepoint = std.unicode.utf16DecodeSurrogatePair(
                &.{ high, code_unit },
            ) catch {
                self.clear();
                return null;
            };
            self.high_surrogate = null;
            return codepoint;
        }

        if (std.unicode.utf16IsHighSurrogate(code_unit)) {
            self.high_surrogate = code_unit;
            return null;
        }
        if (std.unicode.utf16IsLowSurrogate(code_unit)) {
            self.clear();
            return null;
        }

        return code_unit;
    }
};

pub const Win32KeyMessage = struct {
    event: input.KeyEvent,
    deferred_utf16_units: usize = 0,

    /// Translated key text travels inline, not as a slice. `event.utf8` is a
    /// borrowed slice and `keyEventFromWin32Message` returns its message by
    /// value, so a slice into the `KeyText` local it translated from dangles
    /// the instant it returns. The bytes are carried here instead and the
    /// slice is rebased by `bindText` once the value has landed in the frame
    /// that actually uses it.
    text: [text_capacity]u8 = @as([text_capacity]u8, @splat(0)),
    text_len: usize = 0,

    /// Point `event.utf8` at this value's own storage. Must be called on the
    /// caller's copy, after the message has been returned, and that copy must
    /// outlive every use of `event.utf8`.
    pub fn bindText(self: *Win32KeyMessage) void {
        self.event.utf8 = self.text[0..self.text_len];
    }
};

pub fn lParamBits(lParam: LPARAM) usize {
    return @as(usize, @bitCast(lParam));
}

pub fn highWord(value: usize) u16 {
    return @truncate((value >> 16) & 0xFFFF);
}

/// The button an X button message's wParam names. Back and forward are
/// buttons 8 and 9, as X11 numbers them and upstream's GTK and macOS
/// runtimes report them; 4 and 5 are the vertical wheel, which a program
/// reading mouse reports would scroll for.
pub fn xMouseButton(wParam: usize) ?input.MouseButton {
    return switch (highWord(wParam)) {
        c.XBUTTON1 => .eight,
        c.XBUTTON2 => .nine,
        else => null,
    };
}

fn scanCodeFromLParam(lParam: LPARAM) u32 {
    return @as(u32, highWord(lParamBits(lParam))) & 0xFF;
}

fn isExtendedKey(lParam: LPARAM) bool {
    return (lParamBits(lParam) & c.KF_EXTENDED) != 0;
}

fn isRepeatedKey(lParam: LPARAM) bool {
    return (lParamBits(lParam) & c.KF_REPEAT) != 0;
}

pub fn readSystemWheelSetting(action: UINT, fallback: u32) u32 {
    var value: UINT = fallback;
    if (sys.SystemParametersInfoW(action, 0, @ptrCast(&value), 0) == 0) {
        return fallback;
    }
    return value;
}

pub fn wheelDeltaFromWParam(wParam: WPARAM) i16 {
    const bits = @as(usize, @intCast(wParam));
    return @bitCast(highWord(bits));
}

fn wheelSettingForAxis(settings: SystemWheelSettings, axis: MouseWheelAxis) u32 {
    return switch (axis) {
        .vertical => settings.lines,
        .horizontal => settings.chars,
    };
}

fn wheelUnitSize(ctx: WheelNormalizationContext, axis: MouseWheelAxis) f64 {
    const dim: u32 = switch (axis) {
        .vertical => ctx.cell_size.height,
        .horizontal => ctx.cell_size.width,
    };
    return @floatFromInt(@max(dim, 1));
}

fn wheelViewportSize(ctx: WheelNormalizationContext, axis: MouseWheelAxis) f64 {
    const dim: u32 = switch (axis) {
        .vertical => ctx.viewport.height,
        .horizontal => ctx.viewport.width,
    };
    const viewport: f64 = @floatFromInt(@max(dim, 1));
    const unit = wheelUnitSize(ctx, axis);
    return @max(unit, viewport - unit);
}

pub fn normalizeWheelDelta(
    ctx: WheelNormalizationContext,
    axis: MouseWheelAxis,
    delta: i16,
) NormalizedWheelScroll {
    if (delta == 0) return .{};

    const precision = @rem(delta, c.WHEEL_DELTA) != 0;
    const notch_delta = @as(f64, @floatFromInt(delta)) / c.WHEEL_DELTA;
    const pixels = if (precision)
        notch_delta * wheelUnitSize(ctx, axis)
    else discrete: {
        const setting = wheelSettingForAxis(ctx.settings, axis);
        if (setting == 0) return .{};

        break :discrete if (setting == c.WHEEL_PAGESCROLL)
            notch_delta * wheelViewportSize(ctx, axis)
        else
            notch_delta * @as(f64, @floatFromInt(setting)) * wheelUnitSize(ctx, axis);
    };

    return switch (axis) {
        .vertical => .{
            .yoff = pixels,
            .mods = .{
                .precision = precision,
                .pixel_delta = true,
            },
        },
        .horizontal => .{
            .xoff = pixels,
            .mods = .{
                .precision = precision,
                .pixel_delta = true,
            },
        },
    };
}

/// The keyboard state a test pinned on this thread (`TestingKeyboard`). The
/// readers below report it instead of the live keyboard, so a test does not
/// depend on which keys the user holds or whether NumLock is on while it runs.
threadlocal var testing_pinned_state: ?[256]u8 = null;

fn pinnedKeyboardState() ?*const [256]u8 {
    if (builtin.is_test) {
        if (testing_pinned_state) |*state| return state;
    }
    return null;
}

/// The pinned state of one key: 0 for a virtual key outside the table, as
/// `GetKeyState` answers.
fn pinnedKey(vk: i32) ?u8 {
    const state = pinnedKeyboardState() orelse return null;
    return state[std.math.cast(u8, vk) orelse return 0];
}

pub const KeyMods = docked_search.Mods;

/// The modifiers held for the key message being handled, as the chrome's
/// key rules and the docked search take them. A test pins them with
/// `TestingKeyboard`; AltGr reads as Ctrl plus Alt.
pub fn chromeKeyMods() KeyMods {
    return .{
        .shift = keyPressed(c.VK_SHIFT),
        .ctrl = keyPressed(c.VK_CONTROL),
        .alt = keyPressed(c.VK_MENU),
    };
}

pub const FocusStep = enum { next, previous };

/// Tab and Shift+Tab, which move through a chrome region's stops. Ctrl+Tab
/// and Alt+Tab are other chords.
pub fn tabFocusStep(vk: WPARAM, mods: KeyMods) ?FocusStep {
    if (vk != c.VK_TAB or mods.ctrl or mods.alt) return null;
    return if (mods.shift) .previous else .next;
}

test "win32 Tab and Shift+Tab step through chrome stops; Ctrl, Alt and other keys do not" {
    try std.testing.expectEqual(@as(?FocusStep, .next), tabFocusStep(c.VK_TAB, .{}));
    try std.testing.expectEqual(@as(?FocusStep, .previous), tabFocusStep(c.VK_TAB, .{ .shift = true }));
    try std.testing.expectEqual(@as(?FocusStep, null), tabFocusStep(c.VK_TAB, .{ .ctrl = true }));
    try std.testing.expectEqual(@as(?FocusStep, null), tabFocusStep(c.VK_TAB, .{ .alt = true }));
    try std.testing.expectEqual(@as(?FocusStep, null), tabFocusStep(c.VK_TAB, .{ .shift = true, .ctrl = true }));
    try std.testing.expectEqual(@as(?FocusStep, null), tabFocusStep(c.VK_RETURN, .{}));
}

pub fn keyPressed(vk: i32) bool {
    if (pinnedKey(vk)) |key| return (key & 0x80) != 0;
    return sys.GetKeyState(vk) < 0;
}

fn keyToggled(vk: i32) bool {
    if (pinnedKey(vk)) |key| return (key & 1) != 0;
    return (sys.GetKeyState(vk) & 1) != 0;
}

fn modsFromKeyboardState(state: *const [256]u8) input.Mods {
    const pressed = struct {
        fn check(state_: *const [256]u8, vk: usize) bool {
            return (state_[vk] & 0x80) != 0;
        }
    };

    return .{
        .shift = pressed.check(state, c.VK_SHIFT),
        .ctrl = pressed.check(state, c.VK_CONTROL),
        .alt = pressed.check(state, c.VK_MENU),
        .super = pressed.check(state, c.VK_LWIN) or pressed.check(state, c.VK_RWIN),
        .caps_lock = (state[c.VK_CAPITAL] & 1) != 0,
        .num_lock = (state[c.VK_NUMLOCK] & 1) != 0,
        .sides = .{
            .shift = if (pressed.check(state, c.VK_RSHIFT)) .right else .left,
            .ctrl = if (pressed.check(state, c.VK_RCONTROL)) .right else .left,
            .alt = if (pressed.check(state, c.VK_RMENU)) .right else .left,
            .super = if (pressed.check(state, c.VK_RWIN)) .right else .left,
        },
    };
}

/// Windows synthesizes left Ctrl + right Alt whenever AltGr is pressed on a
/// layout that has one. That pair is a layout shift, not a Ctrl+Alt chord.
fn isAltGr(mods: input.Mods) bool {
    return mods.ctrl and mods.alt and
        mods.sides.ctrl == .left and mods.sides.alt == .right;
}

/// Whether the active layout defines any AltGr mappings.
///
/// Windows only injects the synthetic left Ctrl on layouts that have an AltGr,
/// so on a layout without one (plain US, for instance) a left Ctrl plus right
/// Alt can only be a chord the user physically pressed, and collapsing it would
/// silently turn `ctrl+ralt+x` into a literal "x". Probing is cheap and needs no
/// cached state: it only runs while both keys are held, and the answer follows
/// the layout automatically because it is measured from the layout itself.
fn layoutHasAltGrMappings() bool {
    var state: [256]u8 = @as([256]u8, @splat(0));
    state[c.VK_CONTROL] = 0x80;
    state[c.VK_LCONTROL] = 0x80;
    state[c.VK_MENU] = 0x80;
    state[c.VK_RMENU] = 0x80;

    // The printable ranges plus the OEM keys cover every key layouts actually
    // put an AltGr character on.
    for (c.VK_0..c.VK_9 + 1) |vk| {
        if (altGrProbeProducesText(@intCast(vk), &state)) return true;
    }
    for (c.VK_A..c.VK_Z + 1) |vk| {
        if (altGrProbeProducesText(@intCast(vk), &state)) return true;
    }
    for (c.VK_OEM_1..c.VK_OEM_7 + 1) |vk| {
        if (altGrProbeProducesText(@intCast(vk), &state)) return true;
    }
    return altGrProbeProducesText(c.VK_OEM_102, &state);
}

fn altGrProbeProducesText(vk: UINT, state: *const [256]u8) bool {
    return probeAltGrShiftStates(vk, state, altGrProbeProducesTextForState);
}

fn probeAltGrShiftStates(
    vk: UINT,
    state: *const [256]u8,
    comptime probe: anytype,
) bool {
    if (probe(vk, state)) return true;

    var shifted = state.*;
    shifted[c.VK_SHIFT] = 0x80;
    shifted[c.VK_LSHIFT] = 0x80;
    return probe(vk, &shifted);
}

fn altGrProbeProducesTextForState(vk: UINT, state: *const [256]u8) bool {
    var utf16: [4]u16 = @as([4]u16, @splat(0));
    const scan_code = sys.MapVirtualKeyW(vk, c.MAPVK_VK_TO_VSC);
    return translateKeyTextToUnicode(vk, scan_code, state, &utf16) != 0;
}

fn testingShiftOnlyAltGrProbe(_: UINT, state: *const [256]u8) bool {
    return state[c.VK_SHIFT] & 0x80 != 0 and
        state[c.VK_LSHIFT] & 0x80 != 0;
}

test "win32 AltGr layout probe checks shifted mappings" {
    const state: [256]u8 = @as([256]u8, @splat(0));
    try std.testing.expect(probeAltGrShiftStates(
        c.VK_A,
        &state,
        testingShiftOnlyAltGrProbe,
    ));
}

/// Drop the Ctrl+Alt that Windows synthesizes for AltGr. Reporting it verbatim
/// makes the encoder treat every AltGr combination as a Ctrl+Alt chord, which
/// encodes as ESC plus a C0 byte -- that is why AltGr+backspace arrived as
/// "Alt + Control" instead of a plain backspace. The raw keyboard state is left
/// untouched so the layout translation still produces the AltGr character.
fn withoutSyntheticAltGr(mods: input.Mods) input.Mods {
    if (!isAltGr(mods)) return mods;
    var result = mods;
    result.ctrl = false;
    result.alt = false;
    result.sides.ctrl = .left;
    result.sides.alt = .left;
    return result;
}

/// Apply the AltGr collapse only when the active layout actually has an AltGr.
/// The layout probe is behind the cheap modifier check so it only runs while
/// left Ctrl and right Alt are both held.
fn normalizeAltGrMods(mods: input.Mods) input.Mods {
    if (!isAltGr(mods)) return mods;
    if (!layoutHasAltGrMappings()) return mods;
    return withoutSyntheticAltGr(mods);
}

fn bindingModsOverride(raw_mods: input.Mods, encoded_mods: input.Mods) ?input.Mods {
    return if (!raw_mods.equal(encoded_mods)) raw_mods else null;
}

fn fallbackMods() input.Mods {
    return .{
        .shift = keyPressed(c.VK_SHIFT),
        .ctrl = keyPressed(c.VK_CONTROL),
        .alt = keyPressed(c.VK_MENU),
        .super = keyPressed(c.VK_LWIN) or keyPressed(c.VK_RWIN),
        .caps_lock = keyToggled(c.VK_CAPITAL),
        .num_lock = keyToggled(c.VK_NUMLOCK),
        .sides = .{
            .shift = if (keyPressed(c.VK_RSHIFT)) .right else .left,
            .ctrl = if (keyPressed(c.VK_RCONTROL)) .right else .left,
            .alt = if (keyPressed(c.VK_RMENU)) .right else .left,
            .super = if (keyPressed(c.VK_RWIN)) .right else .left,
        },
    };
}

fn currentKeyboardState(state: *[256]u8) ?*const [256]u8 {
    if (pinnedKeyboardState()) |pinned| {
        state.* = pinned.*;
        return state;
    }
    if (sys.GetKeyboardState(state) == 0) return null;
    return state;
}

fn currentModsFromKeyboardState(state: ?*const [256]u8) input.Mods {
    return if (state) |keyboard_state| modsFromKeyboardState(keyboard_state) else fallbackMods();
}

pub fn currentMods() input.Mods {
    var state: [256]u8 = @as([256]u8, @splat(0));
    return currentModsFromKeyboardState(currentKeyboardState(&state));
}

fn quickSelectAltGrPressed(state: *const [256]u8) bool {
    return (state[c.VK_RMENU] & 0x80) != 0 and
        (state[c.VK_CONTROL] & 0x80) != 0;
}

fn quickSelectActionModsFromKeyboardState(state: *const [256]u8) input.Mods {
    return normalizeAltGrMods(modsFromKeyboardState(state));
}

pub fn quickSelectActionMods() input.Mods {
    var state: [256]u8 = @as([256]u8, @splat(0));
    if (currentKeyboardState(&state)) |keyboard_state| {
        return quickSelectActionModsFromKeyboardState(keyboard_state);
    }

    return normalizeAltGrMods(fallbackMods());
}

/// Translate a key event into the single printable ASCII character a
/// quick-select label is typed with, or null when the key is not one.
///
/// Ctrl and Alt select the action a completed label performs, so ordinary
/// action modifiers are masked before translation. AltGr is preserved because
/// Windows represents it as synthetic Ctrl + right Alt and layouts need that
/// chord to produce printable label characters.
pub fn quickSelectAsciiFromKey(wParam: WPARAM, lParam: LPARAM) ?u8 {
    const vk: UINT = @intCast(wParam & 0xFFFF);
    var state: [256]u8 = @as([256]u8, @splat(0));
    const keyboard_state = currentKeyboardState(&state) orelse {
        const codepoint = unshiftedCodepointForVirtualKey(vk);
        return if (codepoint >= 0x20 and codepoint < 0x7F)
            @intCast(codepoint)
        else
            null;
    };

    if (!quickSelectAltGrPressed(keyboard_state)) {
        state[c.VK_CONTROL] = 0;
        state[c.VK_LCONTROL] = 0;
        state[c.VK_RCONTROL] = 0;
        state[c.VK_MENU] = 0;
        state[c.VK_LMENU] = 0;
        state[c.VK_RMENU] = 0;
    }
    var translation_mods = modsFromKeyboardState(keyboard_state);
    if (quickSelectAltGrPressed(keyboard_state)) {
        // Preserve the raw Ctrl+right-Alt keyboard state for ToUnicodeEx, but
        // prevent translateKeyText's ordinary Ctrl-chord remasking from
        // stripping the layout's AltGr mapping back to the unmodified key.
        translation_mods.ctrl = false;
        translation_mods.alt = false;
    }
    const translated = translateKeyText(
        vk,
        lParam,
        translation_mods,
        keyboard_state,
        null,
    );
    if (translated.len != 1) return null;
    const char = translated.utf8[0];
    return if (char >= 0x20 and char < 0x7F) char else null;
}

fn keyFromVirtualKey(vk: UINT, lParam: LPARAM) input.Key {
    return switch (vk) {
        c.VK_BACK => .backspace,
        c.VK_TAB => .tab,
        c.VK_RETURN => if (isExtendedKey(lParam)) .numpad_enter else .enter,
        c.VK_SHIFT => if (scanCodeFromLParam(lParam) == 0x36) .shift_right else .shift_left,
        c.VK_LSHIFT => .shift_left,
        c.VK_RSHIFT => .shift_right,
        c.VK_CONTROL, c.VK_LCONTROL => if (isExtendedKey(lParam) or vk == c.VK_RCONTROL) .control_right else .control_left,
        c.VK_RCONTROL => .control_right,
        c.VK_MENU, c.VK_LMENU => if (isExtendedKey(lParam) or vk == c.VK_RMENU) .alt_right else .alt_left,
        c.VK_RMENU => .alt_right,
        c.VK_PAUSE => .pause,
        c.VK_CAPITAL => .caps_lock,
        c.VK_ESCAPE => .escape,
        c.VK_SPACE => .space,
        c.VK_PRIOR => .page_up,
        c.VK_NEXT => .page_down,
        c.VK_END => .end,
        c.VK_HOME => .home,
        c.VK_LEFT => .arrow_left,
        c.VK_UP => .arrow_up,
        c.VK_RIGHT => .arrow_right,
        c.VK_DOWN => .arrow_down,
        c.VK_SNAPSHOT => .print_screen,
        c.VK_INSERT => .insert,
        c.VK_DELETE => .delete,
        c.VK_LWIN => .meta_left,
        c.VK_RWIN => .meta_right,
        c.VK_APPS => .context_menu,
        c.VK_MULTIPLY => .numpad_multiply,
        c.VK_ADD => .numpad_add,
        c.VK_SEPARATOR => .numpad_separator,
        c.VK_SUBTRACT => .numpad_subtract,
        c.VK_DECIMAL => .numpad_decimal,
        c.VK_DIVIDE => .numpad_divide,
        c.VK_NUMLOCK => .num_lock,
        c.VK_SCROLL => .scroll_lock,
        c.VK_OEM_1 => .semicolon,
        c.VK_OEM_PLUS => .equal,
        c.VK_OEM_COMMA => .comma,
        c.VK_OEM_MINUS => .minus,
        c.VK_OEM_PERIOD => .period,
        c.VK_OEM_2 => .slash,
        c.VK_OEM_3 => .backquote,
        c.VK_OEM_4 => .bracket_left,
        c.VK_OEM_5 => .backslash,
        c.VK_OEM_6 => .bracket_right,
        c.VK_OEM_7 => .quote,
        // The `<>|` key beside left Shift on ISO keyboards, and the Brazilian
        // ABNT2 key beside right Shift. `hotkeyPhysicalVirtualKey` names them
        // the same way, so a global hotkey and a key event agree on the key.
        c.VK_OEM_102 => .intl_backslash,
        c.VK_ABNT_C1 => .intl_ro,
        c.VK_0...c.VK_9 => input.Key.fromASCII(@as(u8, @intCast('0' + (vk - c.VK_0)))) orelse .unidentified,
        c.VK_A...c.VK_Z => input.Key.fromASCII(@as(u8, @intCast('a' + (vk - c.VK_A)))) orelse .unidentified,
        c.VK_NUMPAD0...c.VK_NUMPAD9 => @fromBackingInt(@intCast(
            @backingInt(input.Key.numpad_0) + @as(c_int, @intCast(vk - c.VK_NUMPAD0)),
        )),
        c.VK_F1...c.VK_F24 => @fromBackingInt(@intCast(
            @backingInt(input.Key.f1) + @as(c_int, @intCast(vk - c.VK_F1)),
        )),
        else => .unidentified,
    };
}

fn unshiftedCodepointForVirtualKey(vk: UINT) u21 {
    return switch (vk) {
        c.VK_0...c.VK_9 => @as(u21, @intCast('0' + (vk - c.VK_0))),
        c.VK_A...c.VK_Z => @as(u21, @intCast('a' + (vk - c.VK_A))),
        c.VK_SPACE => ' ',
        c.VK_OEM_1 => ';',
        c.VK_OEM_PLUS => '=',
        c.VK_OEM_COMMA => ',',
        c.VK_OEM_MINUS => '-',
        c.VK_OEM_PERIOD => '.',
        c.VK_OEM_2 => '/',
        c.VK_OEM_3 => '`',
        c.VK_OEM_4 => '[',
        c.VK_OEM_5 => '\\',
        c.VK_OEM_6 => ']',
        c.VK_OEM_7 => '\'',
        else => 0,
    };
}

fn hotkeyModifiers(mods: input.Mods) UINT {
    var result: UINT = 0;
    if (mods.alt) result |= c.MOD_ALT;
    if (mods.ctrl) result |= c.MOD_CONTROL;
    if (mods.shift) result |= c.MOD_SHIFT;
    if (mods.super) result |= c.MOD_WIN;
    return result;
}

fn hotkeyPhysicalVirtualKey(key: input.Key) ?UINT {
    const key_int = @backingInt(key);
    if (key_int >= @backingInt(input.Key.key_a) and key_int <= @backingInt(input.Key.key_z)) {
        return c.VK_A + @as(UINT, @intCast(key_int - @backingInt(input.Key.key_a)));
    }
    if (key_int >= @backingInt(input.Key.digit_0) and key_int <= @backingInt(input.Key.digit_9)) {
        return c.VK_0 + @as(UINT, @intCast(key_int - @backingInt(input.Key.digit_0)));
    }
    if (key_int >= @backingInt(input.Key.numpad_0) and key_int <= @backingInt(input.Key.numpad_9)) {
        return c.VK_NUMPAD0 + @as(UINT, @intCast(key_int - @backingInt(input.Key.numpad_0)));
    }
    if (key_int >= @backingInt(input.Key.f1) and key_int <= @backingInt(input.Key.f24)) {
        return c.VK_F1 + @as(UINT, @intCast(key_int - @backingInt(input.Key.f1)));
    }

    return switch (key) {
        .backspace => c.VK_BACK,
        .tab => c.VK_TAB,
        .enter, .numpad_enter => c.VK_RETURN,
        .escape => c.VK_ESCAPE,
        .space => c.VK_SPACE,
        .page_up, .numpad_page_up => c.VK_PRIOR,
        .page_down, .numpad_page_down => c.VK_NEXT,
        .end, .numpad_end => c.VK_END,
        .home, .numpad_home => c.VK_HOME,
        .arrow_left, .numpad_left => c.VK_LEFT,
        .arrow_up, .numpad_up => c.VK_UP,
        .arrow_right, .numpad_right => c.VK_RIGHT,
        .arrow_down, .numpad_down => c.VK_DOWN,
        .print_screen => c.VK_SNAPSHOT,
        .insert, .numpad_insert => c.VK_INSERT,
        .delete, .numpad_delete => c.VK_DELETE,
        .meta_left => c.VK_LWIN,
        .meta_right => c.VK_RWIN,
        .context_menu => c.VK_APPS,
        .pause => c.VK_PAUSE,
        .caps_lock => c.VK_CAPITAL,
        .numpad_multiply => c.VK_MULTIPLY,
        .numpad_add => c.VK_ADD,
        .numpad_separator => c.VK_SEPARATOR,
        .numpad_subtract => c.VK_SUBTRACT,
        .numpad_decimal => c.VK_DECIMAL,
        .numpad_divide => c.VK_DIVIDE,
        .num_lock => c.VK_NUMLOCK,
        .scroll_lock => c.VK_SCROLL,
        .semicolon => c.VK_OEM_1,
        .equal => c.VK_OEM_PLUS,
        .comma => c.VK_OEM_COMMA,
        .minus => c.VK_OEM_MINUS,
        .period => c.VK_OEM_PERIOD,
        .slash => c.VK_OEM_2,
        .backquote => c.VK_OEM_3,
        .bracket_left => c.VK_OEM_4,
        .backslash => c.VK_OEM_5,
        .bracket_right => c.VK_OEM_6,
        .quote => c.VK_OEM_7,
        .intl_backslash => c.VK_OEM_102,
        .intl_ro => c.VK_ABNT_C1,
        else => null,
    };
}

const UnicodeHotkey = struct { vk: UINT, shift: bool };

/// The key that types `cp` on `layout`, and whether it takes Shift. Digits
/// stay on the digit keys, which AZERTY types them on with Shift. A character
/// the layout cannot type, or types only with AltGr, which `RegisterHotKey`
/// cannot tell from Ctrl+Alt, is taken from its US position; null when it has
/// none.
fn hotkeyUnicodeVirtualKey(cp: u21, layout: usize) ?UnicodeHotkey {
    const us = hotkeyUsVirtualKey(cp);
    if (cp >= '0' and cp <= '9') return us;
    const unit = std.math.cast(u16, cp) orelse return us;
    const scan: u16 = @bitCast(sys.VkKeyScanExW(unit, layout));
    if (scan == 0xFFFF) return us;
    // The high byte is the shift state: 1 is Shift, 2 Ctrl, 4 Alt.
    const shift_state = scan >> 8;
    if (shift_state > 1) return us;
    return .{ .vk = scan & 0xFF, .shift = shift_state == 1 };
}

fn hotkeyUsVirtualKey(cp: u21) ?UnicodeHotkey {
    return switch (cp) {
        'a'...'z' => .{ .vk = c.VK_A + @as(UINT, @intCast(cp - 'a')), .shift = false },
        '0'...'9' => .{ .vk = c.VK_0 + @as(UINT, @intCast(cp - '0')), .shift = false },
        ')' => .{ .vk = c.VK_0, .shift = true },
        '!' => .{ .vk = c.VK_0 + 1, .shift = true },
        '@' => .{ .vk = c.VK_0 + 2, .shift = true },
        '#' => .{ .vk = c.VK_0 + 3, .shift = true },
        '$' => .{ .vk = c.VK_0 + 4, .shift = true },
        '%' => .{ .vk = c.VK_0 + 5, .shift = true },
        '^' => .{ .vk = c.VK_0 + 6, .shift = true },
        '&' => .{ .vk = c.VK_0 + 7, .shift = true },
        '*' => .{ .vk = c.VK_0 + 8, .shift = true },
        '(' => .{ .vk = c.VK_0 + 9, .shift = true },
        ' ' => .{ .vk = c.VK_SPACE, .shift = false },
        ';' => .{ .vk = c.VK_OEM_1, .shift = false },
        ':' => .{ .vk = c.VK_OEM_1, .shift = true },
        '=' => .{ .vk = c.VK_OEM_PLUS, .shift = false },
        '+' => .{ .vk = c.VK_OEM_PLUS, .shift = true },
        ',' => .{ .vk = c.VK_OEM_COMMA, .shift = false },
        '<' => .{ .vk = c.VK_OEM_COMMA, .shift = true },
        '-' => .{ .vk = c.VK_OEM_MINUS, .shift = false },
        '_' => .{ .vk = c.VK_OEM_MINUS, .shift = true },
        '.' => .{ .vk = c.VK_OEM_PERIOD, .shift = false },
        '>' => .{ .vk = c.VK_OEM_PERIOD, .shift = true },
        '/' => .{ .vk = c.VK_OEM_2, .shift = false },
        '?' => .{ .vk = c.VK_OEM_2, .shift = true },
        '`' => .{ .vk = c.VK_OEM_3, .shift = false },
        '~' => .{ .vk = c.VK_OEM_3, .shift = true },
        '[' => .{ .vk = c.VK_OEM_4, .shift = false },
        '{' => .{ .vk = c.VK_OEM_4, .shift = true },
        '\\' => .{ .vk = c.VK_OEM_5, .shift = false },
        '|' => .{ .vk = c.VK_OEM_5, .shift = true },
        ']' => .{ .vk = c.VK_OEM_6, .shift = false },
        '}' => .{ .vk = c.VK_OEM_6, .shift = true },
        '\'' => .{ .vk = c.VK_OEM_7, .shift = false },
        '"' => .{ .vk = c.VK_OEM_7, .shift = true },
        else => null,
    };
}

pub fn hotkeySpecForTrigger(trigger: input.Binding.Trigger) ?GlobalHotkeySpec {
    var mods = trigger.mods.binding();
    const vk = switch (trigger.key) {
        .catch_all => return null,
        .physical => |key| hotkeyPhysicalVirtualKey(key) orelse return null,
        .unicode => |cp| unicode: {
            // Case does not count, as for a key pressed in the window.
            const folded = input.Trigger.foldedCodepoint(cp);
            const key_cp = if (folded[1] == 0) folded[0] else cp;
            const mapped = hotkeyUnicodeVirtualKey(key_cp, sys.GetKeyboardLayout(0)) orelse return null;
            if (mapped.shift) mods.shift = true;
            break :unicode mapped.vk;
        },
    };

    return .{
        .modifiers = hotkeyModifiers(mods),
        .vk = vk,
    };
}

pub fn hotkeySpecEql(a: GlobalHotkeySpec, b: GlobalHotkeySpec) bool {
    return a.modifiers == b.modifiers and a.vk == b.vk;
}

pub fn hotkeyRegistrationFailureReason(err: windows.Win32Error) []const u8 {
    return switch (err) {
        .HOTKEY_ALREADY_REGISTERED => "already registered by another app or another noctty instance",
        .ACCESS_DENIED => "access denied; hotkey may be reserved, occupied by an elevated app, or blocked by policy",
        .INVALID_PARAMETER => "invalid modifier or virtual-key combination",
        else => "unknown Win32 RegisterHotKey failure",
    };
}

fn isControlCodepoint(codepoint: u21) bool {
    return codepoint < 0x20 or codepoint == 0x7F;
}

fn utf16CodeUnitCount(codepoint: u21) usize {
    if (codepoint == 0) return 0;
    return if (codepoint <= std.math.maxInt(u16)) 1 else 2;
}

/// Whether plain typed text should be committed as characters after the
/// physical key event instead of travelling on it.
///
/// `allow_defer` is false while a Kitty `report_all` client is active. The
/// character commit event carries no physical key and no modifiers,
/// so deferring would split one keystroke into a press with identity but no
/// text and a commit with text but no identity, and the release would never
/// pair with either. AltGr needs no exception here: the synthetic Ctrl+Alt pair
/// has already been collapsed by `normalizeAltGrMods` on layouts that have an
/// AltGr, so the physical event carries the layout text (`@` for German
/// `AltGr+Q`) with empty modifiers and the same key identity as its release.
fn shouldDeferTextToCharMessage(
    action: input.Action,
    key: input.Key,
    mods: input.Mods,
    translated: KeyText,
    allow_defer: bool,
) bool {
    if (action == .release) return false;
    if (!allow_defer) return false;
    // AltGr has already been normalized for layouts that use it. Any
    // modifiers still present here describe a terminal chord.
    if (mods.super or mods.ctrl or mods.alt) return false;
    if (key.modifier()) return false;

    switch (key) {
        .enter, .numpad_enter, .backspace, .tab, .escape => return false,
        else => {},
    }

    if (translated.deferred_utf16_units == 0) return false;
    if (translated.len > 0) return true;
    if (translated.unshifted_codepoint == 0) return true;
    return !isControlCodepoint(translated.unshifted_codepoint);
}

/// Plain text is committed as characters after the key event unless the
/// text has to ride on the physical key: under a Kitty `report_all` client,
/// and while key events are sent as Win32 input records, whose key down
/// carries the key and the characters it typed in one record. IME
/// composition keeps deferring either way: its commit is text without a
/// physical key by design.
pub fn deferPlainTextToCharMessage(text_on_key: bool, ime_composing: bool) bool {
    return !text_on_key or ime_composing;
}

/// Whether the surface lets a `WM_SYSCHAR` fall through to `DefWindowProc`.
///
/// `TranslateMessage` turns the `WM_SYSKEYDOWN` of an Alt chord into a
/// `WM_SYSCHAR`. The chord was already encoded from the key message, so the
/// character carries nothing the terminal still needs, and `DefWindowProc`
/// answers it with `SC_KEYMENU`: on a window without a menu bar that is a
/// menu loop that matches no mnemonic and plays the shell's default beep
/// (#250). Only Alt+Space is let through, because Windows reserves it for
/// the window menu and that menu is how a keyboard-only user moves or
/// resizes the window; the caller still checks that the window has one.
pub fn sysCharOpensWindowMenu(code_unit: u16) bool {
    return code_unit == ' ';
}

/// Whether a `WM_MENUCHAR` came from the menu loop `SC_KEYMENU` runs on a
/// window with no menu bar, rather than from a menu that is actually open.
///
/// `menu_flags` is the high word of `wParam`. A menu that is actually open
/// carries `MF_POPUP` (the window menu after Alt+Space reports
/// `MF_SYSMENU | MF_POPUP`, measured); the phantom loop that follows an Alt
/// chord on a menu-less window carries `MF_SYSMENU` alone (measured).
/// Nothing in that loop can match, so the only thing the default reply
/// (`MNC_IGNORE`) adds is the shell's beep; answering `MNC_CLOSE` ends it
/// silently. A menu bar (`menu_flags == 0`) is left to the default too:
/// this runtime has none, and if one is ever added its unmatched mnemonics
/// should behave like a menu bar's, not vanish.
pub fn menuCharClosesPhantomMenu(menu_flags: u32) bool {
    return (menu_flags & c.MF_SYSMENU) != 0 and (menu_flags & c.MF_POPUP) == 0;
}

fn applyTranslatedKeyText(
    result: *Win32KeyMessage,
    translated: KeyText,
    defer_text: bool,
) void {
    // Copy the bytes rather than slicing `translated`: it is a by-value
    // parameter whose storage does not outlive this call, and `result` is
    // about to be returned by value anyway. `event.utf8` is left empty here
    // and bound to the caller's own copy via `bindText`.
    @memcpy(result.text[0..translated.len], translated.utf8[0..translated.len]);
    result.text_len = translated.len;
    result.event.utf8 = "";
    result.event.consumed_mods = translated.consumed_mods;
    if (defer_text) {
        // Keep the physical-key event visible to bindings and modifier
        // state, and commit the text after it unless a binding consumed it.
        result.text_len = 0;
        result.event.consumed_mods = .{};
    }
    // A dead key is composing whether or not text is deferred: without the
    // flag the encoder would emit a bare `CSI <unshifted> u` for the accent
    // press before the composed character arrives.
    if (defer_text or translated.dead_key) {
        result.event.composing = true;
        result.deferred_utf16_units = translated.deferred_utf16_units;
    }
}

pub fn shouldAuthorizeDeferredCharMessage(effect: CoreSurface.InputEffect) bool {
    return effect == .ignored;
}

pub fn charCommitEvent(
    codepoint: u21,
    lParam: LPARAM,
    utf8_buf: *[8]u8,
) ?input.KeyEvent {
    const utf8_len = std.unicode.utf8Encode(codepoint, utf8_buf) catch return null;
    return .{
        .action = if (isRepeatedKey(lParam)) .repeat else .press,
        .key = .unidentified,
        .mods = .{},
        .unshifted_codepoint = codepoint,
        .utf8 = utf8_buf[0..utf8_len],
    };
}

fn translateKeyTextToUnicode(
    vk: UINT,
    scan_code: UINT,
    state: *const [256]u8,
    utf16: *[4]u16,
) i32 {
    // TranslateMessage owns the stateful dead-key composition path. This
    // helper only probes text metadata for key events, so it must not consume
    // or reset the layout's pending dead key.
    return sys.ToUnicode(vk, scan_code, state, utf16, utf16.len, c.TO_UNICODE_NO_STATE_CHANGE);
}

/// Which modifiers to blank out of a copy of the live keyboard state before
/// asking the layout to translate a key.
const KeyStateMask = struct {
    /// Clear Ctrl and Alt (including the synthetic AltGr pair).
    control: bool = false,
    /// Clear Shift. Implies `caps_lock`, because the two together are what
    /// "unshifted" means.
    shift: bool = false,
    /// Clear Caps Lock on its own.
    ///
    /// Caps Lock must not change the identity of a control chord: fixterms
    /// sends the fixterms-excluded letters as CSI u built from the event text,
    /// so leaving Caps Lock live would encode ctrl+m as `CSI 77;5u` ("M")
    /// instead of `CSI 109;5u` ("m") purely because the lock was on.
    caps_lock: bool = false,
};

fn maskedKeyboardState(state: *const [256]u8, mask: KeyStateMask) [256]u8 {
    var copy = state.*;
    if (mask.control) {
        copy[c.VK_CONTROL] = 0;
        copy[c.VK_LCONTROL] = 0;
        copy[c.VK_RCONTROL] = 0;
        copy[c.VK_MENU] = 0;
        copy[c.VK_LMENU] = 0;
        copy[c.VK_RMENU] = 0;
    }
    if (mask.shift) {
        copy[c.VK_SHIFT] = 0;
        copy[c.VK_LSHIFT] = 0;
        copy[c.VK_RSHIFT] = 0;
    }
    if (mask.shift or mask.caps_lock) copy[c.VK_CAPITAL] = 0;
    return copy;
}

/// Decode the UTF-16 units the layout produced into a single codepoint,
/// rejecting control characters. Control results are dropped because the core
/// encoder derives C0 bytes itself from the key and modifiers.
fn printableCodepoint(units: []const u16) ?u21 {
    if (units.len == 0) return null;
    const codepoint: u21 = cp: {
        if (units.len >= 2 and
            std.unicode.utf16IsHighSurrogate(units[0]) and
            std.unicode.utf16IsLowSurrogate(units[1]))
        {
            break :cp std.unicode.utf16DecodeSurrogatePair(
                &.{ units[0], units[1] },
            ) catch return null;
        }
        break :cp units[0];
    };
    if (isControlCodepoint(codepoint)) return null;
    return codepoint;
}

/// Decode every UTF-16 unit the layout produced into `buf` and return the
/// UTF-8 length. The whole result is rejected (0) when any codepoint is a
/// control character, because the core encoder derives C0 bytes itself from
/// the key and modifiers, or when a surrogate is unpaired.
fn printableText(units: []const u16, buf: *[text_capacity]u8) usize {
    var len: usize = 0;
    var i: usize = 0;
    while (i < units.len) {
        const codepoint: u21 = cp: {
            if (i + 1 < units.len and
                std.unicode.utf16IsHighSurrogate(units[i]) and
                std.unicode.utf16IsLowSurrogate(units[i + 1]))
            {
                const pair = std.unicode.utf16DecodeSurrogatePair(
                    &.{ units[i], units[i + 1] },
                ) catch return 0;
                i += 2;
                break :cp pair;
            }
            const unit = units[i];
            i += 1;
            break :cp unit;
        };
        if (isControlCodepoint(codepoint)) return 0;
        len += std.unicode.utf8Encode(codepoint, buf[len..]) catch return 0;
    }
    return len;
}

/// Translate `vk` against a masked copy of the keyboard state and return the
/// printable codepoint it produces, if any.
fn translatePrintableCodepoint(
    vk: UINT,
    scan_code: UINT,
    state: *const [256]u8,
    mask: KeyStateMask,
) ?u21 {
    const masked = maskedKeyboardState(state, mask);
    var utf16: [4]u16 = @as([4]u16, @splat(0));
    const count = translateKeyTextToUnicode(vk, scan_code, &masked, &utf16);
    if (count <= 0) return null;
    return printableCodepoint(utf16[0..@min(@as(usize, @intCast(count)), utf16.len)]);
}

/// The codepoint this key produces with every modifier cleared, taken from the
/// active layout so non-US layouts report their own key codes: ctrl+ő on a
/// Hungarian layout must report U+0151, not '['. Falls back to the static US
/// table when the layout produces nothing printable (dead keys, function keys).
///
/// This must be derived identically for press, repeat and release. The Kitty
/// encoder builds its key code from this field, so a press/release pair that
/// disagreed would look like two different keys to an application pairing them.
fn unshiftedCodepoint(
    vk: UINT,
    scan_code: UINT,
    keyboard_state: ?*const [256]u8,
) u21 {
    const state = keyboard_state orelse return unshiftedCodepointForVirtualKey(vk);
    return translatePrintableCodepoint(
        vk,
        scan_code,
        state,
        .{ .control = true, .shift = true },
    ) orelse unshiftedCodepointForVirtualKey(vk);
}

/// `typed` is what `TranslateMessage` queued for this key, or null where no
/// queue was consulted (the host's binding probes, quick select).
fn translateKeyText(
    vk: UINT,
    lParam: LPARAM,
    mods: input.Mods,
    keyboard_state: ?*const [256]u8,
    typed: ?*const TypedChars,
) KeyText {
    const state = keyboard_state orelse {
        const unshifted = unshiftedCodepointForVirtualKey(vk);
        return .{
            .unshifted_codepoint = unshifted,
            .deferred_utf16_units = utf16CodeUnitCount(unshifted),
        };
    };

    const scan_code = scanCodeFromLParam(lParam);

    var result: KeyText = .{
        .unshifted_codepoint = unshiftedCodepoint(vk, scan_code, state),
    };

    // Text for the event. Windows folds Ctrl into the layout translation
    // (ctrl+a becomes U+0001, ctrl+backspace becomes U+007F) or refuses to
    // translate at all (ctrl+comma yields nothing). Every other apprt hands the
    // core the *unmodified* layout text and lets key_encode derive the C0 byte
    // or the CSI u form, so re-translate Ctrl chords with Ctrl and Alt masked
    // out. Without this, ctrl+comma, ctrl+period, ctrl+m and friends reach the
    // encoder with no text at all and encode to nothing.
    // Caps Lock is masked with Ctrl but Shift is not: in a Ctrl chord Shift is
    // part of the chord the user typed, while Caps Lock is ambient state that
    // must not change which key the chord reports.
    if (mods.ctrl) {
        if (translatePrintableCodepoint(vk, scan_code, state, .{
            .control = true,
            .caps_lock = true,
        })) |cp| {
            result.len = std.unicode.utf8Encode(cp, &result.utf8) catch 0;
        }
        return result;
    }

    // Every other key types what TranslateMessage made of it: the composed
    // character after a dead key, nothing for the dead key itself.
    if (typed) |chars| if (chars.translated()) {
        if (chars.len == 0) {
            result.dead_key = true;
            return result;
        }
        result.deferred_utf16_units = chars.len;
        return withPrintableText(result, chars.slice(), mods);
    };

    // A key message TranslateMessage never saw. The layout has not latched
    // anything for it, so the probe reads the key as pressed.
    var utf16: [4]u16 = @as([4]u16, @splat(0));
    const count = translateKeyTextToUnicode(vk, scan_code, state, &utf16);
    if (count < 0) {
        result.dead_key = true;
        return result;
    }
    result.deferred_utf16_units = @intCast(count);
    return withPrintableText(
        result,
        utf16[0..@min(@as(usize, @intCast(count)), utf16.len)],
        mods,
    );
}

fn withPrintableText(translated: KeyText, units: []const u16, mods: input.Mods) KeyText {
    var result = translated;
    // Keep every unit the layout produced. A dead key that cannot combine with
    // this key yields the accent and the key together (`´x`); when the text
    // rides on the physical event, dropping the second character would lose
    // the key that was actually pressed.
    result.len = printableText(units, &result.utf8);
    // Shift is only consumed when the layout used it to produce the text.
    if (result.len > 0) result.consumed_mods = .{ .shift = mods.shift };
    return result;
}

fn packetKeyMessage(action: input.Action) Win32KeyMessage {
    const commit_pending = action != .release;
    return .{
        .event = .{
            .action = action,
            .key = .unidentified,
            .mods = .{},
            .consumed_mods = .{},
            .unshifted_codepoint = 0,
            .utf8 = "",
            .composing = commit_pending,
        },
        .deferred_utf16_units = if (commit_pending) 1 else 0,
    };
}

/// Build the key event for a `WM_(SYS)KEYDOWN` / `WM_(SYS)KEYUP` message.
/// The returned value owns its text; call `bindText` on the copy that will
/// outlive every read of `event.utf8`. `defer_plain_text` comes from
/// `deferPlainTextToCharMessage`.
///
/// This reads the key's text from a `ToUnicode` probe, which is right for
/// identifying a key but not for what it typed once translation has run; the
/// surface's own dispatch goes through `dispatchKeyMessage` instead.
pub fn keyEventFromWin32Message(
    msg: UINT,
    wParam: WPARAM,
    lParam: LPARAM,
    defer_plain_text: bool,
) ?Win32KeyMessage {
    return keyMessage(msg, wParam, lParam, defer_plain_text, null, false, false);
}

/// `dwControlKeyState` bits of a `KEY_EVENT_RECORD`.
pub const ControlKeyState = input.KeyEvent.Win32Record.ControlKeyState;

/// Bit 25 of a key message's `lParam`, which Windows sets on the key
/// messages of the left Ctrl it synthesizes for AltGr. The console host
/// ignores such a key message (windowio.cpp, `HandleKeyEvent`: "if alt-gr,
/// ignore"), so no record is made for it either.
const FAKE_KEYSTROKE: usize = 0x02000000;

/// The control key state the console host records for a key message
/// (microsoft/terminal src/host/input.cpp, `GetControlKeyState`): the
/// left and right Alt and Ctrl keys and Shift from the keyboard state, the
/// three lock toggles, and ENHANCED_KEY from bit 24 of `lParam`. The raw
/// state is used on purpose: an AltGr chord reports LEFT_CTRL_PRESSED and
/// RIGHT_ALT_PRESSED there too, and console clients tell AltGr apart by
/// exactly that pair.
fn controlKeyStateFromState(state: *const [256]u8, lParam: LPARAM) u16 {
    var cs: u16 = 0;
    for (control_keys_pressed) |key| {
        if ((state[key.vk] & 0x80) != 0) cs |= key.bit;
    }
    for (control_keys_toggled) |key| {
        if ((state[key.vk] & 1) != 0) cs |= key.bit;
    }
    if (isExtendedKey(lParam)) cs |= ControlKeyState.enhanced_key;
    return cs;
}

/// `controlKeyStateFromState` on the live keyboard state, or on
/// `GetKeyState` when `GetKeyboardState` failed.
fn controlKeyState(keyboard_state: ?*const [256]u8, lParam: LPARAM) u16 {
    if (keyboard_state) |state| return controlKeyStateFromState(state, lParam);
    var state: [256]u8 = @as([256]u8, @splat(0));
    for (control_keys_pressed) |key| {
        if (keyPressed(key.vk)) state[key.vk] = 0x80;
    }
    for (control_keys_toggled) |key| {
        if (keyToggled(key.vk)) state[key.vk] = 1;
    }
    return controlKeyStateFromState(&state, lParam);
}

const ControlKey = struct { vk: u8, bit: u16 };

/// The keys `controlKeyStateFromState` reads as held.
const control_keys_pressed = [_]ControlKey{
    .{ .vk = c.VK_LMENU, .bit = ControlKeyState.left_alt },
    .{ .vk = c.VK_RMENU, .bit = ControlKeyState.right_alt },
    .{ .vk = c.VK_LCONTROL, .bit = ControlKeyState.left_ctrl },
    .{ .vk = c.VK_RCONTROL, .bit = ControlKeyState.right_ctrl },
    .{ .vk = c.VK_SHIFT, .bit = ControlKeyState.shift },
};

/// The locks `controlKeyStateFromState` reads as toggled on.
const control_keys_toggled = [_]ControlKey{
    .{ .vk = c.VK_NUMLOCK, .bit = ControlKeyState.numlock_on },
    .{ .vk = c.VK_SCROLL, .bit = ControlKeyState.scrolllock_on },
    .{ .vk = c.VK_CAPITAL, .bit = ControlKeyState.capslock_on },
};

/// How a key release is translated for its record, following what the
/// console host's `TranslateMessageEx(TM_POSTCHARBREAKS)` produces: a
/// `WM_KEYUP` break is translated like the key down (Shift+Enter's key up
/// carries 13), a `WM_SYSKEYUP` gets no break (an Alt chord's key up carries
/// 0; measured for Alt+a and Alt+ö), and the release of a latched dead key
/// carries its accent once (see `DeferredCharState.dead_record_vk`).
const ReleaseTranslation = enum { none, full, first_unit };

/// The `KEY_EVENT_RECORD` fields for this key message, for Win32 input
/// mode. The console host builds one record per `WM_CHAR` a key message
/// produced, carrying the key's virtual key and scan code, and one record
/// with no character for a key that typed nothing (windowio.cpp,
/// `HandleKeyEvent`). Its input thread translates key breaks as well
/// (`TranslateMessageEx` with `TM_POSTCHARBREAKS`), so a key-up record
/// carries the character the key translates to at release: measured against
/// a real console window, Shift+Enter's key up is `uc=13`, AltGr+7's is `{`.
/// The units are what Windows typed: `TranslateMessage`'s characters when
/// the pump translated the key down (a Ctrl chord's control character,
/// nothing for a dead key), or the layout's translation of the key against
/// the live modifier state, which is also how a release and a key message
/// sent straight to the window are translated. `wRepeatCount` is the low
/// word of `lParam`, never below one.
fn win32KeyRecord(
    vk: UINT,
    lParam: LPARAM,
    action: input.Action,
    keyboard_state: ?*const [256]u8,
    typed: ?*const TypedChars,
    release: ReleaseTranslation,
) input.KeyEvent.Win32Record {
    var record: input.KeyEvent.Win32Record = .{
        .vk = @intCast(vk & 0xFFFF),
        .scan_code = @intCast(scanCodeFromLParam(lParam)),
        .control_key_state = controlKeyState(keyboard_state, lParam),
        .repeat_count = @max(1, @as(u16, @truncate(lParamBits(lParam) & 0xFFFF))),
    };
    if (action == .release and release == .none) return record;
    // A release has no queued characters; it is translated below.
    if (typed) |chars| if (action != .release and chars.translated()) {
        const len = @min(chars.len, record.units.len);
        @memcpy(record.units[0..len], chars.units[0..len]);
        record.units_len = @intCast(len);
        return record;
    };

    const state = keyboard_state orelse return record;
    var utf16: [4]u16 = @as([4]u16, @splat(0));
    const count = translateKeyTextToUnicode(vk, scanCodeFromLParam(lParam), state, &utf16);
    if (count <= 0) return record;
    var len: usize = @min(@as(usize, @intCast(count)), utf16.len);
    if (action == .release and release == .first_unit) len = 1;
    @memcpy(record.units[0..len], utf16[0..len]);
    record.units_len = @intCast(len);
    return record;
}

fn keyMessage(
    msg: UINT,
    wParam: WPARAM,
    lParam: LPARAM,
    defer_plain_text: bool,
    typed: ?*const TypedChars,
    win32_records: bool,
    latched_dead_key: bool,
) ?Win32KeyMessage {
    const action: input.Action = switch (msg) {
        c.WM_KEYUP, c.WM_SYSKEYUP => .release,
        c.WM_KEYDOWN, c.WM_SYSKEYDOWN => if (isRepeatedKey(lParam)) .repeat else .press,
        else => return null,
    };

    const vk: UINT = @intCast(wParam & 0xFFFF);
    // KEYEVENTF_UNICODE arrives as VK_PACKET followed by one WM_CHAR UTF-16
    // code unit. Commit that unit without consulting live keyboard modifiers
    // or ToUnicode; both belong to physical-key handling.
    if (vk == c.VK_PACKET) return packetKeyMessage(action);

    const key = keyFromVirtualKey(vk, lParam);
    var keyboard_state_storage: [256]u8 = @as([256]u8, @splat(0));
    const keyboard_state = currentKeyboardState(&keyboard_state_storage);
    const raw_mods = currentModsFromKeyboardState(keyboard_state);
    const mods = normalizeAltGrMods(raw_mods);

    var result: Win32KeyMessage = .{
        .event = .{
            .action = action,
            .key = key,
            .mods = mods,
            // Windows' synthetic Ctrl+right-Alt pair must remain visible to
            // bindings so a deferred AltGr key cannot match a plain binding,
            // and press/release hashes must use the same physical identity.
            // Terminal encoding still uses the normalized modifiers above.
            .binding_mods = bindingModsOverride(raw_mods, mods),
            // Derived for release events too, not just press/repeat: see
            // unshiftedCodepoint.
            .unshifted_codepoint = unshiftedCodepoint(
                vk,
                scanCodeFromLParam(lParam),
                keyboard_state,
            ),
            // Only while the terminal sends Win32 input records; the field
            // is what makes the encoder choose that form. No record for the
            // key messages the console host ignores: the left Ctrl Windows
            // synthesizes for AltGr (`FAKE_KEYSTROKE`), and a key the IME
            // took (`VK_PROCESSKEY`), whose text arrives as a commit.
            .win32 = if (win32_records and
                (lParamBits(lParam) & FAKE_KEYSTROKE) == 0 and
                vk != c.VK_PROCESSKEY)
                win32KeyRecord(
                    vk,
                    lParam,
                    action,
                    keyboard_state,
                    typed,
                    if (latched_dead_key) .first_unit else if (msg == c.WM_SYSKEYUP) .none else .full,
                )
            else
                null,
        },
    };

    if (action != .release) {
        const translated = translateKeyText(vk, lParam, mods, keyboard_state, typed);
        applyTranslatedKeyText(
            &result,
            translated,
            shouldDeferTextToCharMessage(action, key, mods, translated, defer_plain_text),
        );
    }

    return result;
}

/// Deliver a `WM_(SYS)KEYDOWN` / `WM_(SYS)KEYUP` to the core.
///
/// `typed` holds the characters `TranslateMessage` queued for this key
/// (`takeTypedChars`; empty for a release). Plain text that defers to a
/// character commit is committed from it right after the key event unless
/// the core handled the key; a key the core encodes from its own identity
/// (Enter, Backspace, Tab, Esc, Ctrl and Alt chords) does not type them,
/// apart from an accent a pending dead key left in front of it.
///
/// `win32_records` is true while the terminal sends key events as Win32
/// input records (`key_encode.Options.win32InputRecords`, and never during
/// IME composition): the key event then carries the `KEY_EVENT_RECORD`
/// fields, including every character the key typed, so no character is
/// committed after it. `defer_plain_text` must be false then.
///
/// `target` supplies `keyCallback(input.KeyEvent) !CoreSurface.InputEffect`
/// and `noteInput([]const u8) void`. A key typed into a pane whose child has
/// exited closes the pane inside `keyCallback` and frees the surface that owns
/// `chars`, so nothing is touched once it returns `.closed`.
pub fn dispatchKeyMessage(
    target: anytype,
    chars: *DeferredCharState,
    msg: UINT,
    wParam: WPARAM,
    lParam: LPARAM,
    defer_plain_text: bool,
    ime_composing: bool,
    win32_records: bool,
    typed: *const TypedChars,
) void {
    const vk: UINT = @intCast(wParam & 0xFFFF);
    // `message` lives for the rest of this function, which covers every read
    // of `event.utf8` below including the accessibility notification.
    var message = keyMessage(msg, wParam, lParam, defer_plain_text, typed, win32_records, chars.dead_record_vk == vk) orelse return;
    if (win32_records and vk != c.VK_PACKET) {
        // Remember a press that only latched a dead key for its release. A
        // press that typed something composed the accent or flushed it with
        // its own character; one that typed nothing (a modifier, a lock key,
        // an arrow) leaves it latched. An injected character (VK_PACKET)
        // is no key at all.
        chars.dead_record_vk = switch (message.event.action) {
            .release => if (chars.dead_record_vk == vk) null else chars.dead_record_vk,
            .press, .repeat => if (message.event.composing)
                vk
            else if (message.event.win32) |record|
                (if (record.units_len > 0) null else chars.dead_record_vk)
            else
                chars.dead_record_vk,
        };
    }
    if (chars.dead_key_vk == vk) switch (message.event.action) {
        // Its press only latched a dead key and sent nothing.
        .release => {
            chars.dead_key_vk = null;
            return;
        },
        // A dead key held down: the client has not seen it pressed yet.
        .repeat => message.event.action = .press,
        .press => {},
    };
    message.bindText();
    const event = message.event;

    if (event.action != .release and message.deferred_utf16_units == 0 and !win32_records) {
        // No text is committed after this key's event. An accent a dead key
        // could not combine with it is typed first, as in any other Windows
        // program: `'` then Enter types `'` and a line break, and Backspace
        // cancels the accent instead of deleting a character. A Win32 input
        // record carries the accent itself, one record per unit, as the
        // console host's own records do.
        const accent = typed.accentBeforeControl();
        if (accent.len > 0 and commitUnits(target, chars, accent, ime_composing, lParam) == .closed) return;
    }

    const effect = target.keyCallback(event) catch |err| {
        log.err("win32 key callback failed err={} vk={} action={} key={} mods={}", .{
            err,
            vk,
            event.action,
            event.key,
            event.mods,
        });
        return;
    };
    if (effect == .closed) return;
    if (event.utf8.len != 0) target.noteInput(event.utf8);
    if (event.action == .release) return;

    // A press that only latched a dead key sent nothing, so its release must
    // not be sent either. A binding that consumed the press leaves the
    // release to the core, which swallows it.
    if (effect == .ignored and event.action == .press and typed.dead and typed.len == 0) {
        chars.dead_key_vk = vk;
    } else if (chars.dead_key_vk == vk) {
        chars.dead_key_vk = null;
    }

    // What this key types after its event: nothing when the core handled it.
    const units = if (shouldAuthorizeDeferredCharMessage(effect)) message.deferred_utf16_units else 0;
    if (!typed.translated()) {
        // TranslateMessage never saw this key (a key message sent straight to
        // the window), so its characters, if any, follow as WM_CHAR.
        chars.expect(units);
    } else if (units == 0) {
        chars.expect(0);
    } else {
        _ = commitUnits(target, chars, typed.slice(), ime_composing, lParam);
    }
}

/// Commit typed UTF-16 units, pairing surrogates through `chars`. Returns
/// `.closed` as soon as a commit closes the surface; nothing may be touched
/// after that.
fn commitUnits(
    target: anytype,
    chars: *DeferredCharState,
    units: []const u16,
    ime_composing: bool,
    lParam: LPARAM,
) CoreSurface.InputEffect {
    chars.expect(units.len);
    for (units) |unit| {
        const codepoint = chars.consumeCodeUnit(unit, ime_composing) orelse continue;
        if (commitChar(target, codepoint, lParam) == .closed) return .closed;
    }
    return .ignored;
}

/// Deliver a `WM_CHAR`, `WM_DEADCHAR` or `WM_SYSDEADCHAR` that is still in the
/// queue when the pump dispatches it. Only units the last key press left room
/// for get through; see `DeferredCharState`.
pub fn dispatchCharMessage(
    target: anytype,
    chars: *DeferredCharState,
    msg: UINT,
    wParam: WPARAM,
    lParam: LPARAM,
    ime_composing: bool,
) void {
    // A dead key types nothing; the character it composes comes with the
    // next key.
    if (msg != c.WM_CHAR) return;
    const codepoint = chars.consumeCodeUnit(
        @intCast(wParam & 0xFFFF),
        ime_composing,
    ) orelse return;
    _ = commitChar(target, codepoint, lParam);
}

/// UTF-8 for an IME string, in the caller's buffer when it is certain to fit.
pub const ImeText = struct {
    bytes: []const u8,
    owned: bool,

    pub fn deinit(self: ImeText, alloc: std.mem.Allocator) void {
        if (self.owned) alloc.free(self.bytes);
    }
};

/// Convert IME text, which can be any length, to UTF-8.
/// `std.unicode.utf16LeToUtf8` asserts that its destination is big enough
/// rather than reporting it, so a composition longer than a fixed buffer ran
/// past it: a panic in safe builds and a stack overrun in ReleaseFast. No
/// UTF-16 unit needs more than three UTF-8 bytes (a surrogate pair is two
/// units for four), so `stack` is used only when three bytes per unit fit.
pub fn imeTextUtf8(
    alloc: std.mem.Allocator,
    units: []const u16,
    stack: []u8,
) !ImeText {
    if (units.len <= stack.len / 3) {
        const len = try std.unicode.utf16LeToUtf8(stack, units);
        return .{ .bytes = stack[0..len], .owned = false };
    }
    return .{ .bytes = try std.unicode.utf16LeToUtf8Alloc(alloc, units), .owned = true };
}

/// Commit an IME result string as a key event with no physical key, after
/// clearing the preedit. `target` supplies `preeditCallback(?[]const u8)`
/// besides `keyCallback` and `noteInput`. Returns the core's effect: on
/// `.closed` the surface behind `target` is already gone.
pub fn commitImeText(target: anytype, utf8: []const u8) CoreSurface.InputEffect {
    target.preeditCallback(null);
    const effect = target.keyCallback(.{
        .action = .press,
        .key = .unidentified,
        .mods = .{},
        .utf8 = utf8,
    }) catch |err| {
        log.err("win32 IME commit failed err={}", .{err});
        return .ignored;
    };
    if (effect != .closed) target.noteInput(utf8);
    return effect;
}

/// What a `WM_IME_COMPOSITION` asks for once its result string, if any, is
/// committed. Its lParam names the parts that changed.
pub const ImeCompositionAction = enum { none, refresh, cancel };

pub fn imeCompositionAction(parts: u32) ImeCompositionAction {
    // No parts at all: the composition was cancelled, and Microsoft says the
    // application should erase what it shows of it.
    if (parts == 0) return .cancel;
    // An IME can move the caret, or change the clause attributes, without
    // changing the string.
    if ((parts & (c.GCS_COMPSTR | c.GCS_CURSORPOS | c.GCS_COMPATTR)) != 0) return .refresh;
    return .none;
}

/// The composition caret as a codepoint index into `units`, from the
/// `GCS_CURSORPOS` value: a count of UTF-16 units before the caret, or a
/// negative error (`IMM_ERROR_NODATA`, `IMM_ERROR_GENERAL`) when there is
/// none. A position inside a surrogate pair counts the pair as after the
/// caret; one past the end is the end.
pub fn imeCaretCodepointIndex(units: []const u16, cursor: i32) ?usize {
    if (cursor < 0) return null;
    const end = @min(@as(usize, @intCast(cursor)), units.len);
    var count: usize = 0;
    var i: usize = 0;
    while (i < end) : (count += 1) {
        const pair = std.unicode.utf16IsHighSurrogate(units[i]) and
            i + 1 < units.len and std.unicode.utf16IsLowSurrogate(units[i + 1]);
        const step: usize = if (pair) 2 else 1;
        if (i + step > end) break;
        i += step;
    }
    return count;
}

/// The clause the IME is converting, as a codepoint range of `units`, from
/// the `GCS_COMPATTR` attributes read with them: one byte per UTF-16 unit.
/// It is the first run of units marked `ATTR_TARGET_CONVERTED` or
/// `ATTR_TARGET_NOTCONVERTED`; a surrogate pair takes its first unit's
/// attribute. No attributes, a count that is not one per unit, or no target
/// unit gives none.
pub fn imeTargetCodepointRange(units: []const u16, attrs: ?[]const u8) ?CoreSurface.PreeditTarget {
    const bytes = attrs orelse return null;
    if (bytes.len != units.len) return null;
    var start: ?usize = null;
    var count: usize = 0;
    var i: usize = 0;
    while (i < units.len) : (count += 1) {
        const pair = std.unicode.utf16IsHighSurrogate(units[i]) and
            i + 1 < units.len and std.unicode.utf16IsLowSurrogate(units[i + 1]);
        const targeted = bytes[i] == c.ATTR_TARGET_CONVERTED or
            bytes[i] == c.ATTR_TARGET_NOTCONVERTED;
        if (targeted) {
            if (start == null) start = count;
        } else if (start) |s| {
            return .{ .start = s, .end = count };
        }
        i += if (pair) 2 else 1;
    }
    return .{ .start = start orelse return null, .end = count };
}

/// Show a composition string with its caret and target clause: `cursor` is
/// the `GCS_CURSORPOS` value and `attrs` the `GCS_COMPATTR` bytes read with
/// `units`, or null when there are none. An empty string, or one that is
/// not valid UTF-16, clears the preedit; a negative `cursor` shows the text
/// without a caret. `target` supplies
/// `preeditCaretCallback(?[]const u8, ?usize, ?CoreSurface.PreeditTarget)`.
pub fn applyImeComposition(
    target: anytype,
    alloc: std.mem.Allocator,
    units: []const u16,
    cursor: i32,
    attrs: ?[]const u8,
    stack: []u8,
) void {
    if (units.len == 0) return target.preeditCaretCallback(null, null, null);
    const text = imeTextUtf8(alloc, units, stack) catch return target.preeditCaretCallback(null, null, null);
    defer text.deinit(alloc);
    target.preeditCaretCallback(
        text.bytes,
        imeCaretCodepointIndex(units, cursor),
        imeTargetCodepointRange(units, attrs),
    );
}

/// Commit one typed character as a key event with no physical key.
fn commitChar(target: anytype, codepoint: u21, lParam: LPARAM) CoreSurface.InputEffect {
    var utf8_buf: [8]u8 = undefined;
    const event = charCommitEvent(codepoint, lParam, &utf8_buf) orelse return .ignored;
    target.noteInput(event.utf8);
    return target.keyCallback(event) catch |err| {
        log.err("win32 char commit failed err={} codepoint={}", .{ err, codepoint });
        return .ignored;
    };
}

test "win32 keyFromVirtualKey maps core keys" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;

    try std.testing.expectEqual(input.Key.key_a, keyFromVirtualKey(c.VK_A, 0));
    try std.testing.expectEqual(input.Key.enter, keyFromVirtualKey(c.VK_RETURN, 0));
    try std.testing.expectEqual(input.Key.numpad_enter, keyFromVirtualKey(c.VK_RETURN, c.KF_EXTENDED));
    try std.testing.expectEqual(input.Key.arrow_left, keyFromVirtualKey(c.VK_LEFT, 0));
    try std.testing.expectEqual(input.Key.f12, keyFromVirtualKey(c.VK_F1 + 11, 0));
    try std.testing.expectEqual(input.Key.quote, keyFromVirtualKey(c.VK_OEM_7, 0));
}

test "win32 keyFromVirtualKey identifies the ISO and ABNT keys" {
    // The `<>|` key every European ISO keyboard has beside left Shift and the
    // extra ABNT2 key beside right Shift.
    try std.testing.expectEqual(input.Key.intl_backslash, keyFromVirtualKey(c.VK_OEM_102, 0));
    try std.testing.expectEqual(input.Key.intl_ro, keyFromVirtualKey(c.VK_ABNT_C1, 0));
}

test "win32 a global hotkey can name every key a key event names" {
    for (1..256) |code| {
        const vk: UINT = @intCast(code);
        const key = keyFromVirtualKey(vk, 0);
        switch (key) {
            .unidentified => continue,
            // `RegisterHotKey` takes these as modifiers of another key.
            .shift_left, .shift_right, .control_left, .control_right, .alt_left, .alt_right => continue,
            else => {},
        }
        try std.testing.expectEqual(@as(?UINT, vk), hotkeyPhysicalVirtualKey(key));
    }
}

/// The layout-sensitive tests below assert plain-US results, so skip them on any
/// other layout. The full HKL is compared rather than just the language id
/// because US-International, Dvorak and Colemak share LANGID 0x0409 but
/// translate differently.
fn testingUsLayout() bool {
    if (comptime builtin.os.tag != .windows) return false;
    return sys.GetKeyboardLayout(0) == 0x04090409;
}

fn testingKeyboardState(mods: input.Mods) [256]u8 {
    var state: [256]u8 = @as([256]u8, @splat(0));
    if (mods.shift) {
        state[c.VK_SHIFT] = 0x80;
        state[if (mods.sides.shift == .right) c.VK_RSHIFT else c.VK_LSHIFT] = 0x80;
    }
    if (mods.ctrl) {
        state[c.VK_CONTROL] = 0x80;
        state[if (mods.sides.ctrl == .right) c.VK_RCONTROL else c.VK_LCONTROL] = 0x80;
    }
    if (mods.alt) {
        state[c.VK_MENU] = 0x80;
        state[if (mods.sides.alt == .right) c.VK_RMENU else c.VK_LMENU] = 0x80;
    }
    if (mods.caps_lock) state[c.VK_CAPITAL] = 0x01;
    return state;
}

/// Build the key event the window procedure would hand the core surface, but
/// from an explicit modifier set instead of the live keyboard. `text` is owned
/// by the caller because the event borrows its UTF-8 buffer.
///
/// The AltGr collapse is applied unconditionally here so the table below can
/// assert AltGr semantics on any runner. Whether the collapse fires in
/// production is the layout probe's job and is covered separately.
fn testingKeyEvent(vk: UINT, raw_mods: input.Mods, text: *KeyText) input.KeyEvent {
    const state = testingKeyboardState(raw_mods);
    const mods = withoutSyntheticAltGr(raw_mods);
    text.* = translateKeyText(vk, testingScanCode(vk), mods, &state, null);
    return .{
        .action = .press,
        .key = keyFromVirtualKey(vk, 0),
        .mods = mods,
        .consumed_mods = text.consumed_mods,
        .unshifted_codepoint = text.unshifted_codepoint,
        .utf8 = text.utf8[0..text.len],
    };
}

/// lParam carrying the layout scan code for `vk` in the position
/// `scanCodeFromLParam` reads it from.
fn testingScanCode(vk: UINT) LPARAM {
    const scan = sys.MapVirtualKeyW(vk, c.MAPVK_VK_TO_VSC);
    return @bitCast(@as(usize, scan) << 16);
}

// The Kitty encoder builds its key code from unshifted_codepoint, so press and
// release have to agree. VK_DIVIDE is the regression probe: it is absent from
// unshiftedCodepointForVirtualKey's table (which would report 0) but the layout
// translates it to '/', so a release path still using the table shows up here.
test "win32 unshifted codepoint agrees across press and release" {
    if (!testingUsLayout()) return error.SkipZigTest;
    const keyboard = TestingKeyboard.pinNone();
    defer keyboard.release();

    const keys = [_]UINT{ c.VK_DIVIDE, c.VK_MULTIPLY, c.VK_ADD, c.VK_A, c.VK_OEM_COMMA };
    for (keys) |vk| {
        const lParam = testingScanCode(vk);
        const press = keyEventFromWin32Message(c.WM_KEYDOWN, vk, lParam, true).?;
        const release = keyEventFromWin32Message(c.WM_KEYUP, vk, lParam, true).?;
        try std.testing.expectEqual(
            press.event.unshifted_codepoint,
            release.event.unshifted_codepoint,
        );
        try std.testing.expect(release.event.unshifted_codepoint != 0);
    }

    // Pin the layout-derived value for a key the static table does not carry.
    const divide = keyEventFromWin32Message(
        c.WM_KEYUP,
        c.VK_DIVIDE,
        testingScanCode(c.VK_DIVIDE),
        true,
    ).?;
    try std.testing.expectEqual(@as(u21, '/'), divide.event.unshifted_codepoint);
    try std.testing.expectEqual(@as(u21, 0), unshiftedCodepointForVirtualKey(c.VK_DIVIDE));
}

test "win32 AltGr collapse only applies to layouts that have an AltGr" {
    if (!testingUsLayout()) return error.SkipZigTest;

    // Plain US has no AltGr mappings, so left Ctrl + right Alt can only be a
    // chord the user physically pressed and must survive as one.
    try std.testing.expect(!layoutHasAltGrMappings());

    const altgr: input.Mods = .{
        .ctrl = true,
        .alt = true,
        .sides = .{ .ctrl = .left, .alt = .right },
    };
    const normalized = normalizeAltGrMods(altgr);
    try std.testing.expect(normalized.ctrl);
    try std.testing.expect(normalized.alt);
}

// Every combination the reporter of #178 listed, plus the ones that already
// worked, pinned to the bytes the terminal is supposed to receive.
test "win32 issue 178 key combinations encode correctly" {
    if (!testingUsLayout()) return error.SkipZigTest;

    const alt: input.Mods = .{ .alt = true };
    const ctrl: input.Mods = .{ .ctrl = true };
    const altgr: input.Mods = .{
        .ctrl = true,
        .alt = true,
        .sides = .{ .ctrl = .left, .alt = .right },
    };
    const ctrl_alt: input.Mods = .{ .ctrl = true, .alt = true };

    const cases = [_]struct {
        name: []const u8,
        vk: UINT,
        mods: input.Mods,
        expect: []const u8,
    }{
        // Control: this one was already reported as working.
        .{ .name = "alt+backspace", .vk = c.VK_BACK, .mods = alt, .expect = "\x1b\x7f" },
        // Alt+<letter> must be an ESC prefix, never ESC + C0 (which conhost
        // decodes back as "Alt + Control").
        .{ .name = "alt+a", .vk = c.VK_A, .mods = alt, .expect = "\x1ba" },
        .{ .name = "alt+comma", .vk = c.VK_OEM_COMMA, .mods = alt, .expect = "\x1b," },
        // AltGr is a layout shift: its synthetic Ctrl+Alt must not survive.
        .{ .name = "altgr+backspace", .vk = c.VK_BACK, .mods = altgr, .expect = "\x7f" },
        // A real Ctrl+Alt chord still encodes as ESC + C0.
        .{ .name = "ctrl+alt+c", .vk = c.VK_A + 2, .mods = ctrl_alt, .expect = "\x1b\x03" },
        // Ctrl+backspace keeps the xterm/upstream 0x08 encoding.
        .{ .name = "ctrl+backspace", .vk = c.VK_BACK, .mods = ctrl, .expect = "\x08" },
        // These four produced no bytes at all before the fix.
        .{ .name = "ctrl+comma", .vk = c.VK_OEM_COMMA, .mods = ctrl, .expect = "\x1b[44;5u" },
        .{ .name = "ctrl+period", .vk = c.VK_OEM_PERIOD, .mods = ctrl, .expect = "\x1b[46;5u" },
        .{ .name = "ctrl+semicolon", .vk = c.VK_OEM_1, .mods = ctrl, .expect = "\x1b[59;5u" },
        .{ .name = "ctrl+m", .vk = c.VK_A + 12, .mods = ctrl, .expect = "\x1b[109;5u" },
        .{ .name = "ctrl+i", .vk = c.VK_A + 8, .mods = ctrl, .expect = "\x1b[105;5u" },
        .{ .name = "ctrl+bracket_left", .vk = c.VK_OEM_4, .mods = ctrl, .expect = "\x1b[91;5u" },
        // Ctrl+letter C0 bytes are unchanged.
        .{ .name = "ctrl+c", .vk = c.VK_A + 2, .mods = ctrl, .expect = "\x03" },
        .{ .name = "ctrl+a", .vk = c.VK_A, .mods = ctrl, .expect = "\x01" },
        .{ .name = "ctrl+slash", .vk = c.VK_OEM_2, .mods = ctrl, .expect = "\x1f" },
        .{ .name = "ctrl+space", .vk = c.VK_SPACE, .mods = ctrl, .expect = "\x00" },
        // Shift stays live inside a Ctrl chord.
        .{
            .name = "ctrl+shift+minus",
            .vk = c.VK_OEM_MINUS,
            .mods = .{ .ctrl = true, .shift = true },
            .expect = "\x1f",
        },
        .{
            .name = "ctrl+shift+2",
            .vk = c.VK_0 + 2,
            .mods = .{ .ctrl = true, .shift = true },
            .expect = "\x1b[64;5u",
        },
        // Plain typing is untouched.
        .{ .name = "plain a", .vk = c.VK_A, .mods = .{}, .expect = "a" },
        .{
            .name = "shift+a",
            .vk = c.VK_A,
            .mods = .{ .shift = true },
            .expect = "A",
        },
    };

    for (cases) |case| {
        var buf: [64]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        var text: KeyText = .{};
        try input.key_encode.encode(
            &writer,
            testingKeyEvent(case.vk, case.mods, &text),
            .{ .alt_esc_prefix = true },
        );
        std.testing.expectEqualStrings(case.expect, writer.buffered()) catch |err| {
            std.debug.print("win32 issue 178 case failed: {s}\n", .{case.name});
            return err;
        };
    }
}

test "win32 control chords carry the unmodified layout text" {
    if (!testingUsLayout()) return error.SkipZigTest;

    const ctrl: input.Mods = .{ .ctrl = true };
    const state = testingKeyboardState(ctrl);

    // Ctrl+comma does not translate at all under Windows...
    const comma = translateKeyText(c.VK_OEM_COMMA, testingScanCode(c.VK_OEM_COMMA), ctrl, &state, null);
    try std.testing.expectEqualStrings(",", comma.utf8[0..comma.len]);
    try std.testing.expectEqual(@as(u21, ','), comma.unshifted_codepoint);

    // ...and ctrl+m translates to a control character. Both must still reach
    // the core as the plain layout text.
    const m = translateKeyText(c.VK_A + 12, testingScanCode(c.VK_A + 12), ctrl, &state, null);
    try std.testing.expectEqualStrings("m", m.utf8[0..m.len]);
    try std.testing.expectEqual(@as(u21, 'm'), m.unshifted_codepoint);

    // Keys whose unmodified translation is itself a control character stay
    // text-free so the PC-style function key tables still win.
    const backspace = translateKeyText(c.VK_BACK, testingScanCode(c.VK_BACK), ctrl, &state, null);
    try std.testing.expectEqual(@as(usize, 0), backspace.len);
    const enter = translateKeyText(c.VK_RETURN, testingScanCode(c.VK_RETURN), ctrl, &state, null);
    try std.testing.expectEqual(@as(usize, 0), enter.len);
    const tab = translateKeyText(c.VK_TAB, testingScanCode(c.VK_TAB), ctrl, &state, null);
    try std.testing.expectEqual(@as(usize, 0), tab.len);
}

// Caps Lock is ambient state, not part of the chord the user typed. The Ctrl
// re-translation asks the layout for the text again, so an unmasked Caps Lock
// turned ctrl+m into "M" and encoded CSI 77;5u instead of CSI 109;5u -- the
// lock silently changed which key the application saw.
test "win32 caps lock does not change control chord identity" {
    if (!testingUsLayout()) return error.SkipZigTest;

    const caps_ctrl: input.Mods = .{ .ctrl = true, .caps_lock = true };
    const caps_ctrl_shift: input.Mods = .{ .ctrl = true, .shift = true, .caps_lock = true };

    const cases = [_]struct {
        name: []const u8,
        vk: UINT,
        mods: input.Mods,
        expect: []const u8,
    }{
        // The fixterms-excluded letters go out as CSI u built from the text.
        .{ .name = "caps+ctrl+m", .vk = c.VK_A + 12, .mods = caps_ctrl, .expect = "\x1b[109;5u" },
        .{ .name = "caps+ctrl+i", .vk = c.VK_A + 8, .mods = caps_ctrl, .expect = "\x1b[105;5u" },
        // Shift is still part of the chord and still reported.
        .{ .name = "caps+ctrl+shift+m", .vk = c.VK_A + 12, .mods = caps_ctrl_shift, .expect = "\x1b[109;6u" },
        // C0 letters were already caps-insensitive; keep them that way.
        .{ .name = "caps+ctrl+a", .vk = c.VK_A, .mods = caps_ctrl, .expect = "\x01" },
        .{ .name = "caps+ctrl+c", .vk = c.VK_A + 2, .mods = caps_ctrl, .expect = "\x03" },
    };

    for (cases) |case| {
        var buf: [64]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        var text: KeyText = .{};
        try input.key_encode.encode(
            &writer,
            testingKeyEvent(case.vk, case.mods, &text),
            .{ .alt_esc_prefix = true },
        );
        std.testing.expectEqualStrings(case.expect, writer.buffered()) catch |err| {
            std.debug.print("win32 caps lock case failed: {s}\n", .{case.name});
            return err;
        };
    }
}

test "win32 synthetic AltGr modifiers are not a ctrl+alt chord" {
    const altgr: input.Mods = .{
        .ctrl = true,
        .alt = true,
        .sides = .{ .ctrl = .left, .alt = .right },
    };
    try std.testing.expect(isAltGr(altgr));
    const stripped = withoutSyntheticAltGr(altgr);
    try std.testing.expect(!stripped.ctrl);
    try std.testing.expect(!stripped.alt);

    // A deliberate ctrl+alt chord (left alt, or right ctrl) is left alone.
    const left_alt: input.Mods = .{ .ctrl = true, .alt = true };
    try std.testing.expect(!isAltGr(left_alt));
    try std.testing.expect(std.meta.eql(left_alt, withoutSyntheticAltGr(left_alt)));

    const right_ctrl: input.Mods = .{
        .ctrl = true,
        .alt = true,
        .sides = .{ .ctrl = .right, .alt = .right },
    };
    try std.testing.expect(!isAltGr(right_ctrl));
    try std.testing.expect(std.meta.eql(right_ctrl, withoutSyntheticAltGr(right_ctrl)));

    // Ctrl or alt alone is never AltGr.
    try std.testing.expect(!isAltGr(.{ .ctrl = true }));
    try std.testing.expect(!isAltGr(.{ .alt = true, .sides = .{ .alt = .right } }));
}

test "win32 shouldDeferTextToCharMessage only defers plain text keys" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;

    try std.testing.expectEqual(@as(usize, 1), utf16CodeUnitCount('a'));
    try std.testing.expectEqual(@as(usize, 2), utf16CodeUnitCount(0x1F642));
    try std.testing.expect(shouldDeferTextToCharMessage(
        .press,
        .key_a,
        .{},
        .{ .len = 1, .unshifted_codepoint = 'a', .deferred_utf16_units = 1 },
        true,
    ));
    try std.testing.expect(shouldDeferTextToCharMessage(
        .repeat,
        .space,
        .{},
        .{ .len = 1, .unshifted_codepoint = ' ', .deferred_utf16_units = 1 },
        true,
    ));
    try std.testing.expect(shouldDeferTextToCharMessage(
        .press,
        .quote,
        .{},
        .{ .unshifted_codepoint = '\'', .deferred_utf16_units = 1 },
        true,
    ));
    try std.testing.expect(!shouldDeferTextToCharMessage(
        .press,
        .digit_2,
        .{ .ctrl = true, .alt = true },
        .{ .unshifted_codepoint = '2', .deferred_utf16_units = 1 },
        true,
    ));
    const raw_alt_gr: input.Mods = .{
        .ctrl = true,
        .alt = true,
        .sides = .{ .ctrl = .left, .alt = .right },
    };
    try std.testing.expect(!shouldDeferTextToCharMessage(
        .press,
        .equal,
        raw_alt_gr,
        .{ .len = 1, .unshifted_codepoint = '=', .deferred_utf16_units = 1 },
        true,
    ));
    try std.testing.expect(shouldDeferTextToCharMessage(
        .press,
        .equal,
        withoutSyntheticAltGr(raw_alt_gr),
        .{ .len = 1, .unshifted_codepoint = '=', .deferred_utf16_units = 1 },
        true,
    ));
    try std.testing.expect(!shouldDeferTextToCharMessage(
        .press,
        .equal,
        .{ .alt = true, .sides = .{ .alt = .right } },
        .{ .len = 1, .unshifted_codepoint = '=', .deferred_utf16_units = 1 },
        true,
    ));
    try std.testing.expect(!shouldDeferTextToCharMessage(
        .press,
        .equal,
        .{
            .ctrl = true,
            .alt = true,
            .sides = .{ .ctrl = .right, .alt = .right },
        },
        .{ .len = 1, .unshifted_codepoint = '=', .deferred_utf16_units = 1 },
        true,
    ));
    // Both Enter keys keep their identity and type a lone CR.
    for ([_]input.Key{ .enter, .numpad_enter }) |key| {
        try std.testing.expect(!shouldDeferTextToCharMessage(
            .press,
            key,
            .{},
            .{ .deferred_utf16_units = 1 },
            true,
        ));
    }
}

test "win32 sysChar lets only Alt+Space reach the window menu" {
    try std.testing.expect(sysCharOpensWindowMenu(' '));
    try std.testing.expect(!sysCharOpensWindowMenu('/'));
    try std.testing.expect(!sysCharOpensWindowMenu('w'));
    try std.testing.expect(!sysCharOpensWindowMenu('1'));
    try std.testing.expect(!sysCharOpensWindowMenu('\r'));
    try std.testing.expect(!sysCharOpensWindowMenu(0x1b));
}

test "win32 menuChar closes only the phantom system-menu loop" {
    // Alt+w on a window with no menu bar: MF_SYSMENU, no popup (measured).
    try std.testing.expect(menuCharClosesPhantomMenu(c.MF_SYSMENU));
    // 'q' typed into the open window menu after Alt+Space (measured).
    try std.testing.expect(!menuCharClosesPhantomMenu(c.MF_SYSMENU | c.MF_POPUP));
    // A popup or a menu bar keeps the default reply.
    try std.testing.expect(!menuCharClosesPhantomMenu(c.MF_POPUP));
    try std.testing.expect(!menuCharClosesPhantomMenu(0));
}

test "win32 kitty-report-all and Win32 input records skip WM_CHAR deferral" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;

    try std.testing.expect(deferPlainTextToCharMessage(false, false));
    try std.testing.expect(!deferPlainTextToCharMessage(true, false));
    try std.testing.expect(deferPlainTextToCharMessage(true, true));
    // The surface passes the same flag for Win32 input records.
    try std.testing.expect((input.key_encode.Options{ .win32_input_mode = true }).win32InputRecords());
    try std.testing.expect(!(input.key_encode.Options{ .win32_input_mode = true, .kitty_flags = .{ .report_all = true } }).win32InputRecords());
    try std.testing.expect(!shouldDeferTextToCharMessage(
        .press,
        .key_a,
        .{ .shift = true, .caps_lock = true },
        .{ .len = 1, .unshifted_codepoint = 'a', .deferred_utf16_units = 1 },
        false,
    ));
}

// A dead key produces no text yet, so its press must stay `composing` even
// when plain text is no longer deferred: otherwise the encoder emits a bare
// `CSI <unshifted> u` for the accent before the composed character arrives.
// Nothing is left to commit for it either. The real-layout tests below drive
// the same path through TranslateMessage.
test "win32 kitty-report-all dead key remains composing" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;

    const state = testingKeyboardState(.{});
    const typed: TypedChars = .{ .dead = true };
    const translated = translateKeyText(c.VK_OEM_7, testingScanCode(c.VK_OEM_7), .{}, &state, &typed);
    try std.testing.expect(translated.dead_key);

    var message: Win32KeyMessage = .{ .event = .{
        .action = .press,
        .key = .quote,
        .unshifted_codepoint = '\'',
    } };
    applyTranslatedKeyText(&message, translated, false);
    message.bindText();

    try std.testing.expect(message.event.composing);
    try std.testing.expectEqualStrings("", message.event.utf8);
    try std.testing.expectEqual(@as(usize, 0), message.deferred_utf16_units);
}

// Under kitty `report_all` the translated text is no longer suppressed, so it
// is read on the ordinary typing path. `event.utf8` is a borrowed slice and
// `keyEventFromWin32Message` returns its message by value, so the bytes must
// live in the message itself: a slice into the `KeyText` local would dangle
// before `keyCallback` ever saw it.
test "win32 translated key text is owned by the message it travels in" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;

    var translated: KeyText = .{
        .len = 1,
        .unshifted_codepoint = 'a',
        .deferred_utf16_units = 1,
    };
    translated.utf8[0] = 'a';

    var message: Win32KeyMessage = .{ .event = .{
        .action = .press,
        .key = .key_a,
    } };
    applyTranslatedKeyText(&message, translated, false);

    // Nothing points at `translated`; the bytes were copied out.
    try std.testing.expectEqualStrings("", message.event.utf8);
    try std.testing.expectEqual(@as(usize, 1), message.text_len);

    message.bindText();
    try std.testing.expectEqualStrings("a", message.event.utf8);
    try std.testing.expectEqual(
        @intFromPtr(&message.text),
        @intFromPtr(message.event.utf8.ptr),
    );

    // A copy, which is what every caller of `keyEventFromWin32Message` gets,
    // must rebase onto its own storage, not keep pointing at the original.
    var copy = message;
    copy.bindText();
    try std.testing.expectEqualStrings("a", copy.event.utf8);
    try std.testing.expectEqual(
        @intFromPtr(&copy.text),
        @intFromPtr(copy.event.utf8.ptr),
    );

    // Deferral to WM_CHAR still suppresses the text after binding.
    var deferred: Win32KeyMessage = .{ .event = .{
        .action = .press,
        .key = .key_a,
    } };
    applyTranslatedKeyText(&deferred, translated, true);
    deferred.bindText();
    try std.testing.expectEqualStrings("", deferred.event.utf8);
    try std.testing.expect(deferred.event.composing);
}

// ToUnicode returns more than one unit when a dead key cannot combine with the
// key that follows it (acute accent then `x` on US-International yields both).
// When the text rides on the physical event, every unit has to survive,
// because the WM_CHARs that would otherwise have carried them are no longer
// authorized.
test "win32 translated key text keeps every unit ToUnicode returned" {
    var buf: [text_capacity]u8 = undefined;

    const accent_then_x = [_]u16{ 0x00B4, 'x' };
    try std.testing.expectEqualStrings("\u{B4}x", buf[0..printableText(&accent_then_x, &buf)]);

    const pair = [_]u16{ 0xD83D, 0xDE42 };
    try std.testing.expectEqualStrings("\u{1F642}", buf[0..printableText(&pair, &buf)]);

    const four = [_]u16{ 'a', 'b', 'c', 'd' };
    try std.testing.expectEqualStrings("abcd", buf[0..printableText(&four, &buf)]);

    // Control characters and unpaired surrogates reject the whole result; the
    // encoder derives C0 bytes from the key and modifiers itself.
    const control = [_]u16{ 'a', 0x01 };
    try std.testing.expectEqual(@as(usize, 0), printableText(&control, &buf));
    const lone_high = [_]u16{0xD83D};
    try std.testing.expectEqual(@as(usize, 0), printableText(&lone_high, &buf));
    try std.testing.expectEqual(@as(usize, 0), printableText(&.{}, &buf));
}

// German AltGr+Q under `report_all`: the physical press carries "@" with the
// synthetic Ctrl+Alt collapsed, and the release hashes to the same binding
// identity, so a client pairing press and release sees one key.
test "win32 kitty-report-all AltGr press carries text on the physical event" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;

    const raw_alt_gr: input.Mods = .{
        .ctrl = true,
        .alt = true,
        .sides = .{ .ctrl = .left, .alt = .right },
    };
    const mods = withoutSyntheticAltGr(raw_alt_gr);
    var translated: KeyText = .{
        .len = 1,
        .unshifted_codepoint = 'q',
        .deferred_utf16_units = 1,
    };
    translated.utf8[0] = '@';

    try std.testing.expect(!shouldDeferTextToCharMessage(.press, .key_q, mods, translated, false));

    var press: Win32KeyMessage = .{ .event = .{
        .action = .press,
        .key = .key_q,
        .mods = mods,
        .binding_mods = bindingModsOverride(raw_alt_gr, mods),
        .unshifted_codepoint = 'q',
    } };
    applyTranslatedKeyText(&press, translated, false);
    press.bindText();
    const release: input.KeyEvent = .{
        .action = .release,
        .key = .key_q,
        .mods = mods,
        .binding_mods = bindingModsOverride(raw_alt_gr, mods),
        .unshifted_codepoint = 'q',
    };

    try std.testing.expect(!press.event.composing);
    try std.testing.expectEqualStrings("@", press.event.utf8);
    try std.testing.expectEqual(@as(usize, 0), press.deferred_utf16_units);
    try std.testing.expectEqual(press.event.bindingHash(), release.bindingHash());

    const flags: @import("../../terminal/kitty/key.zig").Flags = .{
        .disambiguate = true,
        .report_events = true,
        .report_alternates = true,
        .report_all = true,
        .report_associated = true,
    };
    var press_buf: [64]u8 = undefined;
    var press_writer: std.Io.Writer = .fixed(&press_buf);
    try input.key_encode.encode(&press_writer, press.event, .{ .kitty_flags = flags });
    // Key code is the unshifted `q`; no modifiers; associated text is `@`.
    try std.testing.expectEqualStrings("\x1b[113;;64u", press_writer.buffered());

    var release_buf: [64]u8 = undefined;
    var release_writer: std.Io.Writer = .fixed(&release_buf);
    try input.key_encode.encode(&release_writer, release, .{ .kitty_flags = flags });
    try std.testing.expectEqualStrings("\x1b[113;1:3u", release_writer.buffered());
}

test "win32 deferred char authorization respects key handling effect" {
    try std.testing.expect(shouldAuthorizeDeferredCharMessage(.ignored));
    try std.testing.expect(!shouldAuthorizeDeferredCharMessage(.consumed));
    try std.testing.expect(!shouldAuthorizeDeferredCharMessage(.closed));
}

test "win32 AltGr binding identity agrees across deferred press and release" {
    const raw_alt_gr: input.Mods = .{
        .ctrl = true,
        .alt = true,
        .sides = .{ .ctrl = .left, .alt = .right },
    };
    const normalized = withoutSyntheticAltGr(raw_alt_gr);
    var press: Win32KeyMessage = .{ .event = .{
        .action = .press,
        .key = .key_a,
        .mods = normalized,
        .binding_mods = bindingModsOverride(raw_alt_gr, normalized),
        .unshifted_codepoint = 'a',
    } };
    const release: input.KeyEvent = .{
        .action = .release,
        .key = .key_a,
        .mods = normalized,
        .binding_mods = bindingModsOverride(raw_alt_gr, normalized),
        .unshifted_codepoint = 'a',
    };

    applyTranslatedKeyText(&press, .{ .deferred_utf16_units = 1 }, true);

    try std.testing.expect(std.meta.eql(normalized, press.event.mods));
    try std.testing.expect(std.meta.eql(raw_alt_gr, press.event.bindingMods()));
    try std.testing.expect(std.meta.eql(raw_alt_gr, release.bindingMods()));
    try std.testing.expectEqual(press.event.bindingHash(), release.bindingHash());
    try std.testing.expect(press.event.composing);
    try std.testing.expectEqualStrings("", press.event.utf8);
    try std.testing.expectEqual(@as(usize, 1), press.deferred_utf16_units);

    // The binding-only override must not leak the synthetic Ctrl+Alt pair into
    // Kitty release reporting. Its bytes stay identical to the normalized
    // event that existed before binding identity was separated.
    var expected_buf: [64]u8 = undefined;
    var expected: std.Io.Writer = .fixed(&expected_buf);
    var normalized_release = release;
    normalized_release.binding_mods = null;
    try input.key_encode.encode(&expected, normalized_release, .{
        .kitty_flags = .{ .disambiguate = true, .report_events = true },
    });

    var actual_buf: [64]u8 = undefined;
    var actual: std.Io.Writer = .fixed(&actual_buf);
    try input.key_encode.encode(&actual, release, .{
        .kitty_flags = .{ .disambiguate = true, .report_events = true },
    });
    try std.testing.expect(actual.buffered().len > 0);
    try std.testing.expectEqualStrings(expected.buffered(), actual.buffered());
}

test "win32 VK_PACKET key down authorizes one unit without direct text or modifiers" {
    const message = keyEventFromWin32Message(c.WM_KEYDOWN, c.VK_PACKET, 0, true).?;
    try std.testing.expectEqual(input.Action.press, message.event.action);
    try std.testing.expectEqual(input.Key.unidentified, message.event.key);
    try std.testing.expectEqualStrings("", message.event.utf8);
    try std.testing.expect(message.event.composing);
    try std.testing.expectEqual(@as(u21, 0), message.event.unshifted_codepoint);
    try std.testing.expect(std.meta.eql(input.Mods{}, message.event.mods));
    try std.testing.expect(std.meta.eql(input.Mods{}, message.event.consumed_mods));
    try std.testing.expectEqual(@as(usize, 1), message.deferred_utf16_units);
}

test "win32 VK_PACKET key up authorizes no units or text" {
    const message = keyEventFromWin32Message(c.WM_KEYUP, c.VK_PACKET, 0, true).?;
    try std.testing.expectEqual(input.Action.release, message.event.action);
    try std.testing.expectEqual(input.Key.unidentified, message.event.key);
    try std.testing.expectEqualStrings("", message.event.utf8);
    try std.testing.expect(!message.event.composing);
    try std.testing.expectEqual(@as(u21, 0), message.event.unshifted_codepoint);
    try std.testing.expect(std.meta.eql(input.Mods{}, message.event.mods));
    try std.testing.expect(std.meta.eql(input.Mods{}, message.event.consumed_mods));
    try std.testing.expectEqual(@as(usize, 0), message.deferred_utf16_units);
}

// test/windows/bench-frame-pacing.ps1 proves its keyboard hook alive with one injected VK_NONAME (0xFC) down and up,
// sent once the copy is in front (KeyProbeInput, scan code 0). What the copy writes to its pseudoconsole for it, with
// Win32 input mode (9001) off and on: no character in either. With 9001 off the ConPTY-path encoder writes nothing;
// with it on, one `KEY_EVENT_RECORD` each way with no character (Uc 0), which ConPTY turns into a key event that types
// nothing, as every key reaches it in that mode.
test "win32 VK_NONAME, the frame-pacing keyboard probe, writes no character to the pseudoconsole" {
    const keyboard = TestingKeyboard.pinNone();
    defer keyboard.release();

    const cases = [_]struct { msg: UINT, lParam: LPARAM, action: input.Action, win32: []const u8 }{
        .{ .msg = c.WM_KEYDOWN, .lParam = 1, .action = .press, .win32 = "\x1b[252;0;0;1;0;1_" },
        .{ .msg = c.WM_KEYUP, .lParam = @bitCast(@as(usize, 0xC0000001)), .action = .release, .win32 = "\x1b[252;0;0;0;0;1_" },
    };
    for (cases) |case| {
        // The key message as dispatchKeyMessage builds it: without Win32 input records while 9001 is off, with them
        // while it is on, its translated text bound as dispatch binds it (CodeRabbit on #741: an unbound message
        // reads the empty placeholder, which would hide a printable character in VK_NONAME's translated text).
        var plain = keyMessage(case.msg, 0xFC, case.lParam, false, null, false, false).?;
        plain.bindText();
        var recorded = keyMessage(case.msg, 0xFC, case.lParam, false, null, true, false).?;
        recorded.bindText();
        for ([_]*const Win32KeyMessage{ &plain, &recorded }) |message| {
            try std.testing.expectEqual(case.action, message.event.action);
            try std.testing.expectEqual(input.Key.unidentified, message.event.key);
            try std.testing.expectEqual(@as(usize, 0), message.text_len);
            try std.testing.expectEqualStrings("", message.event.utf8);
            try std.testing.expectEqual(@as(usize, 0), message.deferred_utf16_units);
        }

        var legacy_buf: [64]u8 = undefined;
        var legacy: std.Io.Writer = .fixed(&legacy_buf);
        try input.key_encode.encode(&legacy, plain.event, .{ .windows_legacy = true });
        try std.testing.expectEqualStrings("", legacy.buffered());

        var win32_buf: [64]u8 = undefined;
        var win32: std.Io.Writer = .fixed(&win32_buf);
        try input.key_encode.encode(&win32, recorded.event, .{ .windows_legacy = true, .win32_input_mode = true });
        try std.testing.expectEqualStrings(case.win32, win32.buffered());
    }
}

test "win32 authorized char commit preserves packet control characters" {
    var utf8_buf: [8]u8 = undefined;
    const fixtures = [_]struct { codepoint: u21, expected: []const u8 }{
        .{ .codepoint = '\r', .expected = "\r" },
        .{ .codepoint = '\n', .expected = "\n" },
        .{ .codepoint = '\t', .expected = "\t" },
        .{ .codepoint = 0x08, .expected = "\x08" },
        .{ .codepoint = 0x1B, .expected = "\x1B" },
    };
    for (fixtures) |fixture| {
        const event = charCommitEvent(fixture.codepoint, 0, &utf8_buf).?;
        try std.testing.expectEqual(input.Key.unidentified, event.key);
        try std.testing.expectEqual(fixture.codepoint, event.unshifted_codepoint);
        try std.testing.expectEqualStrings(fixture.expected, event.utf8);
    }
}

test "win32 deferred char key press replaces what an earlier key left" {
    var state: DeferredCharState = .{};
    state.expect(2);
    try std.testing.expectEqual(@as(?u21, 'a'), state.consumeCodeUnit('a', false));
    // The next press states its own allowance. The unit the earlier key did
    // not use must not let this key's control character through.
    state.expect(0);
    try std.testing.expectEqual(@as(?u21, null), state.consumeCodeUnit('\r', false));
    state.expect(1);
    try std.testing.expectEqual(@as(?u21, 'b'), state.consumeCodeUnit('b', false));
    try std.testing.expectEqual(@as(usize, 0), state.pending_units);
}

test "win32 deferred char authorization blocks unsolicited and IME text" {
    var state: DeferredCharState = .{};
    try std.testing.expectEqual(@as(?u21, null), state.consumeCodeUnit('a', false));

    state.expect(1);
    try std.testing.expectEqual(@as(?u21, null), state.consumeCodeUnit('a', true));
    try std.testing.expectEqual(@as(usize, 0), state.pending_units);
    try std.testing.expectEqual(@as(?u21, null), state.consumeCodeUnit('a', false));
}

test "win32 deferred char two surrogate keydowns consume two code units" {
    var state: DeferredCharState = .{};
    state.expect(1);
    try std.testing.expectEqual(@as(?u21, null), state.consumeCodeUnit(0xD83D, false));
    try std.testing.expectEqual(@as(usize, 0), state.pending_units);
    // The second VK_PACKET press keeps the high half the first one left.
    state.expect(1);
    try std.testing.expectEqual(@as(?u21, 0x1F642), state.consumeCodeUnit(0xDE42, false));
    try std.testing.expectEqual(@as(usize, 0), state.pending_units);
}

test "win32 deferred char supplementary expectation authorizes both units" {
    var state: DeferredCharState = .{};
    state.expect(2);
    try std.testing.expectEqual(@as(?u21, null), state.consumeCodeUnit(0xD83D, false));
    try std.testing.expectEqual(@as(usize, 1), state.pending_units);
    try std.testing.expectEqual(@as(?u21, 0x1F642), state.consumeCodeUnit(0xDE42, false));
    try std.testing.expectEqual(@as(usize, 0), state.pending_units);
}

test "win32 deferred char key press with nothing to type drops a half pair" {
    var state: DeferredCharState = .{};
    state.expect(1);
    try std.testing.expectEqual(@as(?u21, null), state.consumeCodeUnit(0xD83D, false));
    state.expect(0);
    try std.testing.expectEqual(@as(?u16, null), state.high_surrogate);
    state.expect(1);
    try std.testing.expectEqual(@as(?u21, null), state.consumeCodeUnit(0xDE42, false));
}

test "win32 deferred char malformed surrogate clears authorization state" {
    var state: DeferredCharState = .{};
    state.expect(3);
    try std.testing.expectEqual(@as(?u21, null), state.consumeCodeUnit(0xD83D, false));
    try std.testing.expectEqual(@as(?u21, null), state.consumeCodeUnit('a', false));
    try std.testing.expectEqual(@as(usize, 0), state.pending_units);
    try std.testing.expectEqual(@as(?u16, null), state.high_surrogate);
}

/// Counts what reaches the core and answers with a scripted effect per call.
const TestingEffects = struct {
    effects: []const CoreSurface.InputEffect,
    calls: usize = 0,
    notes: usize = 0,
    last_utf8: [8]u8 = undefined,
    last_len: usize = 0,

    fn keyCallback(self: *TestingEffects, event: input.KeyEvent) !CoreSurface.InputEffect {
        defer self.calls += 1;
        self.last_len = @min(event.utf8.len, self.last_utf8.len);
        @memcpy(self.last_utf8[0..self.last_len], event.utf8[0..self.last_len]);
        return if (self.calls < self.effects.len) self.effects[self.calls] else .ignored;
    }

    fn noteInput(self: *TestingEffects, _: []const u8) void {
        self.notes += 1;
    }
};

test "win32 VK_PACKET surrogate halves on two key presses commit one character" {
    var terminal: TestingTerminal = .{ .opts = .{} };
    var chars: DeferredCharState = .{};
    const halves = [_]u16{ 0xD83D, 0xDE42 };
    for (halves) |half| {
        var typed: TypedChars = .{ .len = 1 };
        typed.units[0] = half;
        dispatchKeyMessage(&terminal, &chars, c.WM_KEYDOWN, c.VK_PACKET, 0, true, false, false, &typed);
        dispatchKeyMessage(&terminal, &chars, c.WM_KEYUP, c.VK_PACKET, 0, true, false, false, &TypedChars{});
    }
    try std.testing.expectEqualStrings("\u{1F642}", terminal.output());
}

// A key typed into a pane whose child has exited closes the pane from inside
// keyCallback, which frees the surface that owns the dispatch state. Nothing
// may be committed or noted after that.
test "win32 key dispatch stops at the effect that closed the surface" {
    var typed: TypedChars = .{ .len = 2 };
    typed.units[0] = 0x00B4;
    typed.units[1] = 'x';

    // The key event itself closes the pane: no character follows it.
    var closed_by_key: TestingEffects = .{ .effects = &.{.closed} };
    var chars: DeferredCharState = .{};
    dispatchKeyMessage(&closed_by_key, &chars, c.WM_KEYDOWN, c.VK_PACKET, 0, true, false, false, &typed);
    try std.testing.expectEqual(@as(usize, 1), closed_by_key.calls);
    try std.testing.expectEqual(@as(usize, 0), closed_by_key.notes);

    // The first committed character closes it: the second is never sent.
    var closed_by_char: TestingEffects = .{ .effects = &.{ .ignored, .closed } };
    chars = .{};
    dispatchKeyMessage(&closed_by_char, &chars, c.WM_KEYDOWN, c.VK_PACKET, 0, true, false, false, &typed);
    try std.testing.expectEqual(@as(usize, 2), closed_by_char.calls);
    try std.testing.expectEqual(@as(usize, 1), closed_by_char.notes);
    try std.testing.expectEqualStrings("\u{B4}", closed_by_char.last_utf8[0..closed_by_char.last_len]);
}

// A Japanese or Chinese composition, a reconversion or dictation can hand
// over far more than 170 CJK characters at once. Every length has to convert
// exactly, on the stack while it surely fits and on the heap beyond.
test "win32 IME text of any length converts to UTF-8" {
    const alloc = std.testing.allocator;
    var stack: [512]u8 = undefined;

    const cases = [_]struct { unit: []const u16, count: usize, owned: bool }{
        .{ .unit = &.{0x65E5}, .count = 170, .owned = false },
        .{ .unit = &.{0x65E5}, .count = 171, .owned = true },
        .{ .unit = &.{0x65E5}, .count = 200, .owned = true },
        .{ .unit = &.{'a'}, .count = 600, .owned = true },
        .{ .unit = &.{ 0xD83D, 0xDE42 }, .count = 129, .owned = true },
    };
    for (cases) |case| {
        const units = try alloc.alloc(u16, case.unit.len * case.count);
        defer alloc.free(units);
        for (0..case.count) |i| @memcpy(units[i * case.unit.len ..][0..case.unit.len], case.unit);

        const expected = try std.unicode.utf16LeToUtf8Alloc(alloc, units);
        defer alloc.free(expected);

        const text = try imeTextUtf8(alloc, units, &stack);
        defer text.deinit(alloc);
        try std.testing.expectEqual(case.owned, text.owned);
        try std.testing.expectEqualStrings(expected, text.bytes);
    }

    // An unpaired surrogate is still refused rather than half-converted.
    try std.testing.expectError(
        error.DanglingSurrogateHalf,
        imeTextUtf8(alloc, &.{0xD83D}, &stack),
    );
}

test "win32 IME composition messages refresh on any part that moves the caret" {
    const testing = std.testing;
    // No parts at all: Microsoft documents a cancelled composition.
    try testing.expectEqual(ImeCompositionAction.cancel, imeCompositionAction(0));
    try testing.expectEqual(ImeCompositionAction.refresh, imeCompositionAction(c.GCS_COMPSTR));
    try testing.expectEqual(ImeCompositionAction.refresh, imeCompositionAction(c.GCS_CURSORPOS));
    try testing.expectEqual(ImeCompositionAction.refresh, imeCompositionAction(c.GCS_COMPATTR));
    try testing.expectEqual(ImeCompositionAction.refresh, imeCompositionAction(c.GCS_COMPSTR | c.GCS_CURSORPOS | c.GCS_COMPATTR));
    // A commit alone is handled before this and leaves the preedit to
    // WM_IME_ENDCOMPOSITION, as before.
    try testing.expectEqual(ImeCompositionAction.none, imeCompositionAction(c.GCS_RESULTSTR));
    try testing.expectEqual(ImeCompositionAction.refresh, imeCompositionAction(c.GCS_RESULTSTR | c.GCS_CURSORPOS));
}

test "win32 IME caret position counts codepoints, not UTF-16 units" {
    const testing = std.testing;
    const ascii = [_]u16{ 'z', 'h', 'o', 'n', 'g' };
    for (0..ascii.len + 1) |i| {
        try testing.expectEqual(@as(?usize, i), imeCaretCodepointIndex(&ascii, @intCast(i)));
    }
    // Past the end clamps to the end.
    try testing.expectEqual(@as(?usize, 5), imeCaretCodepointIndex(&ascii, 6));
    try testing.expectEqual(@as(?usize, 5), imeCaretCodepointIndex(&ascii, std.math.maxInt(i32)));
    // Negative is IMM_ERROR_NODATA or IMM_ERROR_GENERAL: no caret.
    try testing.expectEqual(@as(?usize, null), imeCaretCodepointIndex(&ascii, -1));
    try testing.expectEqual(@as(?usize, null), imeCaretCodepointIndex(&ascii, -2));

    const cjk = [_]u16{ 0x4E2D, 0x56FD };
    try testing.expectEqual(@as(?usize, 1), imeCaretCodepointIndex(&cjk, 1));
    try testing.expectEqual(@as(?usize, 2), imeCaretCodepointIndex(&cjk, 2));

    // U+1F642 is two units. A position between them clamps down to the
    // start of the pair.
    const pair = [_]u16{ 'a', 0xD83D, 0xDE42, 'b' };
    try testing.expectEqual(@as(?usize, 1), imeCaretCodepointIndex(&pair, 1));
    try testing.expectEqual(@as(?usize, 1), imeCaretCodepointIndex(&pair, 2));
    try testing.expectEqual(@as(?usize, 2), imeCaretCodepointIndex(&pair, 3));
    try testing.expectEqual(@as(?usize, 3), imeCaretCodepointIndex(&pair, 4));
    try testing.expectEqual(@as(?usize, 0), imeCaretCodepointIndex(&.{}, 0));
}

test "win32 IME composition reaches the surface with its caret" {
    const testing = std.testing;
    const Target = struct {
        calls: usize = 0,
        text: ?[]const u8 = null,
        caret: ?usize = null,
        target: ?CoreSurface.PreeditTarget = null,
        buf: [64]u8 = undefined,

        fn preeditCaretCallback(self: *@This(), text: ?[]const u8, caret: ?usize, target: ?CoreSurface.PreeditTarget) void {
            self.calls += 1;
            self.caret = caret;
            self.target = target;
            self.text = if (text) |t| blk: {
                @memcpy(self.buf[0..t.len], t);
                break :blk self.buf[0..t.len];
            } else null;
        }
    };
    var stack: [32]u8 = undefined;

    var target: Target = .{};
    const zhongguo = [_]u16{ 'z', 'h', 'o', 'n', 'g', 'g', 'u', 'o' };
    applyImeComposition(&target, testing.allocator, &zhongguo, 5, null, &stack);
    try testing.expectEqualStrings("zhongguo", target.text.?);
    try testing.expectEqual(@as(?usize, 5), target.caret);

    // A caret after a surrogate pair is an index into the UTF-8 text's
    // codepoints.
    const pair = [_]u16{ 0x4E2D, 0xD83D, 0xDE42, 'x' };
    applyImeComposition(&target, testing.allocator, &pair, 3, null, &stack);
    try testing.expectEqualStrings("\u{4E2D}\u{1F642}x", target.text.?);
    try testing.expectEqual(@as(?usize, 2), target.caret);

    // No caret keeps the text.
    applyImeComposition(&target, testing.allocator, &zhongguo, -1, null, &stack);
    try testing.expectEqualStrings("zhongguo", target.text.?);
    try testing.expectEqual(@as(?usize, null), target.caret);

    // An empty composition clears, and so does one that cannot convert.
    applyImeComposition(&target, testing.allocator, &.{}, 0, null, &stack);
    try testing.expectEqual(@as(?[]const u8, null), target.text);
    applyImeComposition(&target, testing.allocator, &zhongguo, 2, null, &stack);
    applyImeComposition(&target, testing.allocator, &.{0xD83D}, 1, null, &stack);
    try testing.expectEqual(@as(?[]const u8, null), target.text);
    try testing.expectEqual(@as(?usize, null), target.caret);
    try testing.expectEqual(@as(usize, 6), target.calls);

    // The target clause comes with them, and a clear drops it.
    const kana = [_]u16{ 0x304B, 0x306A, 0x6F22, 0x5B57, 0x5909, 0x63DB };
    const attrs = [_]u8{ c.ATTR_INPUT, c.ATTR_INPUT, c.ATTR_TARGET_CONVERTED, c.ATTR_TARGET_CONVERTED, c.ATTR_CONVERTED, c.ATTR_CONVERTED };
    applyImeComposition(&target, testing.allocator, &kana, 2, &attrs, &stack);
    try testing.expectEqual(@as(?usize, 2), target.caret);
    try testing.expectEqual(@as(?CoreSurface.PreeditTarget, .{ .start = 2, .end = 4 }), target.target);
    applyImeComposition(&target, testing.allocator, &kana, 2, null, &stack);
    try testing.expectEqual(@as(?CoreSurface.PreeditTarget, null), target.target);
    applyImeComposition(&target, testing.allocator, &kana, 2, &attrs, &stack);
    applyImeComposition(&target, testing.allocator, &.{}, 0, &.{}, &stack);
    try testing.expectEqual(@as(?CoreSurface.PreeditTarget, null), target.target);
}

test "win32 IME target clause is the first run the IME is converting" {
    const testing = std.testing;
    const T = CoreSurface.PreeditTarget;
    const I = c.ATTR_INPUT;
    const TC = c.ATTR_TARGET_CONVERTED;
    const CV = c.ATTR_CONVERTED;
    const TN = c.ATTR_TARGET_NOTCONVERTED;
    const units = [_]u16{ 'a', 'b', 'c', 'd', 'e', 'f' };

    // Japanese-shaped clauses: input, the target, converted.
    try testing.expectEqual(@as(?T, .{ .start = 2, .end = 4 }), imeTargetCodepointRange(&units, &.{ I, I, TC, TC, CV, CV }));
    // The target moved to the next clause.
    try testing.expectEqual(@as(?T, .{ .start = 4, .end = 6 }), imeTargetCodepointRange(&units, &.{ I, I, CV, CV, TC, TC }));
    // A target not yet converted counts too.
    try testing.expectEqual(@as(?T, .{ .start = 0, .end = 3 }), imeTargetCodepointRange(&units, &.{ TN, TN, TN, I, I, I }));
    // Two target runs: the first wins.
    try testing.expectEqual(@as(?T, .{ .start = 1, .end = 2 }), imeTargetCodepointRange(&units, &.{ I, TC, CV, TN, TN, I }));
    // No target: all input, or the other attributes.
    try testing.expectEqual(@as(?T, null), imeTargetCodepointRange(&units, &.{ I, I, I, I, I, I }));
    try testing.expectEqual(@as(?T, null), imeTargetCodepointRange(&units, &.{ CV, c.ATTR_INPUT_ERROR, c.ATTR_FIXEDCONVERTED, 9, 0xff, I }));
    // No attributes, or not one per unit: never read past either.
    try testing.expectEqual(@as(?T, null), imeTargetCodepointRange(&units, null));
    try testing.expectEqual(@as(?T, null), imeTargetCodepointRange(&units, &.{ I, I, TC, TC, CV }));
    try testing.expectEqual(@as(?T, null), imeTargetCodepointRange(&units, &.{ TC, TC, TC, TC, TC, TC, TC }));
    try testing.expectEqual(@as(?T, null), imeTargetCodepointRange(&.{}, &.{}));
    try testing.expectEqual(@as(?T, null), imeTargetCodepointRange(units[0..1], &.{}));

    // U+1F642 is two units and one codepoint, with its first unit's
    // attribute.
    const pair = [_]u16{ 'a', 0xD83D, 0xDE42, 'b', 'c' };
    try testing.expectEqual(@as(?T, .{ .start = 1, .end = 2 }), imeTargetCodepointRange(&pair, &.{ I, TC, I, CV, CV }));
    try testing.expectEqual(@as(?T, .{ .start = 1, .end = 3 }), imeTargetCodepointRange(&pair, &.{ I, TC, TC, TC, CV }));
    try testing.expectEqual(@as(?T, .{ .start = 2, .end = 4 }), imeTargetCodepointRange(&pair, &.{ I, I, TC, TC, TC }));
    // A lone surrogate is a codepoint of its own, as the caret counts it.
    const lone = [_]u16{ 0xD83D, 'x' };
    try testing.expectEqual(@as(?T, .{ .start = 1, .end = 2 }), imeTargetCodepointRange(&lone, &.{ I, TC }));
}

test "win32 IME commit reports the effect that closed the surface" {
    const Target = struct {
        effect: CoreSurface.InputEffect,
        preedit_cleared: bool = false,
        notes: usize = 0,

        fn preeditCallback(self: *@This(), preedit: ?[]const u8) void {
            if (preedit == null) self.preedit_cleared = true;
        }

        fn keyCallback(self: *@This(), event: input.KeyEvent) !CoreSurface.InputEffect {
            try std.testing.expectEqualStrings("\u{65E5}", event.utf8);
            return self.effect;
        }

        fn noteInput(self: *@This(), _: []const u8) void {
            self.notes += 1;
        }
    };

    var open: Target = .{ .effect = .consumed };
    try std.testing.expectEqual(CoreSurface.InputEffect.consumed, commitImeText(&open, "\u{65E5}"));
    try std.testing.expect(open.preedit_cleared);
    try std.testing.expectEqual(@as(usize, 1), open.notes);

    var closed: Target = .{ .effect = .closed };
    try std.testing.expectEqual(CoreSurface.InputEffect.closed, commitImeText(&closed, "\u{65E5}"));
    try std.testing.expectEqual(@as(usize, 0), closed.notes);
}

/// The keyboard a test means the calling thread to have, all 256 key states
/// including the NumLock, CapsLock and ScrollLock toggles. The state is set on
/// the thread, for what Windows reads itself (`TranslateMessage`), and pinned,
/// so the readers in this file report it however the live keyboard changes
/// meanwhile (a key the user holds, NumLock). `release` puts back the thread's
/// own state and the previous pin.
pub const TestingKeyboard = struct {
    thread_state: [256]u8,
    previous_pin: ?[256]u8,

    pub fn pin(state: *const [256]u8) TestingKeyboard {
        var thread_state: [256]u8 = @as([256]u8, @splat(0));
        _ = sys.GetKeyboardState(&thread_state);
        const keyboard: TestingKeyboard = .{
            .thread_state = thread_state,
            .previous_pin = testing_pinned_state,
        };
        keyboard.set(state);
        return keyboard;
    }

    /// No key down and no toggle on.
    pub fn pinNone() TestingKeyboard {
        return pin(&(@as([256]u8, @splat(0))));
    }

    pub fn set(_: *const TestingKeyboard, state: *const [256]u8) void {
        testing_pinned_state = state.*;
        _ = sys.SetKeyboardState(state);
    }

    pub fn release(self: *const TestingKeyboard) void {
        testing_pinned_state = self.previous_pin;
        _ = sys.SetKeyboardState(&self.thread_state);
    }
};

/// A keyboard layout made active for the test thread only. `KLF_NOTELLSHELL`
/// keeps it out of the shell's input switcher, a layout the session did not
/// already have is unloaded again, and the thread's previous layout and key
/// state are restored.
///
/// Windows keeps a latched dead key per layout, shared by every thread and
/// process that translates with it, not per thread. Measured on one desktop:
/// another process translating a key on US-International between a dead key
/// and `e` takes the accent, and `e` comes out bare; one on US or German, or
/// passing `TO_UNICODE_NO_STATE_CHANGE`, does not. Two test suites running at
/// once took each other's accents, so every test process loads, uses and
/// unloads a layout while holding one mutex for the session.
const TestingLayout = struct {
    hkl: usize,
    previous: usize,
    loaded_here: bool,
    key_state: [256]u8,
    lock: windows.HANDLE,

    const lock_name = std.unicode.utf8ToUtf16LeStringLiteral("Local\\noctty-tests-keyboard-layouts");
    /// Each holder keeps the lock for a few milliseconds; a wait this long
    /// means a holder is stuck.
    const lock_timeout_ms = 60_000;

    fn activate(comptime klid: []const u8) error{TestingLayoutLock}!?TestingLayout {
        const lock = sys.CreateMutexW(null, 0, lock_name) orelse return error.TestingLayoutLock;
        switch (win32_sys.WaitForSingleObject(lock, lock_timeout_ms)) {
            // An abandoned lock is owned now; its holder exited mid-test.
            win32_types.WAIT_OBJECT_0, win32_types.WAIT_ABANDONED => {},
            else => {
                windows.CloseHandle(lock);
                return error.TestingLayoutLock;
            },
        }

        var before: [64]usize = undefined;
        const count = sys.GetKeyboardLayoutList(before.len, &before);
        const hkl = sys.LoadKeyboardLayoutW(
            std.unicode.utf8ToUtf16LeStringLiteral(klid),
            c.KLF_NOTELLSHELL,
        );
        if (hkl == 0) {
            unlock(lock);
            return null;
        }
        const loaded_here = for (before[0..@intCast(@max(count, 0))]) |existing| {
            if (existing == hkl) break false;
        } else true;

        var layout: TestingLayout = .{
            .hkl = hkl,
            .previous = sys.GetKeyboardLayout(0),
            .loaded_here = loaded_here,
            .key_state = undefined,
            .lock = lock,
        };
        if (sys.GetKeyboardState(&layout.key_state) == 0) layout.key_state = @as([256]u8, @splat(0));
        if (sys.ActivateKeyboardLayout(hkl, 0) == 0 or sys.GetKeyboardLayout(0) != hkl) {
            layout.deinit();
            return null;
        }
        return layout;
    }

    fn deinit(self: *const TestingLayout) void {
        _ = sys.SetKeyboardState(&self.key_state);
        _ = sys.ActivateKeyboardLayout(self.previous, 0);
        if (self.loaded_here) _ = sys.UnloadKeyboardLayout(self.hkl);
        unlock(self.lock);
    }

    fn unlock(lock: windows.HANDLE) void {
        _ = sys.ReleaseMutex(lock);
        windows.CloseHandle(lock);
    }
};

/// A hidden window for `TranslateMessage` to post character messages to.
fn testingKeyWindow() ?sys.HWND {
    return sys.CreateWindowExW(
        0,
        std.unicode.utf8ToUtf16LeStringLiteral("STATIC"),
        std.unicode.utf8ToUtf16LeStringLiteral(""),
        c.WS_POPUP,
        0,
        0,
        1,
        1,
        null,
        null,
        sys.GetModuleHandleW(null),
        null,
    );
}

/// The core's side of a key dispatch: encode the event the way
/// `Surface.keyCallback` does and keep the bytes it would write to the pty.
const TestingTerminal = struct {
    opts: input.key_encode.Options,
    bytes: [256]u8 = undefined,
    len: usize = 0,

    fn keyCallback(self: *TestingTerminal, event: input.KeyEvent) !CoreSurface.InputEffect {
        var writer: std.Io.Writer = .fixed(self.bytes[self.len..]);
        try input.key_encode.encode(&writer, event, self.opts);
        const written = writer.buffered().len;
        self.len += written;
        return if (written == 0) .ignored else .consumed;
    }

    fn noteInput(_: *TestingTerminal, _: []const u8) void {}

    fn output(self: *const TestingTerminal) []const u8 {
        return self.bytes[0..self.len];
    }
};

/// One key message the way the app handles it: the pump translates it, the
/// surface's window procedure takes the characters translation queued and
/// dispatches the key, and the pump then dispatches whatever is still queued.
fn testingDeliverKeyMessage(
    terminal: *TestingTerminal,
    chars: *DeferredCharState,
    hwnd: sys.HWND,
    msg: UINT,
    vk: UINT,
    lParam: LPARAM,
    defer_plain_text: bool,
) void {
    const key_message: sys.MSG = .{
        .hwnd = hwnd,
        .message = msg,
        .wParam = vk,
        .lParam = lParam,
        .time = 0,
        .pt = .{ .x = 0, .y = 0 },
        .lPrivate = 0,
    };
    _ = sys.TranslateMessage(&key_message);
    // The thread's live state moves once the key is translated, as drift in
    // the live keyboard would (a held Ctrl, NumLock on): the dispatch has to
    // report the state the test pinned.
    const resynced = testingDriftedKeyboardState();
    _ = sys.SetKeyboardState(&resynced);
    const typed: TypedChars = if (msg == c.WM_KEYDOWN) takeTypedChars(hwnd) else .{};
    dispatchKeyMessage(terminal, chars, msg, vk, lParam, defer_plain_text, false, terminal.opts.win32InputRecords(), &typed);

    var queued: sys.MSG = undefined;
    while (takeCharMessage(hwnd, &queued)) {
        dispatchCharMessage(terminal, chars, queued.message, queued.wParam, queued.lParam, false);
    }
}

/// A live keyboard that drifted from what a test pinned: Ctrl held and every
/// lock on.
fn testingDriftedKeyboardState() [256]u8 {
    var state: [256]u8 = @as([256]u8, @splat(0));
    state[c.VK_CONTROL] = 0x80;
    state[c.VK_LCONTROL] = 0x80;
    state[c.VK_NUMLOCK] = 1;
    state[c.VK_CAPITAL] = 1;
    state[c.VK_SCROLL] = 1;
    return state;
}

const TestingKey = struct {
    vk: UINT,
    ctrl: bool = false,
    shift: bool = false,
    /// Left Ctrl and right Alt held: the state Windows keeps while AltGr is
    /// down.
    alt_gr: bool = false,
    /// An enhanced key (`KF_EXTENDED` in `lParam`): the cursor keys, Insert,
    /// Delete, Home, End, the paging keys and the numpad Enter.
    extended: bool = false,
    /// The key message of the left Ctrl Windows synthesizes for AltGr
    /// (`FAKE_KEYSTROKE` in `lParam`).
    fake: bool = false,
    /// Press and release, or only one half to hold a key across others, or
    /// an autorepeat of a key held down.
    stroke: enum { tap, down, up, repeat } = .tap,
};

/// Type each key in turn, with the thread's key state set the way the
/// keyboard driver would set it.
fn testingTypeKeys(
    terminal: *TestingTerminal,
    hwnd: sys.HWND,
    keys: []const TestingKey,
    defer_plain_text: bool,
) void {
    var chars: DeferredCharState = .{};
    var held: [256]u8 = @as([256]u8, @splat(0));
    const keyboard = TestingKeyboard.pin(&held);
    defer keyboard.release();
    for (keys) |key| {
        var state = held;
        if (key.ctrl) {
            state[c.VK_CONTROL] = 0x80;
            state[c.VK_LCONTROL] = 0x80;
        }
        if (key.shift) {
            state[c.VK_SHIFT] = 0x80;
            state[c.VK_LSHIFT] = 0x80;
        }
        if (key.alt_gr) {
            state[c.VK_CONTROL] = 0x80;
            state[c.VK_LCONTROL] = 0x80;
            state[c.VK_MENU] = 0x80;
            state[c.VK_RMENU] = 0x80;
        }
        const scan: usize = sys.MapVirtualKeyW(key.vk, c.MAPVK_VK_TO_VSC);
        const down: usize = 1 | (scan << 16) |
            (if (key.extended) @as(usize, c.KF_EXTENDED) else 0) |
            (if (key.fake) FAKE_KEYSTROKE else 0);
        if (key.stroke != .up) {
            state[key.vk] = 0x80;
            if (key.stroke == .down) held[key.vk] = 0x80;
            keyboard.set(&state);
            const repeat: usize = if (key.stroke == .repeat) 1 << 30 else 0;
            testingDeliverKeyMessage(terminal, &chars, hwnd, c.WM_KEYDOWN, key.vk, @bitCast(down | repeat), defer_plain_text);
        }
        if (key.stroke == .tap or key.stroke == .up) {
            state[key.vk] = 0;
            held[key.vk] = 0;
            keyboard.set(&state);
            const up = down | (1 << 30) | (1 << 31);
            testingDeliverKeyMessage(terminal, &chars, hwnd, c.WM_KEYUP, key.vk, @bitCast(up), defer_plain_text);
        }
    }
}

test "win32 control key state mirrors the console host's record bits" {
    var state: [256]u8 = @as([256]u8, @splat(0));
    try std.testing.expectEqual(@as(u16, 0), controlKeyStateFromState(&state, 0));
    try std.testing.expectEqual(ControlKeyState.enhanced_key, controlKeyStateFromState(&state, @bitCast(@as(usize, c.KF_EXTENDED))));

    // AltGr arrives as Windows synthesizes it: left Ctrl plus right Alt.
    state[c.VK_LCONTROL] = 0x80;
    state[c.VK_RMENU] = 0x80;
    state[c.VK_MENU] = 0x80;
    state[c.VK_CONTROL] = 0x80;
    try std.testing.expectEqual(ControlKeyState.left_ctrl | ControlKeyState.right_alt, controlKeyStateFromState(&state, 0));

    state = @as([256]u8, @splat(0));
    state[c.VK_SHIFT] = 0x80;
    state[c.VK_LMENU] = 0x80;
    state[c.VK_RCONTROL] = 0x80;
    state[c.VK_CAPITAL] = 1;
    state[c.VK_NUMLOCK] = 1;
    state[c.VK_SCROLL] = 1;
    try std.testing.expectEqual(
        ControlKeyState.shift | ControlKeyState.left_alt | ControlKeyState.right_ctrl |
            ControlKeyState.capslock_on | ControlKeyState.numlock_on | ControlKeyState.scrolllock_on,
        controlKeyStateFromState(&state, 0),
    );
}

test "win32 key record takes the pump's characters and translates releases" {
    var state: [256]u8 = @as([256]u8, @splat(0));
    state[c.VK_SHIFT] = 0x80;
    var typed: TypedChars = .{ .len = 2 };
    typed.units[0] = '\'';
    typed.units[1] = '\r';
    const lParam: LPARAM = @bitCast(@as(usize, 1 | (28 << 16)));

    const press = win32KeyRecord(c.VK_RETURN, lParam, .press, &state, &typed, .full);
    try std.testing.expectEqual(@as(u16, 13), press.vk);
    try std.testing.expectEqual(@as(u16, 28), press.scan_code);
    try std.testing.expectEqual(ControlKeyState.shift, press.control_key_state);
    try std.testing.expectEqual(@as(u16, 1), press.repeat_count);
    try std.testing.expectEqualSlices(u16, &.{ '\'', '\r' }, press.typed());

    // A dead key latched nothing to type. A release ignores the queued
    // characters and translates the key itself, as the console host's key
    // break does; a function key translates to nothing.
    const dead: TypedChars = .{ .dead = true };
    try std.testing.expectEqual(@as(usize, 0), win32KeyRecord(c.VK_OEM_7, lParam, .press, &state, &dead, .full).typed().len);
    // A system key break (Alt chord) is not translated.
    try std.testing.expectEqual(@as(usize, 0), win32KeyRecord(c.VK_RETURN, lParam, .release, &state, null, .none).typed().len);
    if (builtin.os.tag == .windows) {
        try std.testing.expectEqualSlices(u16, &.{'\r'}, win32KeyRecord(c.VK_RETURN, lParam, .release, &state, &typed, .full).typed());
        // The latched dead key's release keeps one unit of the layout's two.
        try std.testing.expect(win32KeyRecord(c.VK_OEM_7, lParam, .release, &state, null, .first_unit).typed().len <= 1);
        try std.testing.expectEqual(@as(usize, 0), win32KeyRecord(c.VK_F1 + 12, 0, .release, &state, &typed, .full).typed().len);
    }

    // A repeat count of zero (a synthesized message) is reported as one.
    try std.testing.expectEqual(@as(u16, 1), win32KeyRecord(c.VK_RETURN, 0, .release, &state, null, .full).repeat_count);
    const repeated: LPARAM = @bitCast(@as(usize, 3 | (28 << 16) | c.KF_REPEAT));
    try std.testing.expectEqual(@as(u16, 3), win32KeyRecord(c.VK_RETURN, repeated, .repeat, &state, &typed, .full).repeat_count);
}

// The console host makes no record for the key messages it ignores: the
// left Ctrl Windows synthesizes for AltGr (`FAKE_KEYSTROKE`) and a key the
// IME took. Neither does noctty, while the ordinary message keeps its record.
test "win32 key record is skipped for the key messages the console host ignores" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const keyboard = TestingKeyboard.pinNone();
    defer keyboard.release();
    const lParam: LPARAM = @bitCast(@as(usize, 1 | (29 << 16)));
    const real = keyMessage(c.WM_KEYDOWN, c.VK_CONTROL, lParam, false, null, true, false).?;
    try std.testing.expect(real.event.win32 != null);
    try std.testing.expectEqual(@as(u16, c.VK_CONTROL), real.event.win32.?.vk);
    const fake = keyMessage(c.WM_KEYDOWN, c.VK_CONTROL, @bitCast(lParamBits(lParam) | FAKE_KEYSTROKE), false, null, true, false).?;
    try std.testing.expect(fake.event.win32 == null);
    try std.testing.expectEqual(input.Action.press, fake.event.action);
    const fake_up = keyMessage(c.WM_KEYUP, c.VK_CONTROL, @bitCast(lParamBits(lParam) | FAKE_KEYSTROKE | (1 << 31) | c.KF_REPEAT), false, null, true, false).?;
    try std.testing.expect(fake_up.event.win32 == null);
    const ime = keyMessage(c.WM_KEYDOWN, c.VK_PROCESSKEY, lParam, false, null, true, false).?;
    try std.testing.expect(ime.event.win32 == null);
}

// The tests that run key messages through the live readers pin the thread's
// whole keyboard state. "Expected NumLock bit 0, found 32" and a stray
// LEFT_CTRL were those readers reporting a state other than the one the test
// had set (why was not found), so the live keyboard changing after the pin
// must change nothing.
test "win32 key messages report the keyboard state a test pinned, not the live keyboard" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const keyboard = TestingKeyboard.pinNone();
    defer keyboard.release();

    // The thread's own state now says Ctrl is down and every toggle is on.
    const live = testingDriftedKeyboardState();
    _ = sys.SetKeyboardState(&live);

    const lParam: LPARAM = @bitCast(@as(usize, 1 | (30 << 16)));
    const idle = keyMessage(c.WM_KEYDOWN, c.VK_A, lParam, false, null, true, false).?;
    try std.testing.expectEqual(@as(u16, 0), idle.event.win32.?.control_key_state);
    try std.testing.expect(std.meta.eql(input.Mods{}, idle.event.mods));
    try std.testing.expect(!keyPressed(c.VK_CONTROL));
    try std.testing.expect(!keyToggled(c.VK_NUMLOCK));

    // What the test asks for is what the readers report, toggles included.
    var wanted: [256]u8 = @as([256]u8, @splat(0));
    wanted[c.VK_SHIFT] = 0x80;
    wanted[c.VK_LSHIFT] = 0x80;
    wanted[c.VK_NUMLOCK] = 1;
    keyboard.set(&wanted);
    const locked = keyMessage(c.WM_KEYDOWN, c.VK_A, lParam, false, null, true, false).?;
    try std.testing.expectEqual(
        ControlKeyState.shift | ControlKeyState.numlock_on,
        locked.event.win32.?.control_key_state,
    );
    try std.testing.expect(locked.event.mods.shift and locked.event.mods.num_lock);
    try std.testing.expect(!locked.event.mods.ctrl and !locked.event.mods.caps_lock);
    try std.testing.expect(keyPressed(c.VK_SHIFT) and !keyPressed(c.VK_CONTROL));
    try std.testing.expect(keyToggled(c.VK_NUMLOCK) and !keyToggled(c.VK_CAPITAL));
}

// Driven through the real US and US-International layouts and the real
// TranslateMessage with Win32 input mode on, every key message has to come
// out as the record the console host itself would have made: a key down per
// character the key typed, with the key's own virtual key and scan code and
// the control state Windows reported, a single record with no character for
// a key that typed nothing (a dead key, Ctrl+comma, F13), and one release
// record carrying the key's own translation, as the console host's
// char-break record does. Nothing is typed after the record.
test "win32 input records on real layouts match the console host's records" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const hwnd = testingKeyWindow() orelse return error.SkipZigTest;
    defer _ = sys.DestroyWindow(hwnd);

    const Case = struct { keys: []const TestingKey, expect: []const u8 };
    const a: TestingKey = .{ .vk = c.VK_A };
    const e: TestingKey = .{ .vk = c.VK_A + 4 };
    const enter: TestingKey = .{ .vk = c.VK_RETURN };
    const shift_enter: TestingKey = .{ .vk = c.VK_RETURN, .shift = true };
    const ctrl_bracket: TestingKey = .{ .vk = c.VK_OEM_4, .ctrl = true };
    const ctrl_comma: TestingKey = .{ .vk = c.VK_OEM_COMMA, .ctrl = true };
    const f13: TestingKey = .{ .vk = c.VK_F1 + 12 };
    const left: TestingKey = .{ .vk = c.VK_LEFT, .extended = true };
    const dead: TestingKey = .{ .vk = c.VK_OEM_7 };
    const shift: TestingKey = .{ .vk = c.VK_SHIFT };
    const shared = [_]Case{
        .{ .keys = &.{a}, .expect = "\x1b[65;30;97;1;0;1_\x1b[65;30;97;0;0;1_" },
        // Shift survives on Enter, which the legacy CR cannot carry.
        .{ .keys = &.{shift_enter}, .expect = "\x1b[13;28;13;1;16;1_\x1b[13;28;13;0;16;1_" },
        // Ctrl+[ is the ESC Windows typed, on its own key; Ctrl+comma types nothing.
        .{ .keys = &.{ctrl_bracket}, .expect = "\x1b[219;26;27;1;8;1_\x1b[219;26;27;0;8;1_" },
        .{ .keys = &.{ctrl_comma}, .expect = "\x1b[188;51;0;1;8;1_\x1b[188;51;0;0;8;1_" },
        .{ .keys = &.{f13}, .expect = "\x1b[124;100;0;1;0;1_\x1b[124;100;0;0;0;1_" },
        .{ .keys = &.{left}, .expect = "\x1b[37;75;0;1;256;1_\x1b[37;75;0;0;256;1_" },
    };
    const layouts = [_]struct { klid: []const u8, cases: []const Case }{
        .{ .klid = "00000409", .cases = &shared },
        .{
            .klid = "00020409",
            .cases = &(shared ++ [_]Case{
                // The dead key is a record of its own with no character, like the
                // console host's WM_DEADCHAR record; its release carries the accent
                // once; the composed character rides on the key that completed it.
                // The release of the key that completed it translates to the
                // bare letter: the dead state went into the key down.
                .{ .keys = &.{ dead, e }, .expect = "\x1b[222;40;0;1;0;1_\x1b[222;40;39;0;0;1_" ++
                    "\x1b[69;18;233;1;0;1_\x1b[69;18;101;0;0;1_" },
                // An accent that cannot combine is a second record on the key
                // that cancelled it, as the second WM_CHAR is in the console host.
                .{ .keys = &.{ dead, enter }, .expect = "\x1b[222;40;0;1;0;1_\x1b[222;40;39;0;0;1_" ++
                    "\x1b[13;28;39;1;0;1_\x1b[13;28;13;1;0;1_\x1b[13;28;13;0;0;1_" },
                // A Shift tap while the dead key is held types nothing and
                // leaves the accent latched, so the dead key's release still
                // carries it once and `e` still composes.
                .{ .keys = &.{ .{ .vk = c.VK_OEM_7, .stroke = .down }, shift, .{ .vk = c.VK_OEM_7, .stroke = .up }, e }, .expect = "\x1b[222;40;0;1;0;1_" ++
                    "\x1b[16;42;0;1;16;1_\x1b[16;42;0;0;0;1_\x1b[222;40;39;0;0;1_" ++
                    "\x1b[69;18;233;1;0;1_\x1b[69;18;101;0;0;1_" },
            }),
        },
        .{
            .klid = "00000407",
            .cases = &[_]Case{
                // AltGr as Windows posts it: a left Ctrl key message flagged
                // FAKE_KEYSTROKE, which the console host ignores (no record,
                // down or up), the right Alt, and the key with the raw
                // LEFT_CTRL|RIGHT_ALT state; its release carries `@` too.
                .{ .keys = &.{
                    .{ .vk = c.VK_CONTROL, .alt_gr = true, .fake = true, .stroke = .down },
                    .{ .vk = c.VK_MENU, .alt_gr = true, .extended = true, .stroke = .down },
                    .{ .vk = 'Q', .alt_gr = true },
                    .{ .vk = c.VK_MENU, .ctrl = true, .extended = true, .stroke = .up },
                    .{ .vk = c.VK_CONTROL, .fake = true, .stroke = .up },
                }, .expect = "\x1b[18;56;0;1;265;1_\x1b[81;16;64;1;9;1_\x1b[81;16;64;0;9;1_\x1b[18;56;0;0;264;1_" },
            },
        },
    };
    var ran: usize = 0;
    inline for (layouts) |layout| {
        if (try TestingLayout.activate(layout.klid)) |active| {
            defer active.deinit();
            ran += 1;
            for (layout.cases) |case| {
                var terminal: TestingTerminal = .{ .opts = .{
                    .windows_legacy = true,
                    .win32_input_mode = true,
                } };
                testingTypeKeys(&terminal, hwnd, case.keys, false);
                std.testing.expectEqualStrings(case.expect, terminal.output()) catch |err| {
                    std.debug.print("win32 input record case failed: layout {s} expect {s}\n", .{
                        layout.klid,
                        case.expect,
                    });
                    return err;
                };
            }
        }
    }
    if (ran == 0) return error.SkipZigTest;
}

// The pump runs TranslateMessage before the key message is dispatched, so a
// dead key is already latched when the surface sees its WM_KEYDOWN, and the
// key's character messages are already queued. Measured on these three
// layouts, a ToUnicode probe taken at that point sees the accent pressed twice
// (two units) rather than a dead key, and the key after it sees its own base
// letter rather than the composed one. Driven through the real layouts and the
// real TranslateMessage, every key has to reach the shell exactly once, and an
// accent that cannot combine comes out before the key that cancelled it.
test "win32 dead keys on real layouts deliver every key exactly once" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const hwnd = testingKeyWindow() orelse return error.SkipZigTest;
    defer _ = sys.DestroyWindow(hwnd);

    const e: TestingKey = .{ .vk = c.VK_A + 4 };
    const x: TestingKey = .{ .vk = c.VK_A + 23 };
    const space: TestingKey = .{ .vk = c.VK_SPACE };
    const enter: TestingKey = .{ .vk = c.VK_RETURN };
    const backspace: TestingKey = .{ .vk = c.VK_BACK };
    const tab: TestingKey = .{ .vk = c.VK_TAB };
    const ctrl_c: TestingKey = .{ .vk = c.VK_A + 2, .ctrl = true };
    const Case = struct { keys: []const TestingKey, expect: []const u8 };

    const layouts = [_]struct {
        klid: []const u8,
        dead: TestingKey,
        accent: []const u8,
        composed_e: []const u8,
    }{
        .{ .klid = "00020409", .dead = .{ .vk = c.VK_OEM_7 }, .accent = "'", .composed_e = "\u{E9}" },
        .{ .klid = "00000407", .dead = .{ .vk = c.VK_OEM_6 }, .accent = "\u{B4}", .composed_e = "\u{E9}" },
        .{ .klid = "0000040C", .dead = .{ .vk = c.VK_OEM_6 }, .accent = "^", .composed_e = "\u{EA}" },
    };
    var ran: usize = 0;
    inline for (layouts) |layout| {
        if (try TestingLayout.activate(layout.klid)) |active| {
            defer active.deinit();
            ran += 1;

            const cases = [_]Case{
                .{ .keys = &.{ layout.dead, e, enter }, .expect = layout.composed_e ++ "\r" },
                .{ .keys = &.{ layout.dead, e, backspace }, .expect = layout.composed_e ++ "\x7f" },
                .{ .keys = &.{ layout.dead, e, ctrl_c }, .expect = layout.composed_e ++ "\x03" },
                .{ .keys = &.{ layout.dead, space, tab }, .expect = layout.accent ++ "\t" },
                .{ .keys = &.{ layout.dead, x, enter }, .expect = layout.accent ++ "x\r" },
                .{ .keys = &.{ layout.dead, enter }, .expect = layout.accent ++ "\r" },
                .{ .keys = &.{ layout.dead, backspace }, .expect = layout.accent ++ "\x7f" },
            } ++ if (comptime std.mem.eql(u8, layout.klid, "00020409")) [_]Case{
                // Ctrl+[ carries `[` on its event but queues the accent and
                // then ESC; the chord itself encodes as CSI 91;5u.
                .{ .keys = &.{ layout.dead, .{ .vk = c.VK_OEM_4, .ctrl = true } }, .expect = layout.accent ++ "\x1b[91;5u" },
            } else [_]Case{};
            for (cases) |case| {
                var terminal: TestingTerminal = .{ .opts = .{ .alt_esc_prefix = true } };
                testingTypeKeys(&terminal, hwnd, case.keys, true);
                std.testing.expectEqualStrings(case.expect, terminal.output()) catch |err| {
                    std.debug.print("win32 dead key case failed: layout {s} expect {any}\n", .{
                        layout.klid,
                        case.expect,
                    });
                    return err;
                };
            }
        }
    }
    if (ran == 0) return error.SkipZigTest;
}

// Under Kitty `report_all` the text rides on the physical key event, so the
// event for the key after a dead key has to carry what the layout composed:
// `é` on the `e` key, or the accent and the letter together when they do not
// combine. The dead key sends nothing, not even its release, because its
// press only latched an accent; that holds when the next key is pressed
// before the dead key is released, too. A dead key held down types its
// accent twice on its first repeat, and that repeat is reported as its press.
test "win32 kitty report_all dead keys carry the composed text on the next key" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const hwnd = testingKeyWindow() orelse return error.SkipZigTest;
    defer _ = sys.DestroyWindow(hwnd);

    const active = (try TestingLayout.activate("00020409")) orelse return error.SkipZigTest;
    defer active.deinit();

    const flags: @import("../../terminal/kitty/key.zig").Flags = .{
        .disambiguate = true,
        .report_events = true,
        .report_all = true,
        .report_associated = true,
    };
    const quote: TestingKey = .{ .vk = c.VK_OEM_7 };
    const e: TestingKey = .{ .vk = c.VK_A + 4 };
    const cases = [_]struct { keys: []const TestingKey, expect: []const u8 }{
        .{ .keys = &.{ quote, e }, .expect = "\x1b[101;;233u\x1b[101;1:3u" },
        .{ .keys = &.{ quote, .{ .vk = c.VK_A + 23 } }, .expect = "\x1b[120;;39:120u\x1b[120;1:3u" },
        .{
            .keys = &.{ .{ .vk = c.VK_OEM_7, .stroke = .down }, .{ .vk = c.VK_A + 4, .stroke = .down }, .{ .vk = c.VK_OEM_7, .stroke = .up }, .{ .vk = c.VK_A + 4, .stroke = .up } },
            .expect = "\x1b[101;;233u\x1b[101;1:3u",
        },
        .{ .keys = &.{ quote, .{ .vk = c.VK_RETURN } }, .expect = "\x1b[39;;39u\x1b[13u\x1b[13;1:3u" },
        .{
            .keys = &.{ .{ .vk = c.VK_OEM_7, .stroke = .down }, .{ .vk = c.VK_OEM_7, .stroke = .repeat }, .{ .vk = c.VK_OEM_7, .stroke = .up } },
            .expect = "\x1b[39;;39:39u\x1b[39;1:3u",
        },
    };
    for (cases) |case| {
        var terminal: TestingTerminal = .{ .opts = .{ .kitty_flags = flags } };
        testingTypeKeys(&terminal, hwnd, case.keys, false);
        try std.testing.expectEqualStrings(case.expect, terminal.output());
    }
}

test "win32 hotkeySpecForTrigger maps physical key triggers" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;

    const spec = hotkeySpecForTrigger(.{
        .key = .{ .physical = .key_a },
        .mods = .{ .ctrl = true, .shift = true },
    }).?;

    try std.testing.expectEqual(@as(UINT, c.MOD_CONTROL | c.MOD_SHIFT), spec.modifiers);
    try std.testing.expectEqual(@as(UINT, c.VK_A), spec.vk);
}

test "win32 hotkeySpecForTrigger maps unicode triggers with implicit shift" {
    if (!testingUsLayout()) return error.SkipZigTest;

    const spec = hotkeySpecForTrigger(.{
        .key = .{ .unicode = '+' },
        .mods = .{ .alt = true },
    }).?;

    try std.testing.expectEqual(@as(UINT, c.MOD_ALT | c.MOD_SHIFT), spec.modifiers);
    try std.testing.expectEqual(@as(UINT, c.VK_OEM_PLUS), spec.vk);

    // A letter's case adds no Shift: in the window `ctrl+A` is Ctrl+A too.
    const letter = hotkeySpecForTrigger(.{
        .key = .{ .unicode = 'A' },
        .mods = .{ .ctrl = true },
    }).?;
    try std.testing.expectEqual(@as(UINT, c.MOD_CONTROL), letter.modifiers);
    try std.testing.expectEqual(@as(UINT, c.VK_A), letter.vk);
}

test "win32 a global hotkey on a character uses the key that types it" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const german = (try TestingLayout.activate("00000407")) orelse return error.SkipZigTest;
    defer german.deinit();

    for ([_]struct { u21, ?UnicodeHotkey }{
        .{ '/', .{ .vk = c.VK_0 + 7, .shift = true } },
        .{ '#', .{ .vk = c.VK_OEM_2, .shift = false } },
        .{ '\u{F6}', .{ .vk = c.VK_OEM_3, .shift = false } },
        .{ 'z', .{ .vk = c.VK_Z, .shift = false } },
        .{ '7', .{ .vk = c.VK_0 + 7, .shift = false } },
        // AltGr+Q and AltGr+8 stay on their US keys. AltGr+E has none.
        .{ '@', .{ .vk = c.VK_0 + 2, .shift = true } },
        .{ '[', .{ .vk = c.VK_OEM_4, .shift = false } },
        .{ '\u{20AC}', null },
    }) |case| {
        try std.testing.expectEqual(case[1], hotkeyUnicodeVirtualKey(case[0], german.hkl));
    }
}

test "win32 hotkeySpecForTrigger rejects unsupported catch-all triggers" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;

    try std.testing.expect(hotkeySpecForTrigger(.{
        .key = .catch_all,
        .mods = .{ .ctrl = true },
    }) == null);
}

test "win32 hotkeySpecEql detects duplicate resolved triggers" {
    if (!testingUsLayout()) return error.SkipZigTest;

    const physical = hotkeySpecForTrigger(.{
        .key = .{ .physical = .backquote },
        .mods = .{ .ctrl = true },
    }).?;
    const unicode = hotkeySpecForTrigger(.{
        .key = .{ .unicode = '`' },
        .mods = .{ .ctrl = true },
    }).?;
    const shifted = hotkeySpecForTrigger(.{
        .key = .{ .unicode = '~' },
        .mods = .{ .ctrl = true },
    }).?;

    try std.testing.expect(hotkeySpecEql(physical, unicode));
    try std.testing.expect(!hotkeySpecEql(physical, shifted));
}

test "win32 hotkeyRegistrationFailureReason names conflicts" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;

    try std.testing.expectEqualStrings(
        "already registered by another app or another noctty instance",
        hotkeyRegistrationFailureReason(.HOTKEY_ALREADY_REGISTERED),
    );
    try std.testing.expectEqualStrings(
        "access denied; hotkey may be reserved, occupied by an elevated app, or blocked by policy",
        hotkeyRegistrationFailureReason(.ACCESS_DENIED),
    );
}

test "win32 XButton wParam decoding maps forward and back buttons" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;

    // XBUTTON1 in HIWORD of wParam
    const wp1 = (@as(usize, c.XBUTTON1) << 16) | @as(usize, c.MK_XBUTTON1);
    try std.testing.expectEqual(c.XBUTTON1, highWord(wp1));

    // XBUTTON2 in HIWORD of wParam
    const wp2 = (@as(usize, c.XBUTTON2) << 16) | @as(usize, c.MK_XBUTTON2);
    try std.testing.expectEqual(c.XBUTTON2, highWord(wp2));

    // Back and forward are buttons 8 and 9, never the wheel's 4 and 5.
    try std.testing.expectEqual(input.MouseButton.eight, xMouseButton(wp1).?);
    try std.testing.expectEqual(input.MouseButton.nine, xMouseButton(wp2).?);
    try std.testing.expectEqual(@as(?input.MouseButton, null), xMouseButton(c.MK_XBUTTON1));
}

test "win32 quick select treats synthetic AltGr as label text instead of an action" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;

    var state: [256]u8 = @as([256]u8, @splat(0));
    state[c.VK_CONTROL] = 0x80;
    state[c.VK_LCONTROL] = 0x80;
    state[c.VK_MENU] = 0x80;
    state[c.VK_RMENU] = 0x80;
    const altgr = withoutSyntheticAltGr(modsFromKeyboardState(&state));
    try std.testing.expect(!altgr.ctrl);
    try std.testing.expect(!altgr.alt);

    state[c.VK_RMENU] = 0;
    state[c.VK_LMENU] = 0x80;
    const explicit = withoutSyntheticAltGr(modsFromKeyboardState(&state));
    try std.testing.expect(explicit.ctrl);
    try std.testing.expect(explicit.alt);
}

test "win32 normalizeWheelDelta maps discrete wheel steps to pixel deltas" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;

    const event = normalizeWheelDelta(.{
        .settings = .{ .lines = 3, .chars = 5 },
        .cell_size = .{ .width = 8, .height = 16 },
        .viewport = .{ .width = 800, .height = 600 },
    }, .vertical, 120);

    try std.testing.expectApproxEqAbs(48.0, event.yoff, 0.0001);
    try std.testing.expectEqual(@as(f64, 0), event.xoff);
    try std.testing.expect(!event.mods.precision);
    try std.testing.expect(event.mods.pixel_delta);
}

test "win32 normalizeWheelDelta maps horizontal wheel steps to pixel deltas" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;

    const event = normalizeWheelDelta(.{
        .settings = .{ .lines = 3, .chars = 5 },
        .cell_size = .{ .width = 8, .height = 16 },
        .viewport = .{ .width = 800, .height = 600 },
    }, .horizontal, 120);

    try std.testing.expectApproxEqAbs(40.0, event.xoff, 0.0001);
    try std.testing.expectEqual(@as(f64, 0), event.yoff);
    try std.testing.expect(!event.mods.precision);
    try std.testing.expect(event.mods.pixel_delta);
}

test "win32 normalizeWheelDelta scales high-resolution input proportionally" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;

    const event = normalizeWheelDelta(.{
        .settings = .{ .lines = 3, .chars = 3 },
        .cell_size = .{ .width = 8, .height = 16 },
        .viewport = .{ .width = 800, .height = 600 },
    }, .vertical, 40);

    try std.testing.expectApproxEqAbs(16.0 / 3.0, event.yoff, 0.0001);
    try std.testing.expect(event.mods.precision);
    try std.testing.expect(event.mods.pixel_delta);
}

test "win32 normalizeWheelDelta honors page scroll settings" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;

    const event = normalizeWheelDelta(.{
        .settings = .{ .lines = c.WHEEL_PAGESCROLL, .chars = 3 },
        .cell_size = .{ .width = 8, .height = 16 },
        .viewport = .{ .width = 800, .height = 600 },
    }, .vertical, 120);

    try std.testing.expectApproxEqAbs(584.0, event.yoff, 0.0001);
    try std.testing.expect(!event.mods.precision);
    try std.testing.expect(event.mods.pixel_delta);
}

test "win32 normalizeWheelDelta ignores page scroll settings for high-resolution input" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;

    const event = normalizeWheelDelta(.{
        .settings = .{ .lines = c.WHEEL_PAGESCROLL, .chars = 3 },
        .cell_size = .{ .width = 8, .height = 16 },
        .viewport = .{ .width = 800, .height = 600 },
    }, .vertical, 40);

    try std.testing.expectApproxEqAbs(16.0 / 3.0, event.yoff, 0.0001);
    try std.testing.expect(event.mods.precision);
    try std.testing.expect(event.mods.pixel_delta);
}

test "win32 normalizeWheelDelta ignores disabled notch settings for high-resolution input" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;

    const event = normalizeWheelDelta(.{
        .settings = .{ .lines = 0, .chars = 0 },
        .cell_size = .{ .width = 8, .height = 16 },
        .viewport = .{ .width = 800, .height = 600 },
    }, .vertical, 40);

    try std.testing.expectApproxEqAbs(16.0 / 3.0, event.yoff, 0.0001);
    try std.testing.expect(event.mods.precision);
    try std.testing.expect(event.mods.pixel_delta);
}

// End of input declarations.
