//! Host-independent Win32 GDI paint primitives.

const std = @import("std");
const builtin = @import("builtin");

const c = @import("consts.zig");
const sys = @import("sys.zig");
const win32_types = @import("../win32_types.zig");

const HDC = win32_types.HDC;
const RECT = sys.RECT;
const UINT = win32_types.UINT;

/// Linear-interpolate two `COLORREF`-shaped values (`0x00BBGGRR` on
/// Windows GDI) by `alpha` in [0, 1]. `alpha = 0` returns `a`,
/// `alpha = 1` returns `b`. Used for pre-composited alpha on paths
/// where GDI cannot render RGBA directly.
pub fn blendColorRGB(a: u32, b: u32, alpha: f32) u32 {
    const t: f32 = std.math.clamp(alpha, 0.0, 1.0);
    const inv: f32 = 1.0 - t;
    const ar: u32 = a & 0xFF;
    const ag: u32 = (a >> 8) & 0xFF;
    const ab: u32 = (a >> 16) & 0xFF;
    const br: u32 = b & 0xFF;
    const bg: u32 = (b >> 8) & 0xFF;
    const bb: u32 = (b >> 16) & 0xFF;
    const rr: u32 = @intFromFloat(@as(f32, @floatFromInt(ar)) * inv + @as(f32, @floatFromInt(br)) * t);
    const gg: u32 = @intFromFloat(@as(f32, @floatFromInt(ag)) * inv + @as(f32, @floatFromInt(bg)) * t);
    const bb2: u32 = @intFromFloat(@as(f32, @floatFromInt(ab)) * inv + @as(f32, @floatFromInt(bb)) * t);
    return (bb2 << 16) | (gg << 8) | rr;
}

pub fn fillSolidRect(hdc: HDC, rect: RECT, color: u32) void {
    const brush = sys.GetStockObject(c.DC_BRUSH) orelse return;
    _ = sys.SetDCBrushColor(hdc, color);
    _ = sys.FillRect(hdc, &rect, brush);
}

pub fn drawRectBorder(hdc: HDC, rect: RECT, color: u32, thickness: i32) void {
    if (rect.right <= rect.left or rect.bottom <= rect.top or thickness <= 0) return;
    const stroke = @min(thickness, @min(rect.right - rect.left, rect.bottom - rect.top));
    fillSolidRect(hdc, .{ .left = rect.left, .top = rect.top, .right = rect.right, .bottom = rect.top + stroke }, color);
    fillSolidRect(hdc, .{ .left = rect.left, .top = rect.bottom - stroke, .right = rect.right, .bottom = rect.bottom }, color);
    fillSolidRect(hdc, .{ .left = rect.left, .top = rect.top + stroke, .right = rect.left + stroke, .bottom = rect.bottom - stroke }, color);
    fillSolidRect(hdc, .{ .left = rect.right - stroke, .top = rect.top + stroke, .right = rect.right, .bottom = rect.bottom - stroke }, color);
}

pub fn textOutWz(hdc: HDC, x: i32, y: i32, text: [:0]const u16) void {
    const len = utf16GdiTextLen(text);
    if (len == 0) return;
    _ = sys.TextOutW(hdc, x, y, text.ptr, len);
}

pub fn drawTextWz(hdc: HDC, text: [:0]const u16, rect: *RECT, format: UINT) void {
    const len = utf16GdiTextLen(text);
    if (len == 0) return;
    _ = sys.DrawTextW(hdc, text.ptr, len, rect, format);
}

pub fn drawRoundedRect(hdc: HDC, rect: RECT, bg: u32, border: u32, radius: i32) void {
    const stock_brush = sys.GetStockObject(c.DC_BRUSH) orelse return;
    const stock_pen = sys.GetStockObject(c.DC_PEN) orelse return;
    _ = sys.SetDCBrushColor(hdc, bg);
    _ = sys.SetDCPenColor(hdc, border);
    const old_brush = sys.SelectObject(hdc, stock_brush);
    const old_pen = sys.SelectObject(hdc, stock_pen);
    // GDI strokes are centered; the inset prevents clipping at the edges.
    _ = sys.RoundRect(hdc, rect.left + 1, rect.top + 1, rect.right - 1, rect.bottom - 1, radius, radius);
    _ = sys.SelectObject(hdc, old_pen);
    _ = sys.SelectObject(hdc, old_brush);
}

/// Tabs at a maximized/fullscreen client edge have square upper corners.
/// Other buttons keep the shared rounded rectangle's physical-pixel inset.
pub fn drawTabButton(hdc: HDC, rect: RECT, bg: u32, border: u32, radius: i32, flush_top: bool) void {
    drawRoundedRect(hdc, rect, bg, border, radius);
    if (!flush_top or rect.right - rect.left <= 2 or rect.bottom - rect.top <= 2) return;
    // Keep the original lower corners and side inset. Replace only the
    // rounded upper cap, whose usual one-pixel inset leaves a visible gap
    // even when the tab HWND starts at the maximized client edge.
    const cap_bottom = @min(rect.bottom - 1, rect.top + @max(2, radius));
    fillSolidRect(hdc, .{ .left = rect.left + 1, .top = rect.top, .right = rect.right - 1, .bottom = cap_bottom }, bg);
    drawRectBorder(hdc, .{ .left = rect.left + 1, .top = rect.top, .right = rect.right - 1, .bottom = cap_bottom + 1 }, border, 1);
    // The cap is open below: the rounded rectangle already painted there.
    fillSolidRect(hdc, .{ .left = rect.left + 2, .top = cap_bottom, .right = rect.right - 2, .bottom = cap_bottom + 1 }, bg);
}

/// Stroke a focus ring without erasing content already painted inside it.
pub fn drawRoundedOutline(hdc: HDC, rect: RECT, border: u32, radius: i32) void {
    const brush = sys.GetStockObject(c.NULL_BRUSH) orelse return;
    const pen = sys.GetStockObject(c.DC_PEN) orelse return;
    const old_color = sys.SetDCPenColor(hdc, border);
    defer _ = sys.SetDCPenColor(hdc, old_color);
    const old_brush = sys.SelectObject(hdc, brush);
    defer _ = sys.SelectObject(hdc, old_brush);
    const old_pen = sys.SelectObject(hdc, pen);
    defer _ = sys.SelectObject(hdc, old_pen);
    _ = sys.RoundRect(hdc, rect.left + 1, rect.top + 1, rect.right - 1, rect.bottom - 1, radius, radius);
}

/// The small status badge a tab draws for its programs (OSC 7501). Every
/// badge has its own shape, so the state still reads in high contrast,
/// where all of them are drawn in the text color.
pub const StatusBadge = union(enum) {
    /// Working: a ring. With a progress percentage, a bright arc runs
    /// clockwise from the top over a muted track; without one, the whole
    /// ring is bright.
    ring: ?u8,
    /// Blocked on the user: a filled disc.
    disc,
    /// Done: a check mark.
    check,
    /// Failed: a cross.
    cross,
};

/// Draw `badge` inside the square `rect` in `color`, with lines `stroke`
/// pixels wide. A progress ring's track is `color` faded into `bg`, or in
/// high contrast, which allows only system colors, a hairline in `color`.
pub fn drawStatusBadge(
    hdc: HDC,
    rect: RECT,
    badge: StatusBadge,
    color: u32,
    bg: u32,
    stroke: i32,
    high_contrast: bool,
) void {
    const size = rect.right - rect.left;
    if (size < 4 or rect.bottom - rect.top != size) return;
    const pen = sys.CreatePen(c.PS_SOLID, stroke, color) orelse return;
    defer _ = sys.DeleteObject(pen);
    const brush = sys.GetStockObject(c.DC_BRUSH) orelse return;
    const no_brush = sys.GetStockObject(c.NULL_BRUSH) orelse return;
    const no_pen = sys.GetStockObject(c.NULL_PEN) orelse return;
    _ = sys.SetDCBrushColor(hdc, color);
    const old_pen = sys.SelectObject(hdc, pen);
    defer _ = sys.SelectObject(hdc, old_pen);
    const old_brush = sys.SelectObject(hdc, no_brush);
    defer _ = sys.SelectObject(hdc, old_brush);

    const l = rect.left;
    const t = rect.top;
    switch (badge) {
        .ring => |progress| {
            // GDI centers a pen on the outline, so inset by half a stroke
            // to keep the ring inside the badge.
            const half = @divTrunc(stroke, 2);
            const ring: RECT = .{
                .left = l + half,
                .top = t + half,
                .right = rect.right - half,
                .bottom = rect.bottom - half,
            };
            // Without a percentage the whole ring is bright, as at 100%.
            const percent = progress orelse 100;
            if (percent < 100) {
                const track = if (high_contrast)
                    sys.CreatePen(c.PS_SOLID, 1, color) orelse return
                else
                    sys.CreatePen(c.PS_SOLID, stroke, blendColorRGB(bg, color, 0.35)) orelse return;
                defer _ = sys.DeleteObject(track);
                _ = sys.SelectObject(hdc, track);
                _ = sys.Ellipse(hdc, ring.left, ring.top, ring.right, ring.bottom);
                _ = sys.SelectObject(hdc, pen);
                if (percent == 0) return;
                const radials = progressArcRadials(ring, percent);
                _ = sys.Arc(
                    hdc,
                    ring.left,
                    ring.top,
                    ring.right,
                    ring.bottom,
                    radials.start.x,
                    radials.start.y,
                    radials.end.x,
                    radials.end.y,
                );
                return;
            }
            _ = sys.Ellipse(hdc, ring.left, ring.top, ring.right, ring.bottom);
        },
        .disc => {
            _ = sys.SelectObject(hdc, no_pen);
            _ = sys.SelectObject(hdc, brush);
            // Without a pen GDI leaves the right and bottom edges out.
            _ = sys.Ellipse(hdc, l, t, rect.right + 1, rect.bottom + 1);
        },
        .check => {
            const s: f32 = @floatFromInt(size);
            line(hdc, l + px(s, 0.12), t + px(s, 0.52), l + px(s, 0.40), t + px(s, 0.80));
            line(hdc, l + px(s, 0.40), t + px(s, 0.80), l + px(s, 0.90), t + px(s, 0.22));
        },
        .cross => {
            const near = px(@floatFromInt(size), 0.18);
            const far = size - near;
            line(hdc, l + near, t + near, l + far, t + far);
            line(hdc, l + far, t + near, l + near, t + far);
        },
    }
}

fn px(size: f32, fraction: f32) i32 {
    return @intFromFloat(@round(size * fraction));
}

fn line(hdc: HDC, x1: i32, y1: i32, x2: i32, y2: i32) void {
    _ = sys.MoveToEx(hdc, x1, y1, null);
    _ = sys.LineTo(hdc, x2, y2);
}

const ArcRadials = struct {
    start: sys.POINT,
    end: sys.POINT,
};

/// The radial end points `Arc` takes for an arc that starts at the top of
/// `rect` and sweeps `percent` of the circle clockwise. GDI draws arcs
/// counterclockwise from the first point to the second, so the arc starts
/// where the clockwise sweep ends and ends at the top.
///
/// `Arc` draws the whole ellipse when the two points are equal, so the
/// points lie far enough out that 1% never rounds to the top.
fn progressArcRadials(rect: RECT, percent: u8) ArcRadials {
    const cx: f32 = @as(f32, @floatFromInt(rect.left + rect.right)) / 2;
    const cy: f32 = @as(f32, @floatFromInt(rect.top + rect.bottom)) / 2;
    const r: f32 = @floatFromInt(4 * (rect.right - rect.left));
    const sweep = std.math.tau * @as(f32, @floatFromInt(percent)) / 100;
    const angle = std.math.pi / 2.0 - sweep;
    return .{
        .start = .{
            .x = @intFromFloat(@round(cx + r * @cos(angle))),
            .y = @intFromFloat(@round(cy - r * @sin(angle))),
        },
        .end = .{ .x = @intFromFloat(@round(cx)), .y = @intFromFloat(@round(cy - r)) },
    };
}

pub fn paintRectVisible(hdc: HDC, paint_rect: RECT, rect: RECT) bool {
    if (rect.right <= rect.left or rect.bottom <= rect.top) return false;
    if (!rectIntersects(paint_rect, rect)) return false;
    return sys.RectVisible(hdc, &rect) != 0;
}

fn rectIntersects(a: RECT, b: RECT) bool {
    return a.left < b.right and
        a.right > b.left and
        a.top < b.bottom and
        a.bottom > b.top;
}

fn utf16GdiTextLen(text: [:0]const u16) i32 {
    const max_len: usize = @intCast(std.math.maxInt(i32));
    return @intCast(@min(text.len, max_len));
}

/// An icon font of `face` with a `height_px` device-pixel em.
pub fn createIconFontForFace(face: [*:0]const u16, height_px: i32) ?*anyopaque {
    var lf: sys.LOGFONTW = .{};
    lf.lfHeight = -height_px;
    lf.lfWeight = c.FW_NORMAL;
    lf.lfQuality = c.CLEARTYPE_QUALITY;
    const name = std.mem.span(face);
    const copy_len = @min(name.len, c.LF_FACESIZE - 1);
    @memcpy(lf.lfFaceName[0..copy_len], name[0..copy_len]);
    return sys.CreateFontIndirectW(&lf);
}

test "win32 rectIntersects only trips on positive overlap" {
    const testing = std.testing;

    try testing.expect(rectIntersects(
        .{ .left = 0, .top = 0, .right = 10, .bottom = 10 },
        .{ .left = 5, .top = 5, .right = 15, .bottom = 15 },
    ));
    try testing.expect(!rectIntersects(
        .{ .left = 0, .top = 0, .right = 10, .bottom = 10 },
        .{ .left = 10, .top = 0, .right = 20, .bottom = 10 },
    ));
    try testing.expect(!rectIntersects(
        .{ .left = 0, .top = 0, .right = 10, .bottom = 10 },
        .{ .left = 0, .top = 10, .right = 10, .bottom = 20 },
    ));
}

test "progress arc starts at the top and sweeps clockwise" {
    const testing = std.testing;
    const rect: RECT = .{ .left = 0, .top = 0, .right = 20, .bottom = 20 };

    // The arc always ends at the top.
    const quarter = progressArcRadials(rect, 25);
    try testing.expectEqual(@as(i32, 10), quarter.end.x);
    try testing.expectEqual(@as(i32, -70), quarter.end.y);
    // A quarter sweeps to 3 o'clock.
    try testing.expectEqual(@as(i32, 90), quarter.start.x);
    try testing.expectEqual(@as(i32, 10), quarter.start.y);
    // Half sweeps to 6 o'clock, three quarters to 9 o'clock.
    const half = progressArcRadials(rect, 50);
    try testing.expectEqual(@as(i32, 10), half.start.x);
    try testing.expectEqual(@as(i32, 90), half.start.y);
    const three_quarters = progressArcRadials(rect, 75);
    try testing.expectEqual(@as(i32, -70), three_quarters.start.x);
    try testing.expectEqual(@as(i32, 10), three_quarters.start.y);

    // Equal points draw the whole ring. A 13 pixel ring (144 DPI) puts the
    // center on a half pixel, where 1% is closest to the top.
    const one = progressArcRadials(.{ .left = 100, .top = 20, .right = 113, .bottom = 33 }, 1);
    try testing.expect(one.start.x != one.end.x or one.start.y != one.end.y);
}

test "win32 GDI text length accepts empty sentinel slices" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    const empty = try std.unicode.utf8ToUtf16LeAllocZ(alloc, "");
    defer alloc.free(empty);
    try std.testing.expectEqual(@as(i32, 0), utf16GdiTextLen(empty));

    const confirm = try std.unicode.utf8ToUtf16LeAllocZ(alloc, "Confirm");
    defer alloc.free(confirm);
    try std.testing.expectEqual(@as(i32, 7), utf16GdiTextLen(confirm));
}
