//! Which tests one shard of a Zig test executable runs (`--shard=K/N`, read by
//! src/test_runner.zig). Test `i` of a shard is the executable's test
//! `index + i * count`, so the shards of one count partition the tests and
//! neighbouring tests, often one file's slow ones, land in different shards.
//!
//! `anyNamed` is here for the runner's `--filtered`.
//!
//! Its own file because the runner's module is not the tested module: a test
//! block in src/test_runner.zig is never compiled into the executable (a
//! `-Dtest-filter=test_runner` run counted the 72 tests of a filter that matches
//! nothing). build.zig tests this file on its own in the `test` step.
const std = @import("std");

pub const Shard = struct {
    /// Zero-based: `--shard=1/N` is index 0.
    index: u32 = 0,
    count: u32 = 1,

    /// Parses `K/N`, 1 <= K <= N.
    pub fn parse(text: []const u8) ?Shard {
        const slash = std.mem.indexOfScalar(u8, text, '/') orelse return null;
        const k = std.fmt.parseUnsigned(u32, text[0..slash], 10) catch return null;
        const n = std.fmt.parseUnsigned(u32, text[slash + 1 ..], 10) catch return null;
        if (n == 0 or k == 0 or k > n) return null;
        return .{ .index = k - 1, .count = n };
    }

    /// How many of `total` tests this shard runs.
    pub fn len(s: Shard, total: usize) usize {
        if (s.index >= total) return 0;
        return (total - s.index + s.count - 1) / s.count;
    }

    /// The executable's index of the shard's test `i`.
    pub fn testIndex(s: Shard, i: usize) usize {
        return s.index + i * s.count;
    }
};

/// Whether any of `tests`, a filtered executable's whole table, has a name.
/// `-Dtest-filter` drops a `test "name"` it does not match and never an unnamed
/// `test {}`, which the compiler calls `<file>.test_<number>`, so a filter that
/// matches nothing still leaves about 90 tests to pass. Only that ending tells
/// them apart: `.test.` is in the name of every test of a file `test.zig`.
pub fn anyNamed(tests: []const std.builtin.TestFn) bool {
    for (tests) |t| {
        const dot = std.mem.lastIndexOfScalar(u8, t.name, '.') orelse return true;
        const number = std.mem.cutPrefix(u8, t.name[dot + 1 ..], "test_") orelse return true;
        if (std.mem.indexOfNone(u8, number, "0123456789") != null) return true;
    }
    return false;
}

test "an unnamed test block is not a named test" {
    const T = struct {
        fn run() anyerror!void {}
        fn named(name: []const u8) bool {
            return anyNamed(&.{
                .{ .name = "main.test_0", .func = run },
                .{ .name = name, .func = run },
            });
        }
    };
    try std.testing.expect(!T.named("apprt.win32.test_12"));
    try std.testing.expect(!T.named("lib.tinyio.test.test_0"));
    try std.testing.expect(T.named("apprt.win32.test.a name"));
    try std.testing.expect(T.named("lib.tinyio.test.test.test_name"));
    try std.testing.expect(T.named("benchmark.ApcParser.decltest.ApcParser"));
}

test "a shard argument is K/N with 1 <= K <= N" {
    try std.testing.expectEqual(Shard{ .index = 0, .count = 1 }, Shard.parse("1/1").?);
    try std.testing.expectEqual(Shard{ .index = 2, .count = 4 }, Shard.parse("3/4").?);
    try std.testing.expectEqual(Shard{ .index = 3, .count = 4 }, Shard.parse("4/4").?);
    for ([_][]const u8{ "", "1", "/", "0/4", "5/4", "1/0", "-1/4", "1/4/2", "a/4", "1/ 4", " 1/4", "1/4 " }) |bad| {
        try std.testing.expectEqual(@as(?Shard, null), Shard.parse(bad));
    }
}

test "the shards of one count run every test exactly once" {
    // Counts above and below the number of tests, and a suite's size.
    for ([_]usize{ 0, 1, 2, 7, 70, 6771 }) |total| {
        for (1..10) |count| {
            var seen: [6771]u8 = @splat(0);
            var sum: usize = 0;
            for (0..count) |k| {
                const s: Shard = .{ .index = @intCast(k), .count = @intCast(count) };
                const n = s.len(total);
                sum += n;
                for (0..n) |i| seen[s.testIndex(i)] += 1;
            }
            try std.testing.expectEqual(total, sum);
            for (seen[0..total]) |times| try std.testing.expectEqual(@as(u8, 1), times);
        }
    }
}

test "the default shard is every test, in order" {
    const all: Shard = .{};
    try std.testing.expectEqual(@as(usize, 6771), all.len(6771));
    for (0..6771) |i| try std.testing.expectEqual(i, all.testIndex(i));
}
