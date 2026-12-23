//! Pane-relative geometry and bounded display text for the Win32 hover banner.
const std = @import("std");

pub const Side = enum { left, right };

const Rect = @import("win32_geometry.zig").Rect;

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

pub const Fit = struct { side: Side, width: i32 };

/// Left, unless the pointer is inside the banner's left-hand footprint.
/// That is the macOS flip: the banner moves to the right only while the
/// pointer covers where the left banner would be. A banner that would cover
/// the pointer there too gets the room on the pointer's wider side.
pub fn fitToPointer(pane: Rect, size: Size, x: i32, y: i32) Fit {
    for ([_]Side{ .left, .right }) |side| {
        if (!place(pane, size, side).contains(x, y)) return .{ .side = side, .width = size.width };
    }
    const left = x - pane.left;
    const right = pane.right - x - 1;
    return if (left > right) .{ .side = .left, .width = left } else .{ .side = .right, .width = right };
}

/// Upstream's UntrustedURL.isUnsafeCharacter set: controls, and the
/// invisible, bidi and line-separator characters that can disguise part of a
/// link. The preview escapes them, and `App.isSafeLinkText` refuses to open
/// a link that has one.
pub fn isUnsafeDisplayScalar(cp: u21) bool {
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
    try std.testing.expectEqualStrings("", writeDisplayUrl("\xff", &buf));
}

const ellipsis = [_]u16{ '.', '.', '.' };

/// Both ends of the `\u{...}` escape that a cut at `cut` would split, or
/// `cut` twice.
fn escapeAround(text: []const u16, cut: usize) [2]usize {
    const start = std.mem.findScalarLast(u16, text[0..cut], '\\') orelse return .{ cut, cut };
    // The longest one is `\u{FEFF}`.
    const escape = text[start..@min(text.len, start + 8)];
    const end = start + 1 + (std.mem.findScalar(u16, escape, '}') orelse return .{ cut, cut });
    if (end <= cut or !std.mem.startsWith(u16, escape, std.unicode.utf8ToUtf16LeStringLiteral("\\u{"))) return .{ cut, cut };
    return .{ start, end };
}

// Retain both ends without splitting UTF-16 surrogate pairs or escapes.
fn composeMiddle(text: []const u16, keep: usize, out: []u16) []const u16 {
    var left = keep / 2;
    var right = text.len - (keep - left);
    if (left != 0 and std.unicode.utf16IsHighSurrogate(text[left - 1])) left -= 1;
    if (right < text.len and std.unicode.utf16IsLowSurrogate(text[right])) right += 1;
    left = escapeAround(text, left)[0];
    right = escapeAround(text, right)[1];
    @memcpy(out[0..left], text[0..left]);
    @memcpy(out[left..][0..ellipsis.len], &ellipsis);
    @memcpy(out[left + ellipsis.len ..][0 .. text.len - right], text[right..]);
    return out[0 .. left + ellipsis.len + text.len - right];
}

/// Measure every accepted spelling. Kerning can make the search miss a
/// longer fit, but the measured ellipsis is always a valid fallback.
pub fn middleEllipsis(text: []const u16, max_width: i32, ctx: ?*anyopaque, widthOf: *const fn (?*anyopaque, []const u16) i32, out: []u16) []const u16 {
    if (text.len <= out.len and widthOf(ctx, text) <= max_width) {
        @memcpy(out[0..text.len], text);
        return out[0..text.len];
    }
    if (out.len < ellipsis.len or widthOf(ctx, &ellipsis) > max_width) return out[0..0];
    var low: usize = 0;
    var high = @min(text.len, out.len - ellipsis.len);
    while (low < high) {
        const keep = low + (high - low + 1) / 2;
        if (widthOf(ctx, composeMiddle(text, keep, out)) <= max_width) {
            low = keep;
        } else high = keep - 1;
    }
    return composeMiddle(text, low, out);
}

fn unitWidth(_: ?*anyopaque, text: []const u16) i32 {
    return @intCast(text.len);
}

test "link preview flips within its pane and clamps the banner" {
    const pane = Rect{ .left = 10, .top = 40, .right = 400, .bottom = 300 };
    const size = Size{ .width = 80, .height = 24 };
    const left = place(pane, size, .left);
    try std.testing.expectEqual(Rect{ .left = 10, .top = 276, .right = 90, .bottom = 300 }, left);
    try std.testing.expectEqual(Fit{ .side = .right, .width = 80 }, fitToPointer(pane, size, 10, 276));
    try std.testing.expectEqual(Fit{ .side = .left, .width = 80 }, fitToPointer(pane, size, 90, 276));
    // Wide enough to cover the pointer on both sides.
    for ([_]i32{ 100, 300 }, [_]Rect{
        .{ .left = 101, .top = 276, .right = 400, .bottom = 300 },
        .{ .left = 10, .top = 276, .right = 300, .bottom = 300 },
    }) |x, beside| {
        const fit = fitToPointer(pane, .{ .width = 380, .height = 24 }, x, 290);
        try std.testing.expectEqual(beside, place(pane, .{ .width = fit.width, .height = 24 }, fit.side));
    }
    try std.testing.expectEqual(@as(i32, 320), place(pane, size, .right).left);
    try std.testing.expectEqual(pane, place(pane, .{ .width = 500, .height = 300 }, .right));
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

test "link preview fits both ends and leaves short URLs intact" {
    const text = std.unicode.utf8ToUtf16LeStringLiteral("abcdefghijklmnopqrstuvwxyz");
    var out: [32]u16 = undefined;
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("abc...wxyz"), middleEllipsis(text, 10, null, unitWidth, &out));
    try std.testing.expectEqualSlices(u16, text, middleEllipsis(text, 30, null, unitWidth, &out));
}

test "link preview middle ellipsis does not split an escape" {
    const lit = std.unicode.utf8ToUtf16LeStringLiteral;
    var out: [32]u16 = undefined;
    // The first cuts the escape from the left end, the second from the right.
    try std.testing.expectEqualSlices(u16, lit("a...hijklmnop"), middleEllipsis(lit("a\\u{202E}bcdefghijklmnop"), 13, null, unitWidth, &out));
    try std.testing.expectEqualSlices(u16, lit("abcdefgh.../b"), middleEllipsis(lit("abcdefghi\\u{202E}/b"), 13, null, unitWidth, &out));
}

test "link preview middle ellipsis does not split a surrogate pair" {
    // 'a', U+1F600, then six letters. A width of 6 has to drop the pair
    // or keep it whole; either way no half of the pair is left behind.
    const text = [_]u16{ 'a', 0xD83D, 0xDE00, 'b', 'c', 'd', 'e', 'f' };
    var out: [16]u16 = undefined;
    const fitted = middleEllipsis(&text, 6, null, unitWidth, &out);
    try std.testing.expect(fitted.len <= 6);
    var utf8: [48]u8 = undefined;
    _ = try std.unicode.utf16LeToUtf8(&utf8, fitted);
}
