//! Link-preview geometry and an unused hover-dwell tracker.
//!
//! The Win32 preview follows macOS `URLHoverBanner`: the URL is shown at
//! once, flush with the bottom of the hovered pane, on the left unless the
//! pointer lies in that left-hand footprint, in which case it sits on the
//! right. There is no dwell and no timeout. `place`, `sideForPointer`,
//! `writeDisplayUrl` and `middleEllipsis` are that banner.
//!
//! `HoverTracker` (idle -> dwelling -> shown, 500 ms dwell, 5 s timeout) is
//! not what macOS does and nothing in the runtime drives it. It stays so the
//! state machine keeps its tests.

const std = @import("std");

// ---------------------------------------------------------------------------
// Configuration
// ---------------------------------------------------------------------------

/// Milliseconds the cursor must dwell over a link before showing the tooltip.
pub const dwell_threshold_ms: u64 = 500;

/// Pixel radius within which cursor movement does not cancel the dwell timer.
pub const dwell_cancel_radius_px: i32 = 3;

/// Milliseconds the tooltip remains visible before auto-dismissing.
pub const tooltip_timeout_ms: u64 = 5000;

// ---------------------------------------------------------------------------
// Content model
// ---------------------------------------------------------------------------

pub const LinkKind = enum {
    /// OSC 8 hyperlink (with or without a title parameter).
    explicit,
    /// URL detected by the terminal's regex matcher.
    implicit,
};

pub const LinkHover = struct {
    kind: LinkKind,
    url: []const u8,
    title: ?[]const u8 = null,
    cursor_x: i32,
    cursor_y: i32,
    entered_at_ms: u64,
};

/// Returns the borrowed slice most suitable for tooltip display.
/// OSC 8 with title -> title; everything else -> url.
pub fn displayText(link: LinkHover) []const u8 {
    if (link.kind == .explicit) {
        if (link.title) |t| return t;
    }
    return link.url;
}

// ---------------------------------------------------------------------------
// Tracker state machine
// ---------------------------------------------------------------------------

pub const State = enum {
    idle,
    dwelling,
    shown,
};

pub const Action = enum { none, show, hide };

pub const HoverTracker = struct {
    state: State,
    current: ?LinkHover,
    last_move_x: i32,
    last_move_y: i32,
    shown_at_ms: u64,

    pub fn init() HoverTracker {
        return .{
            .state = .idle,
            .current = null,
            .last_move_x = 0,
            .last_move_y = 0,
            .shown_at_ms = 0,
        };
    }

    /// Called every mouse-move. `link` is null when the cursor is not
    /// over any recognized hyperlink.
    pub fn onMouseMove(
        self: *HoverTracker,
        x: i32,
        y: i32,
        link: ?LinkHover,
        now_ms: u64,
    ) Action {
        switch (self.state) {
            .idle => {
                if (link) |lk| {
                    self.state = .dwelling;
                    self.current = lk;
                    self.current.?.entered_at_ms = now_ms;
                    self.last_move_x = x;
                    self.last_move_y = y;
                }
                return .none;
            },
            .dwelling => {
                if (link == null) {
                    self.reset();
                    return .none; // was never shown; nothing to hide
                }
                if (beyondRadius(self.last_move_x, self.last_move_y, x, y)) {
                    // Significant movement -- restart the dwell timer.
                    self.current.?.entered_at_ms = now_ms;
                    self.last_move_x = x;
                    self.last_move_y = y;
                } else {
                    self.last_move_x = x;
                    self.last_move_y = y;
                }
                return .none;
            },
            .shown => {
                if (link == null) {
                    self.reset();
                    return .hide;
                }
                if (beyondRadius(self.last_move_x, self.last_move_y, x, y)) {
                    self.reset();
                    return .hide;
                }
                self.last_move_x = x;
                self.last_move_y = y;
                return .none;
            },
        }
    }

    /// Unconditional dismissal (click, keypress, etc.).
    pub fn dismiss(self: *HoverTracker) Action {
        if (self.state == .idle) return .none;
        const was_shown = self.state == .shown;
        self.reset();
        return if (was_shown) .hide else .none;
    }

    /// Periodic tick. Advances dwelling -> shown and enforces the display
    /// timeout on the shown state.
    pub fn tick(self: *HoverTracker, now_ms: u64) Action {
        switch (self.state) {
            .idle => return .none,
            .dwelling => {
                if (self.current) |cur| {
                    if (now_ms >= cur.entered_at_ms + dwell_threshold_ms) {
                        self.state = .shown;
                        self.shown_at_ms = now_ms;
                        return .show;
                    }
                }
                return .none;
            },
            .shown => {
                if (now_ms >= self.shown_at_ms + tooltip_timeout_ms) {
                    self.reset();
                    return .hide;
                }
                return .none;
            },
        }
    }

    fn reset(self: *HoverTracker) void {
        self.state = .idle;
        self.current = null;
    }
};

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

fn beyondRadius(ax: i32, ay: i32, bx: i32, by: i32) bool {
    const dx = bx - ax;
    const dy = by - ay;
    return dx * dx + dy * dy > dwell_cancel_radius_px * dwell_cancel_radius_px;
}

// ---------------------------------------------------------------------------
// Banner placement (macOS URLHoverBanner)
// ---------------------------------------------------------------------------

pub const Side = enum { left, right };

pub const Rect = struct {
    left: i32,
    top: i32,
    right: i32,
    bottom: i32,

    pub fn width(self: Rect) i32 {
        return self.right - self.left;
    }

    pub fn height(self: Rect) i32 {
        return self.bottom - self.top;
    }

    /// Half-open, matching the way the tab strip tiles its buttons: the
    /// right and bottom edges belong to whatever is past the banner.
    pub fn contains(self: Rect, x: i32, y: i32) bool {
        return x >= self.left and x < self.right and y >= self.top and y < self.bottom;
    }
};

pub const Size = struct {
    width: i32,
    height: i32,
};

/// Put a banner of `size` flush with the bottom of `pane` and with the
/// chosen side. A banner wider or taller than the pane is clamped to it.
pub fn place(pane: Rect, size: Size, side: Side) Rect {
    const pane_w = @max(0, pane.width());
    const pane_h = @max(0, pane.height());
    const w = @min(@max(0, size.width), pane_w);
    const h = @min(@max(0, size.height), pane_h);
    const top = pane.bottom - h;
    const left = switch (side) {
        .left => pane.left,
        .right => pane.right - w,
    };
    return .{ .left = left, .top = top, .right = left + w, .bottom = top + h };
}

/// Left, unless the pointer is inside the banner's left-hand footprint.
/// That is the macOS flip: the banner moves to the right only while the
/// pointer covers where the left banner would be.
pub fn sideForPointer(left_banner: Rect, x: i32, y: i32) Side {
    return if (left_banner.contains(x, y)) .right else .left;
}

/// Characters that can disguise a URL on one line. The same set
/// `App.isSafeLinkText` refuses before a link is opened.
fn isUnsafeDisplayScalar(cp: u21) bool {
    return switch (cp) {
        0x00...0x1F, 0x7F...0x9F, 0x061C, 0x200B...0x200F, 0x202A...0x202E, 0x2066...0x2069, 0x2028...0x2029, 0x2060, 0xFEFF => true,
        else => false,
    };
}

fn displayScalar(cp: u21, buf: *[16]u8) []const u8 {
    if (isUnsafeDisplayScalar(cp))
        return std.fmt.bufPrint(buf, "\\u{{{X}}}", .{cp}) catch unreachable;
    const len = std.unicode.utf8Encode(cp, buf) catch unreachable;
    return buf[0..len];
}

/// Keep both ends of the escaped URL, even before pixel fitting. Neither
/// cut can split a UTF-8 scalar or a visible escape.
pub fn writeDisplayUrl(url: []const u8, out: []u8) []u8 {
    const view = std.unicode.Utf8View.init(url) catch return out[0..0];
    var it = view.iterator();
    var tmp: [16]u8 = undefined;
    var written: usize = 0;
    var head: usize = 0;
    while (it.nextCodepoint()) |cp| {
        const part = displayScalar(cp, &tmp);
        if (part.len > out.len - written) break;
        @memcpy(out[written..][0..part.len], part);
        written += part.len;
        if (written <= (out.len -| 3) / 2) head = written;
    } else return out[0..written];

    if (out.len < 3) return out[0..0];
    @memcpy(out[head..][0..3], "...");
    written = head + 3;
    var end = url.len;
    var tail = out.len;
    while (end > 0) {
        var start = end - 1;
        while (url[start] & 0xc0 == 0x80) start -= 1;
        const part = displayScalar(std.unicode.utf8Decode(url[start..end]) catch unreachable, &tmp);
        if (part.len > tail - written) break;
        tail -= part.len;
        @memcpy(out[tail..][0..part.len], part);
        end = start;
    }
    @memmove(out[written..][0 .. out.len - tail], out[tail..]);
    return out[0 .. written + (out.len - tail)];
}

test "link preview bounds escaped URLs at scalar boundaries and keeps the real ending" {
    var buf: [19]u8 = undefined;
    try std.testing.expectEqualStrings("https://...\\u{A}終", writeDisplayUrl("https://" ++ @as([2050]u8, @splat('a')) ++ "\n終", &buf));
    try std.testing.expectEqualStrings("https://...12345678", writeDisplayUrl("https://example.com/12345678", &buf));
}

fn isHighSurrogate(unit: u16) bool {
    return unit >= 0xD800 and unit <= 0xDBFF;
}

fn isLowSurrogate(unit: u16) bool {
    return unit >= 0xDC00 and unit <= 0xDFFF;
}

const ellipsis = [_]u16{ '.', '.', '.' };

/// `text` with units dropped from the middle so `left + "..." + right` is
/// what remains. A cut does not split a surrogate pair. Null when `out` is
/// too small for that spelling.
fn composeMiddle(text: []const u16, drop: usize, out: []u16) ?[]const u16 {
    const removed = @min(drop, text.len);
    if (removed == text.len) {
        if (out.len < ellipsis.len) return null;
        @memcpy(out[0..ellipsis.len], &ellipsis);
        return out[0..ellipsis.len];
    }
    var left_len = (text.len - removed) / 2;
    var right_len = text.len - removed - left_len;
    if (left_len > 0 and isHighSurrogate(text[left_len - 1])) left_len -= 1;
    const right_start = text.len - right_len;
    if (right_len > 0 and isLowSurrogate(text[right_start])) right_len -= 1;
    const need = left_len + ellipsis.len + right_len;
    if (need > out.len) return null;
    @memcpy(out[0..left_len], text[0..left_len]);
    @memcpy(out[left_len..][0..ellipsis.len], &ellipsis);
    const tail = text[text.len - right_len ..];
    @memcpy(out[left_len + ellipsis.len ..][0..right_len], tail);
    return out[0..need];
}

/// Fit `text` to `max_width`, keeping the start and the end with `...`
/// between them. `widthOf` measures a UTF-16 slice. The result is written
/// into `out` (and may alias a prefix of `text` only when `text` already
/// fits and `out` is at least as long).
pub fn middleEllipsis(
    text: []const u16,
    max_width: i32,
    ctx: ?*anyopaque,
    widthOf: *const fn (?*anyopaque, []const u16) i32,
    out: []u16,
) []const u16 {
    if (text.len == 0 or out.len == 0 or max_width <= 0) return out[0..0];
    if (text.len <= out.len and widthOf(ctx, text) <= max_width) {
        @memcpy(out[0..text.len], text);
        return out[0..text.len];
    }
    if (widthOf(ctx, &ellipsis) > max_width) {
        var n: usize = 0;
        while (n < ellipsis.len and n < out.len) : (n += 1) {
            out[n] = '.';
            if (widthOf(ctx, out[0 .. n + 1]) > max_width) return out[0..n];
        }
        return out[0..n];
    }
    // Kerning can make the search skip a longer fit. Every accepted
    // spelling is measured, and dropping all units gives the already
    // measured ellipsis when the output buffer can hold it.
    var low: usize = 0;
    var high: usize = text.len + 1;
    var best: ?usize = null;
    while (low < high) {
        const drop = low + (high - low) / 2;
        const fits = if (composeMiddle(text, drop, out)) |made|
            widthOf(ctx, made) <= max_width
        else
            false;
        if (fits) {
            best = drop;
            high = drop;
        } else {
            low = drop + 1;
        }
    }
    const drop = best orelse return out[0..0];
    return composeMiddle(text, drop, out) orelse out[0..0];
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

fn testLink(kind: LinkKind, url: []const u8, title: ?[]const u8) LinkHover {
    return .{
        .kind = kind,
        .url = url,
        .title = title,
        .cursor_x = 0,
        .cursor_y = 0,
        .entered_at_ms = 0,
    };
}

test "idle to dwelling on move over link" {
    var t = HoverTracker.init();
    const link = testLink(.explicit, "https://example.com", null);
    const act = t.onMouseMove(10, 20, link, 100);
    try std.testing.expectEqual(Action.none, act);
    try std.testing.expectEqual(State.dwelling, t.state);
}

test "dwelling to shown after threshold" {
    var t = HoverTracker.init();
    const link = testLink(.explicit, "https://example.com", null);
    _ = t.onMouseMove(10, 20, link, 100);
    try std.testing.expectEqual(State.dwelling, t.state);

    // Before threshold -- still dwelling.
    try std.testing.expectEqual(Action.none, t.tick(500));
    try std.testing.expectEqual(State.dwelling, t.state);

    // At threshold boundary.
    try std.testing.expectEqual(Action.show, t.tick(600));
    try std.testing.expectEqual(State.shown, t.state);
}

test "shown stays shown while cursor within radius" {
    var t = HoverTracker.init();
    const link = testLink(.implicit, "https://example.com", null);
    _ = t.onMouseMove(10, 20, link, 0);
    _ = t.tick(600);
    try std.testing.expectEqual(State.shown, t.state);

    // Small move within the 3 px radius.
    const act = t.onMouseMove(12, 21, link, 700);
    try std.testing.expectEqual(Action.none, act);
    try std.testing.expectEqual(State.shown, t.state);
}

test "shown to hide on move beyond radius" {
    var t = HoverTracker.init();
    const link = testLink(.implicit, "https://example.com", null);
    _ = t.onMouseMove(10, 20, link, 0);
    _ = t.tick(600);
    try std.testing.expectEqual(State.shown, t.state);

    const act = t.onMouseMove(25, 20, link, 700);
    try std.testing.expectEqual(Action.hide, act);
    try std.testing.expectEqual(State.idle, t.state);
}

test "shown to hide on timeout" {
    var t = HoverTracker.init();
    const link = testLink(.explicit, "https://example.com", null);
    _ = t.onMouseMove(10, 20, link, 0);
    _ = t.tick(600);
    try std.testing.expectEqual(State.shown, t.state);

    // Before timeout.
    try std.testing.expectEqual(Action.none, t.tick(5500));
    // At/past timeout.
    try std.testing.expectEqual(Action.hide, t.tick(5600));
    try std.testing.expectEqual(State.idle, t.state);
}

test "dwelling resets on move beyond radius onto same link" {
    var t = HoverTracker.init();
    const link = testLink(.explicit, "https://example.com", null);
    _ = t.onMouseMove(10, 20, link, 100);
    try std.testing.expectEqual(State.dwelling, t.state);

    // Move beyond radius at t=200 -- dwell timer resets.
    _ = t.onMouseMove(20, 30, link, 200);
    try std.testing.expectEqual(State.dwelling, t.state);
    try std.testing.expectEqual(@as(u64, 200), t.current.?.entered_at_ms);

    // tick at t=500: only 300 ms since reset -- still dwelling.
    try std.testing.expectEqual(Action.none, t.tick(500));
    try std.testing.expectEqual(State.dwelling, t.state);

    // tick at t=700: 500 ms since reset -- now shown.
    try std.testing.expectEqual(Action.show, t.tick(700));
    try std.testing.expectEqual(State.shown, t.state);
}

test "cursor leaves link returns to idle" {
    var t = HoverTracker.init();
    const link = testLink(.explicit, "https://example.com", null);
    _ = t.onMouseMove(10, 20, link, 0);
    try std.testing.expectEqual(State.dwelling, t.state);

    const act = t.onMouseMove(10, 20, null, 100);
    try std.testing.expectEqual(Action.none, act);
    try std.testing.expectEqual(State.idle, t.state);
}

test "dismiss from shown returns hide" {
    var t = HoverTracker.init();
    const link = testLink(.explicit, "https://example.com", null);
    _ = t.onMouseMove(10, 20, link, 0);
    _ = t.tick(600);
    try std.testing.expectEqual(State.shown, t.state);

    const act = t.dismiss();
    try std.testing.expectEqual(Action.hide, act);
    try std.testing.expectEqual(State.idle, t.state);
}

fn unitWidth(_: ?*anyopaque, text: []const u16) i32 {
    return @intCast(text.len);
}

test "link preview banner sits flush with the bottom-left of its pane" {
    const placed = place(
        .{ .left = 10, .top = 40, .right = 400, .bottom = 300 },
        .{ .width = 80, .height = 24 },
        .left,
    );
    try std.testing.expectEqual(@as(i32, 10), placed.left);
    try std.testing.expectEqual(@as(i32, 276), placed.top);
    try std.testing.expectEqual(@as(i32, 90), placed.right);
    try std.testing.expectEqual(@as(i32, 300), placed.bottom);
}

test "link preview banner sits flush with the bottom-right when flipped" {
    const placed = place(
        .{ .left = 10, .top = 40, .right = 400, .bottom = 300 },
        .{ .width = 80, .height = 24 },
        .right,
    );
    try std.testing.expectEqual(@as(i32, 320), placed.left);
    try std.testing.expectEqual(@as(i32, 400), placed.right);
    try std.testing.expectEqual(@as(i32, 300), placed.bottom);
}

test "link preview banner is clamped to the pane" {
    const placed = place(
        .{ .left = 0, .top = 0, .right = 50, .bottom = 20 },
        .{ .width = 200, .height = 40 },
        .right,
    );
    try std.testing.expectEqual(@as(i32, 0), placed.left);
    try std.testing.expectEqual(@as(i32, 0), placed.top);
    try std.testing.expectEqual(@as(i32, 50), placed.right);
    try std.testing.expectEqual(@as(i32, 20), placed.bottom);
}

test "link preview flips to the right only while the pointer covers the left banner" {
    const left = place(
        .{ .left = 0, .top = 0, .right = 400, .bottom = 300 },
        .{ .width = 80, .height = 24 },
        .left,
    );
    try std.testing.expectEqual(Side.left, sideForPointer(left, 10, 200));
    try std.testing.expectEqual(Side.right, sideForPointer(left, 0, 276));
    try std.testing.expectEqual(Side.right, sideForPointer(left, 79, 299));
    // The right and bottom edges are outside the half-open footprint.
    try std.testing.expectEqual(Side.left, sideForPointer(left, 80, 290));
    try std.testing.expectEqual(Side.left, sideForPointer(left, 10, 300));
}

test "link preview display escapes a line break and keeps the rest of the url" {
    var buf: [64]u8 = undefined;
    const shown = writeDisplayUrl("http://example.com/\nbad", &buf);
    try std.testing.expectEqualStrings("http://example.com/\\u{A}bad", shown);
}

test "link preview display keeps an ordinary url unchanged" {
    var buf: [64]u8 = undefined;
    const url = "https://example.com/a";
    try std.testing.expectEqualStrings(url, writeDisplayUrl(url, &buf));
}

test "link preview non-monotonic widths still yield a measured fit" {
    const measure = struct {
        fn width(_: ?*anyopaque, text: []const u16) i32 {
            return switch (text.len) {
                3, 8 => 3,
                else => 12,
            };
        }
    }.width;
    const text = std.unicode.utf8ToUtf16LeStringLiteral("abcdefghij");
    var out: [16]u16 = undefined;
    const fitted = middleEllipsis(text, 4, null, measure, &out);
    try std.testing.expect(fitted.len != 0);
    try std.testing.expect(measure(null, fitted) <= 4);
}

test "link preview middle ellipsis keeps the start and the end" {
    const text = std.unicode.utf8ToUtf16LeStringLiteral("abcdefghijklmnopqrstuvwxyz");
    var out: [32]u16 = undefined;
    const fitted = middleEllipsis(text, 10, null, unitWidth, &out);
    try std.testing.expectEqual(@as(usize, 10), fitted.len);
    try std.testing.expectEqual(@as(u16, 'a'), fitted[0]);
    try std.testing.expectEqual(@as(u16, 'b'), fitted[1]);
    try std.testing.expectEqual(@as(u16, 'c'), fitted[2]);
    try std.testing.expectEqual(@as(u16, '.'), fitted[3]);
    try std.testing.expectEqual(@as(u16, 'z'), fitted[fitted.len - 1]);
}

test "link preview middle ellipsis leaves a short url alone" {
    const text = std.unicode.utf8ToUtf16LeStringLiteral("https://a.co");
    var out: [32]u16 = undefined;
    const fitted = middleEllipsis(text, 40, null, unitWidth, &out);
    try std.testing.expectEqualSlices(u16, text, fitted);
}

test "link preview middle ellipsis does not split a surrogate pair" {
    // 'a', U+1F600, then six letters. A width of 6 has to drop the pair
    // or keep it whole; either way no half of the pair is left behind.
    const text = [_]u16{ 'a', 0xD83D, 0xDE00, 'b', 'c', 'd', 'e', 'f' };
    var out: [16]u16 = undefined;
    const fitted = middleEllipsis(&text, 6, null, unitWidth, &out);
    try std.testing.expect(fitted.len <= 6);
    var i: usize = 0;
    while (i < fitted.len) : (i += 1) {
        if (fitted[i] >= 0xD800 and fitted[i] <= 0xDBFF) {
            try std.testing.expect(i + 1 < fitted.len);
            try std.testing.expect(fitted[i + 1] >= 0xDC00 and fitted[i + 1] <= 0xDFFF);
            i += 1;
        } else {
            try std.testing.expect(!(fitted[i] >= 0xDC00 and fitted[i] <= 0xDFFF));
        }
    }
}

test "displayText picks title then url" {
    const with_title = testLink(.explicit, "https://example.com", "Example Site");
    try std.testing.expectEqualStrings("Example Site", displayText(with_title));

    const without_title = testLink(.explicit, "https://example.com", null);
    try std.testing.expectEqualStrings("https://example.com", displayText(without_title));

    const implicit = testLink(.implicit, "https://example.com/path", null);
    try std.testing.expectEqualStrings("https://example.com/path", displayText(implicit));
}
