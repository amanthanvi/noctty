//! This program is used to generate the help strings from the configuration
//! file and CLI actions for Ghostty. These can then be used to generate
//! help, docs, website, etc.

const std = @import("std");
const Action = @import("cli/ghostty_action.zig").Action;

pub fn main(init: std.process.Init) !void {
    var buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buf);
    const writer = &stdout.interface;
    try writer.writeAll(
        \\// THIS FILE IS AUTO GENERATED
        \\
        \\
    );

    const alloc = init.arena.allocator();
    try genConfig(alloc, writer);
    try genActions(alloc, writer);
    try genKeybindActions(alloc, writer);
    try stdout.end();
}

/// Do not generate partial help from a tree after parser recovery.
fn parseSource(alloc: std.mem.Allocator, comptime path: []const u8) !std.zig.Ast {
    var ast = try std.zig.Ast.parse(alloc, @embedFile(path), .{ .mode = .zig });
    errdefer ast.deinit(alloc);
    if (ast.errors.len != 0) {
        const err = ast.errors[0];
        const loc = ast.tokenLocation(0, err.token);
        var buf: [512]u8 = undefined;
        var message = std.Io.Writer.fixed(&buf);
        ast.renderError(err, &message) catch {};
        std.debug.print("src/{s}:{d}:{d}: error: {s}\n", .{
            path, loc.line + 1, loc.column + 1, message.buffered(),
        });
        return error.InvalidHelpSource;
    }
    return ast;
}

fn genConfig(alloc: std.mem.Allocator, writer: *std.Io.Writer) !void {
    var ast = try parseSource(alloc, "config/Config.zig");
    defer ast.deinit(alloc);

    try writer.writeAll(
        \\/// Configuration help
        \\pub const Config = struct {
        \\
        \\
    );

    try genFields(alloc, writer, ast, ast.rootDecls());

    try writer.writeAll("};\n");
}

/// Write the help of every documented field among a container's `members`.
///
/// This reads the syntax tree instead of `@typeInfo`, because every app and
/// test build waits for this program: importing the types makes it depend on
/// most of the app, so an edit almost anywhere compiled it again.
fn genFields(
    alloc: std.mem.Allocator,
    writer: *std.Io.Writer,
    ast: std.zig.Ast,
    members: []const std.zig.Ast.Node.Index,
) !void {
    const tokens = ast.tokens.items(.tag);
    for (members) |member| {
        const field = ast.fullContainerField(member) orelse continue;
        const i = field.ast.main_token;
        if (i == 0 or tokens[i] != .identifier) continue;
        const name = ast.tokenSlice(i);
        // A private field may be quoted: @"_name".
        if (std.mem.startsWith(u8, name, "_") or std.mem.startsWith(u8, name, "@\"_")) continue;
        if (tokens[i - 1] != .doc_comment) continue;

        const comment = try extractDocComments(alloc, ast, i - 1, tokens);
        try writer.writeAll("pub const ");
        try writer.writeAll(name);
        try writer.writeAll(": [:0]const u8 = \n");
        try writer.writeAll(comment);
        try writer.writeAll("\n");
    }
}

fn genActions(alloc: std.mem.Allocator, writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\
        \\/// Actions help
        \\pub const Action = struct {
        \\
        \\
    );

    inline for (@typeInfo(Action).@"enum".field_names) |field| {
        const action_file = comptime action_file: {
            const action = @field(Action, field);
            break :action_file action.file();
        };

        var ast = try parseSource(alloc, action_file);
        defer ast.deinit(alloc);
        const tokens: []std.zig.Token.Tag = ast.tokens.items(.tag);

        for (tokens, 0..) |token, i| {
            // We're looking for a function named "run".
            if (token != .keyword_fn) continue;
            if (!std.mem.eql(u8, ast.tokenSlice(@intCast(i + 1)), "run")) continue;

            // The function must be preceded by a doc comment.
            if (i < 2 or tokens[i - 2] != .doc_comment) {
                std.debug.print(
                    "doc comment must be present on run function of the {s} action!",
                    .{field},
                );
                std.process.exit(1);
            }

            const comment = try extractDocComments(alloc, ast, @intCast(i - 2), tokens);
            try writer.writeAll("pub const @\"");
            try writer.writeAll(field);
            try writer.writeAll("\" = \n");
            try writer.writeAll(comment);
            try writer.writeAll("\n\n");
            break;
        }
    }

    try writer.writeAll("};\n");
}

fn genKeybindActions(alloc: std.mem.Allocator, writer: *std.Io.Writer) !void {
    var ast = try parseSource(alloc, "input/Binding.zig");
    defer ast.deinit(alloc);

    try writer.writeAll(
        \\/// keybind actions help
        \\pub const KeybindAction = struct {
        \\
        \\
    );

    for (ast.rootDecls()) |member| {
        const decl = ast.fullVarDecl(member) orelse continue;
        if (!std.mem.eql(u8, ast.tokenSlice(decl.ast.mut_token + 1), "Action")) continue;
        var buf: [2]std.zig.Ast.Node.Index = undefined;
        const init = decl.ast.init_node.unwrap() orelse return error.MissingKeybindAction;
        const action = ast.fullContainerDecl(&buf, init) orelse return error.MissingKeybindAction;
        try genFields(alloc, writer, ast, action.ast.members);
        break;
    } else return error.MissingKeybindAction;

    try writer.writeAll("};\n");
}

fn extractDocComments(
    alloc: std.mem.Allocator,
    ast: std.zig.Ast,
    index: std.zig.Ast.TokenIndex,
    tokens: []std.zig.Token.Tag,
) ![]const u8 {
    // Find the first index of the doc comments. The doc comments are
    // always stacked on top of each other so we can just go backwards.
    const start_idx: usize = start_idx: for (0..index) |i| {
        const reverse_i = index - i - 1;
        const token = tokens[reverse_i];
        if (token != .doc_comment) break :start_idx reverse_i + 1;
    } else 0;

    // Go through and build up the lines.
    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(alloc);
    for (start_idx..index + 1) |i| {
        const token = tokens[i];
        if (token != .doc_comment) break;
        try lines.append(alloc, ast.tokenSlice(@intCast(i))[3..]);
    }

    // Convert the lines to a multiline string.
    var buffer: std.Io.Writer.Allocating = .init(alloc);
    defer buffer.deinit();
    const prefix = findCommonPrefix(lines);
    for (lines.items) |line| {
        try buffer.writer.writeAll("    \\\\");
        try buffer.writer.writeAll(line[@min(prefix, line.len)..]);
        try buffer.writer.writeAll("\n");
    }
    try buffer.writer.writeAll(";\n");

    return buffer.toOwnedSlice();
}

fn findCommonPrefix(lines: std.ArrayList([]const u8)) usize {
    var m: usize = std.math.maxInt(usize);
    for (lines.items) |line| {
        var n: usize = std.math.maxInt(usize);
        for (line, 0..) |c, i| {
            if (c != ' ') {
                n = i;
                break;
            }
        }
        m = @min(m, n);
    }
    return m;
}
