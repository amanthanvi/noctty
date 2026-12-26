const std = @import("std");
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const formatterpkg = @import("formatter.zig");
const LineIterator = @import("../cli/args.zig").LineIterator;
const redact = @import("../os/redact.zig");

/// A command to execute (argv0 and args).
///
/// A command is specified as a simple string such as "nvim a b c".
/// By default, we expect the downstream to do some sort of shell expansion
/// on this string.
///
/// If a command is already expanded and the user does NOT want to do
/// shell expansion (because this usually requires a round trip into
/// /bin/sh or equivalent), specify a `direct:`-prefix. e.g.
/// `direct:nvim a b c`.
///
/// The whitespace before or around the prefix is ignored. For example,
/// `  direct:nvim a b c` and `direct: nvim a b c` are equivalent.
///
/// If the command is not absolute, it'll be looked up via the PATH.
/// For the shell-expansion case, we let the shell do this. For the
/// direct case, we do this directly.
pub const Command = union(enum) {
    const Self = @This();

    /// Execute a command directly, e.g. via `exec`. The format here
    /// is already structured to be ready to passed directly to `exec`
    /// with index zero being the command to execute.
    ///
    /// Index zero is not guaranteed to be an absolute path, and may require
    /// PATH lookup. It is up to the downstream to do this, usually via
    /// delegation to something like `execvp`.
    direct: []const [:0]const u8,

    /// Execute a command via shell expansion. This provides the command
    /// as a single string that is expected to be expanded in some way
    /// (up to the downstream). Usually `/bin/sh -c`.
    shell: [:0]const u8,

    pub fn parseCLI(
        self: *Self,
        alloc: Allocator,
        input_: ?[]const u8,
    ) !void {
        const Tag = std.meta.Tag(Self);

        // Input is required. Whitespace on the edges isn't needed.
        // Commands must be non-empty.
        const input = input_ orelse return error.ValueRequired;
        const trimmed = std.mem.trim(u8, input, " ");
        if (trimmed.len == 0) return error.ValueRequired;

        // If we have a `:` then we MIGHT have a prefix to specify what
        // tag we should use.
        const tag: Tag, const str: []const u8 = tag: {
            if (std.mem.indexOfScalar(u8, trimmed, ':')) |idx| {
                const prefix = trimmed[0..idx];
                if (std.meta.stringToEnum(Tag, prefix)) |prefix_tag| {
                    break :tag .{ prefix_tag, trimmed[idx + 1 ..] };
                }
            }

            break :tag .{ .shell, trimmed };
        };

        if (str.len == 0) return error.ValueRequired;

        switch (tag) {
            .shell => {
                // We have a shell command, so we can just dupe it.
                const copy = try alloc.dupeSentinel(u8, std.mem.trim(u8, str, " "), 0);
                self.* = .{ .shell = copy };
            },

            .direct => {
                // We're not shell expanding, but we still accept simple
                // quoting so direct commands can round-trip through config
                // files and GUI edit controls without losing argv boundaries.
                var builder: std.ArrayListUnmanaged([:0]const u8) = .empty;
                var args = try std.process.Args.IteratorGeneral(.{}).init(
                    alloc,
                    std.mem.trim(u8, str, " "),
                );
                defer args.deinit();
                while (args.next()) |arg| {
                    const copy = try alloc.dupeSentinel(u8, arg, 0);
                    try builder.append(alloc, copy);
                }
                if (builder.items.len == 0) return error.ValueRequired;

                self.* = .{ .direct = try builder.toOwnedSlice(alloc) };
            },
        }
    }

    /// Creates a command as a single string, joining arguments as
    /// necessary with spaces. Its not guaranteed that this is a valid
    /// command; it is only meant to be human readable.
    pub fn string(
        self: *const Self,
        alloc: Allocator,
    ) Allocator.Error![:0]const u8 {
        return switch (self.*) {
            .shell => |v| try alloc.dupeSentinel(u8, v, 0),
            .direct => |v| try std.mem.joinZ(alloc, " ", v),
        };
    }

    /// Get an iterator over the arguments array. This may allocate
    /// depending on the active tag of the command.
    ///
    /// For direct commands, this is very cheap and just iterates over
    /// the array. There is no allocation.
    ///
    /// For shell commands, this will use Zig's ArgIteratorGeneral as
    /// a best effort shell string parser. This is not guaranteed to be
    /// 100% accurate, but it works for common cases. This requires allocation.
    pub fn argIterator(
        self: *const Self,
        alloc: Allocator,
    ) Allocator.Error!ArgIterator {
        return switch (self.*) {
            .direct => |v| .{ .direct = .{ .args = v } },
            .shell => |v| .{ .shell = try .init(alloc, v) },
        };
    }

    /// Iterates over each argument in the command.
    pub const ArgIterator = union(enum) {
        shell: std.process.Args.IteratorGeneral(.{}),
        direct: struct {
            i: usize = 0,
            args: []const [:0]const u8,
        },

        /// Return the next argument. This may or may not be a copy
        /// depending on the active tag. If you want to ensure that every
        /// argument is a copy, use the `clone` method first.
        pub fn next(self: *ArgIterator) ?[:0]const u8 {
            return switch (self.*) {
                .shell => |*v| v.next(),
                .direct => |*v| {
                    if (v.i >= v.args.len) return null;
                    defer v.i += 1;
                    return v.args[v.i];
                },
            };
        }

        pub fn deinit(self: *ArgIterator) void {
            switch (self.*) {
                .shell => |*v| v.deinit(),
                .direct => {},
            }
        }
    };

    pub fn clone(
        self: *const Self,
        alloc: Allocator,
    ) Allocator.Error!Self {
        return switch (self.*) {
            .shell => |v| .{ .shell = try alloc.dupeSentinel(u8, v, 0) },
            .direct => |v| direct: {
                const copy = try alloc.alloc([:0]const u8, v.len);
                var copied: usize = 0;
                errdefer {
                    for (copy[0..copied]) |arg| alloc.free(arg);
                    alloc.free(copy);
                }
                for (v, 0..) |arg, i| {
                    copy[i] = try alloc.dupeSentinel(u8, arg, 0);
                    copied += 1;
                }
                break :direct .{ .direct = copy };
            },
        };
    }

    pub fn deinit(self: *const Self, alloc: Allocator) void {
        switch (self.*) {
            .shell => |v| alloc.free(v),
            .direct => |l| {
                for (l) |v| alloc.free(v);
                alloc.free(l);
            },
        }
    }

    /// What a log line may say about this command: its kind and how many
    /// arguments and bytes it has, never the text (`os/redact.zig`). Use it
    /// with `{f}` wherever a log would print the command.
    pub fn redacted(self: Self) Redacted {
        return .{ .command = self };
    }

    pub const Redacted = struct {
        command: Self,

        pub fn format(self: Redacted, writer: *std.Io.Writer) std.Io.Writer.Error!void {
            switch (self.command) {
                .shell => |v| try writer.print("shell {f}", .{redact.bytes(v)}),
                .direct => |v| try writer.print("direct {f}", .{redact.argv(v)}),
            }
        }
    };

    pub fn formatEntry(self: Self, formatter: formatterpkg.EntryFormatter) !void {
        switch (self) {
            // The config reader takes one pair of quotes off a value that
            // starts and ends with one, so such a command gets another. A
            // line the pair makes too long for the reader drops its optional
            // spaces, as in `EditorCommand.formatEntry`.
            .shell => |v| if (v.len >= 2 and v[0] == '"' and v[v.len - 1] == '"') {
                const spaced = formatter.name.len + " = ".len + 2 + v.len <= LineIterator.max_line_len;
                try formatter.writer.print("{s}{s}\"{s}\"\n", .{ formatter.name, if (spaced) " = " else "=", v });
            } else try formatter.formatEntry([]const u8, v),

            .direct => |v| {
                var buf: [4096]u8 = undefined;
                var writer: std.Io.Writer = .fixed(&buf);
                writer.writeAll("direct:") catch return error.OutOfMemory;
                for (v, 0..) |arg, i| {
                    if (i != 0) writer.writeByte(' ') catch return error.OutOfMemory;
                    writeDirectArg(&writer, arg) catch return error.OutOfMemory;
                }

                const written = writer.buffered();
                try formatter.formatEntry(
                    []const u8,
                    written,
                );
            },
        }
    }

    pub fn writeDirectArg(writer: *std.Io.Writer, arg: []const u8) !void {
        if (!directArgNeedsQuotes(arg)) return writer.writeAll(arg);

        try writer.writeByte('"');
        var backslashes: usize = 0;
        for (arg) |ch| switch (ch) {
            '\\' => backslashes += 1,
            '"' => {
                try writeRepeatedByte(writer, '\\', backslashes * 2 + 1);
                backslashes = 0;
                try writer.writeByte('"');
            },
            else => {
                try writeRepeatedByte(writer, '\\', backslashes);
                backslashes = 0;
                try writer.writeByte(ch);
            },
        };
        try writeRepeatedByte(writer, '\\', backslashes * 2);
        try writer.writeByte('"');
    }

    fn directArgNeedsQuotes(arg: []const u8) bool {
        if (arg.len == 0) return true;
        for (arg) |ch| switch (ch) {
            ' ', '\t', '\r', '\n', '\\', '"' => return true,
            else => {},
        };
        return false;
    }

    fn writeRepeatedByte(writer: *std.Io.Writer, byte: u8, count: usize) !void {
        var i: usize = 0;
        while (i < count) : (i += 1) try writer.writeByte(byte);
    }

    test "Command: parseCLI errors" {
        const testing = std.testing;
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var v: Self = undefined;
        try testing.expectError(error.ValueRequired, v.parseCLI(alloc, null));
        try testing.expectError(error.ValueRequired, v.parseCLI(alloc, ""));
        try testing.expectError(error.ValueRequired, v.parseCLI(alloc, " "));
        try testing.expectError(error.ValueRequired, v.parseCLI(alloc, "direct:"));
        try testing.expectError(error.ValueRequired, v.parseCLI(alloc, "direct:   "));
        try testing.expectError(error.ValueRequired, v.parseCLI(alloc, "shell:"));
        try testing.expectError(error.ValueRequired, v.parseCLI(alloc, "shell:   "));
    }

    test "Command: parseCLI shell expanded" {
        const testing = std.testing;
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var v: Self = undefined;
        try v.parseCLI(alloc, "echo hello");
        try testing.expect(v == .shell);
        try testing.expectEqualStrings(v.shell, "echo hello");

        // Spaces are stripped
        try v.parseCLI(alloc, " echo hello ");
        try testing.expect(v == .shell);
        try testing.expectEqualStrings(v.shell, "echo hello");
    }

    test "Command: parseCLI direct" {
        const testing = std.testing;
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var v: Self = undefined;
        try v.parseCLI(alloc, "direct:echo hello");
        try testing.expect(v == .direct);
        try testing.expectEqual(v.direct.len, 2);
        try testing.expectEqualStrings(v.direct[0], "echo");
        try testing.expectEqualStrings(v.direct[1], "hello");

        // Spaces around the prefix
        try v.parseCLI(alloc, " direct:  echo hello");
        try testing.expect(v == .direct);
        try testing.expectEqual(v.direct.len, 2);
        try testing.expectEqualStrings(v.direct[0], "echo");
        try testing.expectEqualStrings(v.direct[1], "hello");
    }

    test "Command: parseCLI direct quoted args" {
        const testing = std.testing;
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var v: Self = undefined;
        try v.parseCLI(alloc, "direct:cmd.exe /c \"echo hello\" \"C:\\Program Files\\noctty\"");
        try testing.expect(v == .direct);
        try testing.expectEqual(@as(usize, 4), v.direct.len);
        try testing.expectEqualStrings("cmd.exe", v.direct[0]);
        try testing.expectEqualStrings("/c", v.direct[1]);
        try testing.expectEqualStrings("echo hello", v.direct[2]);
        try testing.expectEqualStrings("C:\\Program Files\\noctty", v.direct[3]);
    }

    test "Command: writeDirectArg round-trips direct args" {
        const testing = std.testing;
        var buf: [256]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);

        try writer.writeAll("direct:");
        try writeDirectArg(&writer, "cmd.exe");
        try writer.writeByte(' ');
        try writeDirectArg(&writer, "echo hello");
        try writer.writeByte(' ');
        try writeDirectArg(&writer, "C:\\Program Files\\noctty");

        try testing.expectEqualStrings(
            "direct:cmd.exe \"echo hello\" \"C:\\Program Files\\noctty\"",
            writer.buffered(),
        );

        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var v: Self = undefined;
        try v.parseCLI(arena.allocator(), writer.buffered());
        try testing.expect(v == .direct);
        try testing.expectEqualStrings("echo hello", v.direct[1]);
        try testing.expectEqualStrings("C:\\Program Files\\noctty", v.direct[2]);
    }

    test "Command: parseCLI unknown prefix falls back to shell" {
        const testing = std.testing;
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var v: Self = undefined;
        try v.parseCLI(alloc, "custom:echo hello");
        try testing.expect(v == .shell);
        try testing.expectEqualStrings(v.shell, "custom:echo hello");
    }

    test "Command: argIterator shell" {
        const testing = std.testing;
        const alloc = testing.allocator;

        var v: Self = .{ .shell = "echo hello world" };
        var it = try v.argIterator(alloc);
        defer it.deinit();

        try testing.expectEqualStrings(it.next().?, "echo");
        try testing.expectEqualStrings(it.next().?, "hello");
        try testing.expectEqualStrings(it.next().?, "world");
        try testing.expect(it.next() == null);
    }

    test "Command: argIterator direct" {
        const testing = std.testing;
        const alloc = testing.allocator;

        var v: Self = .{ .direct = &.{ "echo", "hello world" } };
        var it = try v.argIterator(alloc);
        defer it.deinit();

        try testing.expectEqualStrings(it.next().?, "echo");
        try testing.expectEqualStrings(it.next().?, "hello world");
        try testing.expect(it.next() == null);
    }

    test "Command: string shell" {
        const testing = std.testing;
        const alloc = testing.allocator;

        var v: Self = .{ .shell = "echo hello world" };
        const str = try v.string(alloc);
        defer alloc.free(str);
        try testing.expectEqualStrings(str, "echo hello world");
    }

    test "Command: string direct" {
        const testing = std.testing;
        const alloc = testing.allocator;

        var v: Self = .{ .direct = &.{ "echo", "hello world" } };
        const str = try v.string(alloc);
        defer alloc.free(str);
        try testing.expectEqualStrings(str, "echo hello world");
    }

    test "Command: formatConfig shell" {
        const testing = std.testing;
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var buf: std.Io.Writer.Allocating = .init(alloc);
        defer buf.deinit();

        var v: Self = undefined;
        try v.parseCLI(alloc, "echo hello");
        try v.formatEntry(formatterpkg.entryFormatter("a", &buf.writer));
        try std.testing.expectEqualSlices(u8, "a = echo hello\n", buf.written());

        // A line that starts and ends with a quote reads back whole.
        const quoted = "\"C:\\Program Files\\PowerShell\\7\\pwsh.exe\" -NoExit -File \"C:\\my scripts\\init.ps1\"";
        try v.parseCLI(alloc, quoted);
        buf.clearRetainingCapacity();
        try v.formatEntry(formatterpkg.entryFormatter("a", &buf.writer));
        var reader: std.Io.Reader = .fixed(buf.written());
        var lines: LineIterator = .init(&reader);
        try testing.expectEqualStrings("--a=" ++ quoted, lines.next().?);
    }

    test "Command: formatConfig direct" {
        const testing = std.testing;
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var buf: std.Io.Writer.Allocating = .init(alloc);
        defer buf.deinit();

        var v: Self = undefined;
        try v.parseCLI(alloc, "direct: echo hello");
        try v.formatEntry(formatterpkg.entryFormatter("a", &buf.writer));
        try std.testing.expectEqualSlices(u8, "a = direct:echo hello\n", buf.written());
    }

    test "Command: redacted says the kind and the size, not the text" {
        const testing = std.testing;
        var buf: [128]u8 = undefined;

        const direct: Self = .{ .direct = &.{ "tool.exe", "--token=hunter2" } };
        try testing.expectEqualStrings("direct <2 args, 23 bytes>", try std.fmt.bufPrint(&buf, "{f}", .{direct.redacted()}));

        const shell: Self = .{ .shell = "tool.exe --token=hunter2" };
        const text = try std.fmt.bufPrint(&buf, "{f}", .{shell.redacted()});
        try testing.expectEqualStrings("shell <24 bytes>", text);
        try testing.expect(std.mem.indexOf(u8, text, "hunter") == null);
    }
};

test {
    _ = Command;
}
