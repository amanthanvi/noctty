pub const lut = @import("lut.zig");

const grapheme = @import("grapheme.zig");
pub const table = @import("props_table.zig").table;
pub const Properties = @import("props.zig").Properties;
pub const GraphemeWidthEffect = grapheme.GraphemeWidthEffect;
pub const GraphemeWidth = grapheme.GraphemeWidth;
pub const graphemeBreak = grapheme.graphemeBreak;
pub const graphemeWidth = grapheme.graphemeWidth;
pub const graphemeWidthEffect = grapheme.graphemeWidthEffect;

/// Returns the terminal display width of a codepoint in terminal
/// grid cells: 0, 1, or 2.
///
/// This is the same width table the terminal uses when laying out
/// printed text: 0 for zero-width codepoints (controls, combining
/// marks, default-ignorables, surrogates), 2 for wide codepoints
/// (East Asian Wide/Fullwidth, regional indicators, clamped at 2),
/// and 1 otherwise.
///
/// This operates on a single codepoint and cannot account for
/// grapheme-cluster-level width rules (VS16, combining sequences);
/// callers needing cluster-accurate widths should use graphemeWidth().
/// Summing per-codepoint widths is only correct when mode 2027 is
/// disabled.
pub fn codepointWidth(cp: u21) u2 {
    return table.get(cp).width;
}

test "codepointWidth" {
    const testing = @import("std").testing;

    // Narrow (width 1)
    try testing.expectEqual(1, codepointWidth('a'));
    try testing.expectEqual(1, codepointWidth(' '));
    try testing.expectEqual(1, codepointWidth(0x10FFFF)); // max codepoint

    // C0/C1 control characters (width 0)
    try testing.expectEqual(0, codepointWidth(0x00)); // NUL
    try testing.expectEqual(0, codepointWidth(0x07)); // BEL
    try testing.expectEqual(0, codepointWidth(0x1B)); // ESC
    try testing.expectEqual(0, codepointWidth(0x7F)); // DEL
    try testing.expectEqual(0, codepointWidth(0x80)); // C1 PAD

    // Zero-width codepoints
    try testing.expectEqual(0, codepointWidth(0x0301)); // combining acute
    try testing.expectEqual(0, codepointWidth(0x200B)); // zero width space
    try testing.expectEqual(0, codepointWidth(0x200D)); // ZWJ
    try testing.expectEqual(0, codepointWidth(0xFE0F)); // VS16
    try testing.expectEqual(0, codepointWidth(0xD800)); // surrogate

    // Wide (width 2)
    try testing.expectEqual(2, codepointWidth(0x4E00)); // CJK ideograph
    try testing.expectEqual(2, codepointWidth(0xFF21)); // fullwidth A
    try testing.expectEqual(2, codepointWidth(0xAC00)); // Hangul syllable
    try testing.expectEqual(2, codepointWidth(0x1F600)); // emoji
    try testing.expectEqual(2, codepointWidth(0x1F1E6)); // regional indicator
    try testing.expectEqual(2, codepointWidth(0x2E3B)); // three-em dash (clamped)
}

/// A row of the bundled ConPTY width table: the code points `first` to
/// `last`, each measured at `width`.
const ConptyWidthRow = struct {
    first: u21,
    last: u21,
    width: u2,
    unicode18: bool,

    /// The row a line holds, or null for a blank line or a comment. A row that
    /// is not `<hex>[-<hex>]\t<width>\t<kind>` is an error.
    fn parse(raw: []const u8) !?ConptyWidthRow {
        const std = @import("std");
        // .gitattributes keeps the table LF; a CR from another checkout is no row's.
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0 or line[0] == '#') return null;
        var cols = std.mem.splitScalar(u8, line, '\t');
        var ends = std.mem.splitScalar(u8, cols.next() orelse return error.BadRow, '-');
        const first = try std.fmt.parseInt(u21, ends.next() orelse return error.BadRow, 16);
        const last = if (ends.next()) |end| try std.fmt.parseInt(u21, end, 16) else first;
        if (last < first or ends.next() != null) return error.BadRow;
        const width = try std.fmt.parseInt(u2, cols.next() orelse return error.BadRow, 10);
        const kind = cols.next() orelse return error.BadRow;
        if (cols.next() != null) return error.BadRow;
        const unicode18 = std.mem.eql(u8, kind, "unicode18");
        if (!unicode18 and !std.mem.eql(u8, kind, "control")) return error.BadRow;
        return .{ .first = first, .last = last, .width = width, .unicode18 = unicode18 };
    }
};

/// The code points of the bundled ConPTY width table
/// (`testdata/conpty_width.tsv`, written by
/// `test/windows/hidden-win11-conpty-width.ps1`) whose width is not
/// `widthOf`'s, each printed. Counts the `unicode18` code points into
/// `unicode18_count`.
fn conptyWidthMismatches(tsv: []const u8, widthOf: *const fn (u21) u2, unicode18_count: *usize) !usize {
    const std = @import("std");
    var mismatches: usize = 0;
    var lines = std.mem.splitScalar(u8, tsv, '\n');
    while (lines.next()) |line| {
        const row = try ConptyWidthRow.parse(line) orelse continue;
        for (row.first..@as(usize, row.last) + 1) |i| {
            const cp: u21 = @intCast(i);
            if (row.unicode18) unicode18_count.* += 1;
            const have = widthOf(cp);
            if (have != row.width) {
                std.debug.print("U+{X:0>4}: the bundled ConPTY gives {d}, noctty {d}\n", .{ cp, row.width, have });
                mismatches += 1;
            }
        }
    }
    return mismatches;
}

test "unicode: widths match the bundled ConPTY's measured widths" {
    // PLAN.md 7.7, the Unicode 18 width rule. A code point noctty gives
    // another width than the bundled ConPTY moves noctty's cursor to another
    // column than ConPTY's, and ConPTY draws from its own buffer. The table
    // is the probe's measurement of the pinned OpenConsole; its 990 unicode18
    // code points are pinned in src/build/uucode_config.zig (conpty_width_pins).
    const std = @import("std");
    const testing = std.testing;
    const uucode = @import("uucode");
    const tsv = @embedFile("testdata/conpty_width.tsv");

    var unicode18: usize = 0;
    try testing.expectEqual(@as(usize, 0), try conptyWidthMismatches(tsv, &codepointWidth, &unicode18));
    try testing.expectEqual(@as(usize, 990), unicode18);

    // Each unicode18 code point is a pin against Unicode 18, which makes it Wide.
    var pinned: usize = 0;
    var lines = std.mem.splitScalar(u8, tsv, '\n');
    while (lines.next()) |line| {
        const row = try ConptyWidthRow.parse(line) orelse continue;
        if (!row.unicode18) continue;
        for (row.first..@as(usize, row.last) + 1) |i| {
            const cp: u21 = @intCast(i);
            try testing.expectEqual(uucode.types.EastAsianWidth.wide, uucode.get(.east_asian_width, cp));
            pinned += 1;
        }
    }
    try testing.expectEqual(@as(usize, 990), pinned);
}

test "unicode: the ConPTY width check reports a planted disagreement" {
    // The negative control of the test above: U+4E00 planted at width 1,
    // which noctty gives 2, and a range of two at width 2, which it gives 1.
    const testing = @import("std").testing;
    var unicode18: usize = 0;
    const planted = "# planted\n0041\t1\tcontrol\n4E00\t1\tcontrol\n1F6D9\t1\tunicode18\n1FAF9-1FAFA\t2\tunicode18\n";
    try testing.expectEqual(@as(usize, 3), try conptyWidthMismatches(planted, &codepointWidth, &unicode18));
    try testing.expectEqual(@as(usize, 3), unicode18);
    try testing.expectError(error.BadRow, conptyWidthMismatches("0041\t1\n", &codepointWidth, &unicode18));
    try testing.expectError(error.BadRow, conptyWidthMismatches("0042-0041\t1\tcontrol\n", &codepointWidth, &unicode18));
}

test {
    @import("std").testing.refAllDecls(@This());
}
