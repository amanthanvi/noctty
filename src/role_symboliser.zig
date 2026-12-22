//! The GUI job only needs the symboliser. Zig's test runner supplies
//! std.testing.io and std.testing.environ without building ghostty-test.
test "symbolise thread-role dumps" {
    @import("sync/symbolise.zig").runFromEnvironment();
}
