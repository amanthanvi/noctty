const std = @import("std");
const Allocator = std.mem.Allocator;
const args = @import("args.zig");
const actionpkg = @import("action.zig");
const Config = @import("../config.zig").Config;
const diagnostics = @import("diagnostics.zig");
const global = @import("../global.zig");

pub const Options = struct {
    /// The path of the config file to validate. If this isn't specified,
    /// then the default config file paths will be validated.
    @"config-file": ?[:0]const u8 = null,

    pub fn deinit(self: Options) void {
        _ = self;
    }

    /// Enables "-h" and "--help" to work.
    pub fn help(self: Options) !void {
        _ = self;
        return actionpkg.help_error;
    }
};

/// The `validate-config` command is used to validate a noctty config file.
///
/// When executed without any arguments, this will load the config from the default
/// location.
///
/// A `theme` with a light and a dark value is checked for both, whichever one
/// Windows uses now.
///
/// Flags:
///
///   * `--config-file`: can be passed to validate a specific target config file in
///     a non-default location
pub fn run(alloc: std.mem.Allocator) !u8 {
    var opts: Options = .{};
    defer opts.deinit();

    {
        var iter = try args.argsIterator(alloc, global.args());
        defer iter.deinit();
        try args.parse(Options, alloc, &opts, &iter);
    }

    // Streaming, not positional: stdout may be a pipe or a file opened for
    // append (`>>`). A positional writer starts at offset 0 and `end()`
    // truncates there, which wipes an appended log and, on a Windows pipe,
    // fails with FileTooBig.
    var buffer: [1024]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writerStreaming(global.io(), &buffer);
    const stdout = &stdout_writer.interface;
    const result = runInner(alloc, opts, stdout);
    try stdout.flush();
    return result;
}

fn runInner(
    alloc: std.mem.Allocator,
    opts: Options,
    stdout: *std.Io.Writer,
) !u8 {
    var cfg = if (opts.@"config-file") |config_path|
        try loadConfigFile(alloc, config_path)
    else
        try Config.load(alloc);
    defer cfg.deinit();

    const problems = cfg._diagnostics.items();
    for (problems) |diag| try stdout.print("{f}\n", .{diag});
    var valid = problems.len == 0;

    // A load reads the light theme only. The app switches to the dark one with
    // the scheme Windows reports, so check that reading too. It repeats the
    // problems both share; print only what is new.
    var other = cfg.changeConditionalState(.{ .theme = switch (cfg._conditional_state.theme) {
        .light => .dark,
        .dark => .light,
    } }) catch |err| {
        if (err == error.OutOfMemory) return err;
        try stdout.print("could not check the other half of the light and dark theme: {t}\n", .{err});
        return 1;
    } orelse return if (valid) 0 else 1;
    defer other.deinit();

    for (other._diagnostics.items()) |diag| {
        valid = false;
        if (contains(problems, diag)) continue;
        try stdout.print("{f}\n", .{diag});
    }
    return if (valid) 0 else 1;
}

/// The config `path` gives over the defaults, finalized as `Config.load`
/// finalizes the default files.
fn loadConfigFile(alloc: std.mem.Allocator, path: []const u8) !Config {
    var cfg = try Config.default(alloc);
    errdefer cfg.deinit();
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const abs_path = buf[0..try std.Io.Dir.cwd().realPathFile(global.io(), path, &buf)];
    try cfg.loadFile(alloc, abs_path);
    try cfg.loadRecursiveFiles(alloc);
    try cfg.finalize();
    return cfg;
}

fn contains(list: []const diagnostics.Diagnostic, wanted: diagnostics.Diagnostic) bool {
    for (list) |diag| {
        if (std.mem.eql(u8, diag.key, wanted.key) and
            std.mem.eql(u8, diag.message, wanted.message) and
            sameLocation(diag.location, wanted.location)) return true;
    }
    return false;
}

fn sameLocation(a: diagnostics.Location, b: diagnostics.Location) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .none => true,
        .cli => |index| index == b.cli,
        .file => |file| file.line == b.file.line and std.mem.eql(u8, file.path, b.file.path),
    };
}

/// Runs the command over `config` in a config home of its own that has the
/// themes `good-light` and `good-dark`, and `bad-dark` with an unknown key.
fn testValidate(config: []const u8, use_flag: bool, expected_code: u8, expected: []const []const u8) !void {
    const testing = std.testing;
    const alloc = testing.allocator;
    const file_load = @import("../config/file_load.zig");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(testing.io, ".", alloc);
    defer alloc.free(home);
    file_load.test_config_root = home;
    defer file_load.test_config_root = null;
    try tmp.dir.createDirPath(testing.io, "noctty/themes");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "noctty/themes/good-light", .data = "background = #ffffff\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "noctty/themes/good-dark", .data = "background = #000000\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "noctty/themes/bad-dark", .data = "theme-bogus = 1\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "noctty/config.ghostty", .data = config });
    const path = try std.fs.path.joinZ(alloc, &.{ home, "noctty/config.ghostty" });
    defer alloc.free(path);

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const code = try runInner(alloc, .{ .@"config-file" = if (use_flag) path else null }, &out.writer);
    errdefer std.debug.print("output:\n{s}\n", .{out.written()});
    try testing.expectEqual(expected_code, code);
    try testing.expectEqual(expected.len, std.mem.count(u8, out.written(), "\n"));
    for (expected) |text| try testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), text));
}

test "validate-config reports a broken theme in either half of a light and dark theme" {
    for ([_]bool{ false, true }) |use_flag| {
        try testValidate("theme = light:good-light,dark:good-dark\n", use_flag, 0, &.{});
        try testValidate("theme = light:good-light,dark:gone-dark\n", use_flag, 1, &.{"theme \"gone-dark\" not found"});
        try testValidate("theme = light:gone-light,dark:good-dark\n", use_flag, 1, &.{"theme \"gone-light\" not found"});
        try testValidate("theme = light:good-light,dark:bad-dark\n", use_flag, 1, &.{"theme-bogus: unknown field"});
    }
}

test "validate-config prints each problem once" {
    for ([_]bool{ false, true }) |use_flag| {
        try testValidate("theme = gone\n", use_flag, 1, &.{"theme \"gone\" not found"});
        // The dark reading repeats the unknown key; only its theme is new.
        try testValidate("bogus-key = 1\ntheme = light:gone-light,dark:gone-dark\n", use_flag, 1, &.{
            "config.ghostty:1:bogus-key: unknown field",
            "theme \"gone-light\" not found",
            "theme \"gone-dark\" not found",
        });
    }
}
