//! This module is a help generator for keybind actions documentation.
//! It can generate documentation in different formats (plaintext for CLI,
//! markdown for website) while maintaining consistent content.

const std = @import("std");
const KeybindAction = @import("Binding.zig").Action;
const help_strings = @import("help_strings");

/// Format options for generating keybind actions documentation
pub const Format = enum {
    /// Plain text output with indentation
    plaintext,
    /// Markdown formatted output
    markdown,

    fn formatFieldName(self: Format, writer: *std.Io.Writer, field_name: []const u8) !void {
        switch (self) {
            .plaintext => {
                try writer.writeAll(field_name);
                try writer.writeAll(":\n");
            },
            .markdown => {
                try writer.writeAll("## `");
                try writer.writeAll(field_name);
                try writer.writeAll("`\n");
            },
        }
    }

    fn formatDocLine(self: Format, writer: *std.Io.Writer, line: []const u8) !void {
        switch (self) {
            .plaintext => {
                try writer.writeAll("  ");
                try writer.writeAll(line);
                try writer.writeAll("\n");
            },
            .markdown => {
                try writer.writeAll(line);
                try writer.writeAll("\n");
            },
        }
    }

    fn header(self: Format) ?[]const u8 {
        return switch (self) {
            .plaintext => null,
            .markdown =>
            \\---
            \\title: Keybinding Action Reference
            \\description: Reference of all Ghostty keybinding actions.
            \\editOnGithubLink: https://github.com/amanthanvi/noctty/edit/main/src/input/Binding.zig
            \\---
            \\
            \\This is a reference of all Ghostty keybinding actions.
            \\
            \\
            ,
        };
    }
};

/// Generate keybind actions documentation with the specified format
pub fn generate(
    writer: *std.Io.Writer,
    format: Format,
    show_docs: bool,
    page_allocator: std.mem.Allocator,
) !void {
    if (format.header()) |header| {
        try writer.writeAll(header);
    }

    var stream: std.Io.Writer.Allocating = .init(page_allocator);
    defer stream.deinit();

    const fields = @typeInfo(KeybindAction).@"union".field_names;
    inline for (fields) |field| {
        if (field[0] == '_') continue;

        // Write previously stored doc comment below all related actions
        if (show_docs and @hasDecl(help_strings.KeybindAction, field)) {
            try writer.writeAll(stream.written());
            try writer.writeAll("\n");
            stream.clearRetainingCapacity();
        }

        if (show_docs) {
            try format.formatFieldName(writer, field);
        } else {
            try writer.writeAll(field);
            try writer.writeAll("\n");
        }

        if (show_docs and @hasDecl(help_strings.KeybindAction, field)) {
            var iter = std.mem.splitScalar(
                u8,
                @field(help_strings.KeybindAction, field),
                '\n',
            );
            while (iter.next()) |s| {
                // If it is the last line and empty, then skip it.
                if (iter.peek() == null and s.len == 0) continue;
                try format.formatDocLine(&stream.writer, s);
            }
        }
    }

    // Write any remaining buffered documentation
    if (stream.written().len > 0) {
        try writer.writeAll(stream.written());
    }
}

test "action docs reflect fork platform truth" {
    try std.testing.expect(std.mem.indexOf(u8, help_strings.KeybindAction.toggle_command_palette, "implemented by the native Win32 host") != null);
    try std.testing.expect(std.mem.indexOf(u8, help_strings.KeybindAction.toggle_quick_terminal, "global:ctrl+backquote=toggle_quick_terminal") != null);
    try std.testing.expect(std.mem.indexOf(u8, help_strings.KeybindAction.toggle_quick_terminal, "global:cmd+backquote=toggle_quick_terminal") == null);
    try std.testing.expect(std.mem.indexOf(u8, help_strings.KeybindAction.toggle_window_decorations, "Implemented on Win32 in this fork") != null);
    try std.testing.expect(std.mem.indexOf(u8, help_strings.KeybindAction.toggle_window_decorations, "Only implemented on Linux.") == null);
    try std.testing.expect(std.mem.indexOf(u8, help_strings.KeybindAction.toggle_tab_overview, "Implemented on Win32 in this fork") != null);
    try std.testing.expect(std.mem.indexOf(u8, help_strings.KeybindAction.open_config, "Implemented on Win32 in this fork") != null);
    try std.testing.expect(std.mem.indexOf(u8, help_strings.KeybindAction.toggle_visibility, "Implemented on Win32 in this fork") != null);
    try std.testing.expect(std.mem.indexOf(u8, help_strings.KeybindAction.toggle_background_opacity, "Implemented on Win32 in this fork") != null);
    try std.testing.expect(std.mem.indexOf(u8, help_strings.KeybindAction.toggle_window_float_on_top, "Implemented on Win32 in this fork") != null);
    try std.testing.expect(std.mem.indexOf(u8, help_strings.KeybindAction.toggle_secure_input, "there is no equivalent OS API used here") != null);
    try std.testing.expect(std.mem.indexOf(u8, help_strings.KeybindAction.toggle_secure_input, "does not block system-wide keyboard hooks") != null);
}
