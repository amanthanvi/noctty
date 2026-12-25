//! Surface-level drag-drop payload extraction and formatting.
//!
//! This module is pure logic: it takes already-extracted raw bytes from
//! CF_HDROP / CF_UNICODETEXT / CF_HTML / CFSTR_SHELLURL clipboard formats
//! plus modifier flags, and produces the final string to be typed at the
//! cursor position.
//!
//! Modifier semantics (Explorer / Windows Terminal convention):
//!   - No modifier : type the payload verbatim at cursor.
//!   - Shift       : files -> use parent directory; text -> strip trailing newline.
//!   - Ctrl        : files -> suppress quoting (raw paths).
//!   - Alt         : reserved for future use.
//!
//! The caller is responsible for routing the returned payload through
//! `Surface.pasteClipboardText`, which honours `clipboard-paste-protection`.
//! This module only produces bytes; it never touches the clipboard or COM.

const std = @import("std");
const Allocator = std.mem.Allocator;
const cf_html = @import("win32_clipboard_html.zig");

// ---------------------------------------------------------------------------
// Modifier flags
// ---------------------------------------------------------------------------

pub const Modifiers = packed struct {
    shift: bool = false,
    ctrl: bool = false,
    alt: bool = false,
    _padding: u5 = 0,
};

/// Target shell path conventions for dropped or pasted file paths (CF_HDROP).
pub const FilePathStyle = union(enum) {
    /// Native Windows paths quoted with `"..."` when shell-sensitive
    /// characters are present.
    windows,
    /// POSIX paths for a WSL pane (`/mnt/x/...`, plus `/...` for matching
    /// `\\wsl.localhost\<distro>` / `\\wsl$\<distro>`), single-quoted
    /// individually for a POSIX shell.
    wsl: struct {
        /// The pane's explicit WSL distribution name (from `-d` /
        /// `--distribution`), when known. Only `\\wsl.localhost\<distro>\...`
        /// and `\\wsl$\<distro>\...` paths matching this distribution are
        /// stripped to `/...`; other distributions and implicit-distro panes
        /// keep their Windows UNC form.
        distro: ?[]const u8 = null,
    },
    /// MSYS POSIX paths for a Git Bash pane (`/x/...`), single-quoted
    /// individually for a POSIX shell.
    msys,
};

// ---------------------------------------------------------------------------
// File-drop formatting
// ---------------------------------------------------------------------------

/// Characters that require quoting in a shell context.
/// Includes whitespace (space, tab), double-quote, and common shell
/// metacharacters that would cause unintended expansion or piping.
/// We intentionally omit single-quote and backslash because Windows
/// paths use backslash natively and single-quote is not a metachar in
/// cmd.exe. The set covers POSIX sh/bash metachar overlap that matters
/// when pasting into a terminal running a Unix shell under WSL or
/// similar.
// `;` is a statement separator in BOTH PowerShell and POSIX shells —
// a filename like `foo; Start-Process calc.txt` dropped unquoted would
// execute a second command. Same reasoning for `^` on cmd.exe (escape
// character), `<` / `>` (redirect), `!` (POSIX history expansion),
// `'` (single-quote start in POSIX), `%` (cmd.exe env-var expansion
// that triggers even inside double quotes), `{` / `}` (zsh / bash
// brace expansion in some contexts). Accept false positives over
// false negatives; quoting an already-safe name is harmless, failing
// to quote a metachar isn't.
//
// NOTE: This list only determines whether the path NEEDS quoting.
// The surface drop callback additionally routes the payload through
// `core_surface.completeClipboardRequest(.paste, …, confirmed=false)`,
// which triggers the non-modal paste-protection overlay whenever the
// content contains shell metacharacters. That's the real defense-in-
// depth gate: quoting alone can't prevent interpolation in every
// shell (PowerShell expands `$var` inside double quotes; cmd expands
// `%VAR%` in any quoting), so the user confirmation is what keeps a
// crafted filename from silently executing on paste.
const quoting_chars = " \t\"$`|&();^<>!'%{}";

/// True when the path contains characters that require quoting.
pub fn requiresQuoting(path: []const u8) bool {
    for (path) |c| {
        if (std.mem.indexOfScalar(u8, quoting_chars, c) != null) return true;
    }
    return false;
}

/// Walk backward to find the parent directory.
///
/// Handles both `\` and `/` separators. Drive-letter roots like `C:\`
/// are preserved. Bare filenames without a separator return `"."`.
pub fn parentDir(path: []const u8) []const u8 {
    if (path.len == 0) return ".";

    // Skip trailing separators.
    var end = path.len;
    while (end > 0 and (path[end - 1] == '\\' or path[end - 1] == '/')) : (end -= 1) {}

    // A drive root (`C:\`) has no parent: it stands for itself.
    if (end == 2 and path.len > 2 and path[1] == ':') return path[0..3];

    // Find the last separator before the basename.
    var i = end;
    while (i > 0) : (i -= 1) {
        if (path[i - 1] == '\\' or path[i - 1] == '/') {
            // Check for drive-letter root: e.g. "C:\"
            if (i == 3 and path.len >= 3 and path[1] == ':') return path[0..3];
            // Unix root or UNC prefix: keep the separator.
            if (i == 1) return path[0..1];
            return path[0 .. i - 1];
        }
    }
    return ".";
}

const WslUncParts = struct {
    distro: []const u8,
    tail: []const u8,
};

/// Parse `\\wsl.localhost\<distro>[\<tail>]` or `\\wsl$\<distro>[\<tail>]`,
/// returning null when `path` does not begin with either literal host prefix
/// or has an empty distribution component.
fn wslUncParts(path: []const u8) ?WslUncParts {
    for ([_][]const u8{
        "\\\\wsl.localhost\\",
        "\\\\wsl$\\",
    }) |prefix| {
        if (!std.mem.startsWith(u8, path, prefix)) continue;
        const rest = path[prefix.len..];
        const sep = std.mem.indexOfAny(u8, rest, "/\\");
        const distro = if (sep) |s| rest[0..s] else rest;
        if (distro.len == 0) return null;
        const tail = if (sep) |s| std.mem.trimStart(u8, rest[s..], "/\\") else "";
        return .{ .distro = distro, .tail = tail };
    }
    return null;
}

/// Translate a Windows drive-absolute path (`X:\a\b`, `x:/a/b`, `X:\`) into a
/// POSIX path rooted under `mount_prefix` (`"/mnt"` for WSL, `""` for MSYS).
/// Returns null for UNC, relative, or empty paths.
fn driveAbsoluteToPosix(
    alloc: Allocator,
    path: []const u8,
    mount_prefix: []const u8,
) Allocator.Error!?[]u8 {
    if (path.len < 3 or !std.ascii.isAlphabetic(path[0]) or path[1] != ':' or
        (path[2] != '\\' and path[2] != '/'))
    {
        return null;
    }

    const rest = std.mem.trimStart(u8, path[2..], "/\\");
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(alloc);

    const cap = mount_prefix.len + 2 + (if (rest.len > 0) 1 + rest.len else 0);
    try buf.ensureTotalCapacity(alloc, cap);
    buf.appendSliceAssumeCapacity(mount_prefix);
    buf.appendAssumeCapacity('/');
    buf.appendAssumeCapacity(std.ascii.toLower(path[0]));
    if (rest.len > 0) {
        buf.appendAssumeCapacity('/');
        for (rest) |c| {
            buf.appendAssumeCapacity(if (c == '\\') '/' else c);
        }
    }
    return try buf.toOwnedSlice(alloc);
}

/// Append `value` quoted as one POSIX shell word using single quotes, with
/// each embedded `'` written as `'\''`.
fn appendPosixSingleQuoted(
    buf: *std.ArrayListUnmanaged(u8),
    alloc: Allocator,
    value: []const u8,
) Allocator.Error!void {
    try buf.append(alloc, '\'');
    for (value) |c| {
        if (c == '\'') {
            try buf.appendSlice(alloc, "'\\''");
        } else {
            try buf.append(alloc, c);
        }
    }
    try buf.append(alloc, '\'');
}

/// Translate one Windows path into its POSIX form for a WSL pane.
///
/// Kept local to `src/apprt` (no imports outside this module root, which CI's
/// raw `zig test src/apprt/win32_compositor_native.zig` step compiles under):
/// - A drive-absolute path (`X:\a\b`, `x:/a/b`, or root `X:\`) becomes
///   `/mnt/x/a/b` (or `/mnt/x`) with a lowercase drive letter and forward
///   slashes. Assumes WSL's default `/mnt` automount root (if `/etc/wsl.conf`
///   sets a custom `[automount] root`, this still emits `/mnt/<drive>` because
///   no `wsl.exe` or `wslpath` process is spawned).
/// - `\\wsl.localhost\<distro>\p` and `\\wsl$\<distro>\p` become `/p` (or `/`
///   at the distro root) only when the host prefix matches literally and
///   `distro` is non-null and matches `<distro>` ASCII case-insensitively;
///   otherwise the UNC path stays in Windows form.
/// - Any other UNC path (`\\server\share\...`) and any non-drive path stays
///   unchanged in Windows form.
///
/// Ownership: the returned slice is owned by `alloc`.
pub fn windowsPathToWsl(
    alloc: Allocator,
    path: []const u8,
    distro: ?[]const u8,
) Allocator.Error![]const u8 {
    if (wslUncParts(path)) |unc| {
        const pane_distro = distro orelse return try alloc.dupe(u8, path);
        if (pane_distro.len == 0 or !std.ascii.eqlIgnoreCase(unc.distro, pane_distro)) {
            return try alloc.dupe(u8, path);
        }
        if (unc.tail.len == 0) return try alloc.dupe(u8, "/");

        var buf: std.ArrayListUnmanaged(u8) = .empty;
        errdefer buf.deinit(alloc);
        try buf.ensureTotalCapacity(alloc, 1 + unc.tail.len);
        buf.appendAssumeCapacity('/');
        for (unc.tail) |c| {
            buf.appendAssumeCapacity(if (c == '\\') '/' else c);
        }
        return try buf.toOwnedSlice(alloc);
    }

    if (try driveAbsoluteToPosix(alloc, path, "/mnt")) |translated| {
        return translated;
    }

    return try alloc.dupe(u8, path);
}

/// Translate one Windows path into its MSYS POSIX form for a Git Bash pane
/// (`X:\a\b` -> `/x/a/b`, `X:\` -> `/x`). UNC and non-drive paths stay
/// unchanged in Windows form.
///
/// Ownership: the returned slice is owned by `alloc`.
pub fn windowsPathToMsys(
    alloc: Allocator,
    path: []const u8,
) Allocator.Error![]const u8 {
    return (try driveAbsoluteToPosix(alloc, path, "")) orelse try alloc.dupe(u8, path);
}

/// Produce a space-separated payload string from an array of file paths,
/// formatted for `style` (native Windows, WSL POSIX, or MSYS Git Bash).
///
/// - `.windows`: unchanged Windows paths, double-quoted when
///   `requiresQuoting` matches, with embedded `"` escaped as `\"`.
/// - `.wsl`: each path is translated with `windowsPathToWsl` and single-quoted
///   on its own for a POSIX shell (`'` written as `'\''`).
/// - `.msys`: each path is translated with `windowsPathToMsys` and
///   single-quoted on its own for a POSIX shell (`'` written as `'\''`).
///
/// In every style, Shift replaces each path with its parent directory before
/// translation/quoting, Ctrl suppresses quoting (keeping translation for POSIX
/// styles), and multiple paths are joined with a single space with no trailing
/// space.
///
/// Ownership: the returned slice is owned by `alloc`.
pub fn formatFilePayloadForStyle(
    alloc: Allocator,
    paths: []const []const u8,
    modifiers: Modifiers,
    style: FilePathStyle,
) Allocator.Error![]u8 {
    if (paths.len == 0) {
        return try alloc.alloc(u8, 0);
    }

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(alloc);

    for (paths, 0..) |raw_path, idx| {
        if (idx > 0) try buf.append(alloc, ' ');

        const path = if (modifiers.shift) parentDir(raw_path) else raw_path;
        switch (style) {
            .windows => {
                const needs_quote = !modifiers.ctrl and requiresQuoting(path);

                if (needs_quote) try buf.append(alloc, '"');

                for (path) |c| {
                    if (c == '"' and !modifiers.ctrl) {
                        try buf.append(alloc, '\\');
                    }
                    try buf.append(alloc, c);
                }

                if (needs_quote) try buf.append(alloc, '"');
            },
            .wsl => |wsl| {
                const translated = try windowsPathToWsl(alloc, path, wsl.distro);
                defer alloc.free(translated);

                if (modifiers.ctrl) {
                    try buf.appendSlice(alloc, translated);
                } else {
                    try appendPosixSingleQuoted(&buf, alloc, translated);
                }
            },
            .msys => {
                const translated = try windowsPathToMsys(alloc, path);
                defer alloc.free(translated);

                if (modifiers.ctrl) {
                    try buf.appendSlice(alloc, translated);
                } else {
                    try appendPosixSingleQuoted(&buf, alloc, translated);
                }
            },
        }
    }

    return try buf.toOwnedSlice(alloc);
}

// ---------------------------------------------------------------------------
// Text-drop formatting
// ---------------------------------------------------------------------------

/// Format a CF_UNICODETEXT or CF_HTML text payload.
///
/// Shift strips a single trailing line ending (`\r\n`, `\n`, or `\r`).
/// Ctrl has no effect on text.
///
/// Every CRLF becomes LF, as on the clipboard paste path: a paste turns
/// each LF into one CR, the shell's Enter, so a CRLF left in place reached
/// a shell without bracketed paste as two Enters, an extra empty line
/// after every dropped one. A lone CR is left alone, as there.
///
/// Ownership: the returned slice is owned by `alloc`.
pub fn formatTextPayload(
    alloc: Allocator,
    text: []const u8,
    modifiers: Modifiers,
) Allocator.Error![]u8 {
    var end = text.len;
    if (modifiers.shift and end > 0) {
        if (end >= 2 and text[end - 2] == '\r' and text[end - 1] == '\n') {
            end -= 2;
        } else if (text[end - 1] == '\n' or text[end - 1] == '\r') {
            end -= 1;
        }
    }
    const kept = text[0..end];
    const result = try alloc.alloc(u8, std.mem.replacementSize(u8, kept, "\r\n", "\n"));
    _ = std.mem.replace(u8, kept, "\r\n", "\n", result);
    return result;
}

// ---------------------------------------------------------------------------
// URL extraction
// ---------------------------------------------------------------------------

/// Extract a URL from CFSTR_SHELLURL raw bytes.
///
/// The format is a null-terminated ANSI string. We trim at the first
/// null byte and strip trailing whitespace. Returns a borrowed slice.
pub fn extractShellUrl(raw: []const u8) []const u8 {
    // Trim at first null.
    var end = raw.len;
    if (std.mem.indexOfScalar(u8, raw, 0)) |null_pos| {
        end = null_pos;
    }

    // Strip trailing whitespace (including \r\n).
    while (end > 0 and std.ascii.isWhitespace(raw[end - 1])) : (end -= 1) {}

    return raw[0..end];
}

// ---------------------------------------------------------------------------
// CF_HTML fragment extraction
// ---------------------------------------------------------------------------

const start_marker = "<!--StartFragment-->";
const end_marker = "<!--EndFragment-->";

/// Extract the fragment from a CF_HTML envelope.
///
/// Extract the fragment from a CF_HTML envelope. Prefers the mandatory
/// `StartFragment` / `EndFragment` numeric byte offsets in the header
/// (per the CF_HTML spec they're REQUIRED fields); falls back to
/// `<!--StartFragment-->` / `<!--EndFragment-->` comment markers which
/// are OPTIONAL and not emitted by some apps. Returns the whole input
/// when neither the numeric offsets nor the markers can be parsed.
///
/// Before: we always used the comment markers, so spec-compliant apps
/// that omit them (e.g. some browsers + Office variants) dropped the
/// entire envelope — `Version:0.9\r\n…` — into the terminal instead
/// of the selected fragment.
pub fn extractHtmlFragment(raw: []const u8) []const u8 {
    // Numeric-offset path (spec-mandatory). Canonical CF_HTML uses
    // zero-padded 10-digit offsets, but the shared parser is lenient
    // about whitespace and digit width for drag sources that are not.
    if (cf_html.fragmentRange(raw)) |range| {
        if (range.start <= range.end and range.end <= raw.len) {
            return raw[range.start..range.end];
        }
    }
    // Fallback: comment-marker path (optional per spec).
    if (std.mem.indexOf(u8, raw, start_marker)) |sf| {
        const frag_start = sf + start_marker.len;
        if (std.mem.indexOfPos(u8, raw, frag_start, end_marker)) |ef| {
            return raw[frag_start..ef];
        }
        return raw[frag_start..];
    }
    return raw;
}

// ===========================================================================
// Tests
// ===========================================================================

test "single path with no whitespace" {
    const alloc = std.testing.allocator;
    const result = try formatFilePayloadForStyle(alloc, &.{"C:\\Users\\test\\file.txt"}, .{}, .windows);
    defer alloc.free(result);
    try std.testing.expectEqualStrings("C:\\Users\\test\\file.txt", result);
}

test "single path with whitespace" {
    const alloc = std.testing.allocator;
    const result = try formatFilePayloadForStyle(alloc, &.{"C:\\Program Files\\x"}, .{}, .windows);
    defer alloc.free(result);
    try std.testing.expectEqualStrings("\"C:\\Program Files\\x\"", result);
}

test "path with embedded double quote" {
    const alloc = std.testing.allocator;
    const result = try formatFilePayloadForStyle(alloc, &.{"C:\\weird\\name\"escaped"}, .{}, .windows);
    defer alloc.free(result);
    try std.testing.expectEqualStrings("\"C:\\weird\\name\\\"escaped\"", result);
}

test "multiple paths joined with space" {
    const alloc = std.testing.allocator;
    const result = try formatFilePayloadForStyle(alloc, &.{ "C:\\Program Files\\a", "C:\\Program Files\\b" }, .{}, .windows);
    defer alloc.free(result);
    try std.testing.expectEqualStrings("\"C:\\Program Files\\a\" \"C:\\Program Files\\b\"", result);
}

test "shift modifier substitutes parent" {
    const alloc = std.testing.allocator;
    const result = try formatFilePayloadForStyle(alloc, &.{"C:\\foo\\bar.txt"}, .{ .shift = true }, .windows);
    defer alloc.free(result);
    try std.testing.expectEqualStrings("C:\\foo", result);
}

test "ctrl modifier suppresses quoting" {
    const alloc = std.testing.allocator;
    const result = try formatFilePayloadForStyle(alloc, &.{"C:\\Program Files\\x"}, .{ .ctrl = true }, .windows);
    defer alloc.free(result);
    try std.testing.expectEqualStrings("C:\\Program Files\\x", result);
}

test "shift + ctrl: parent dir, no quoting" {
    const alloc = std.testing.allocator;
    const result = try formatFilePayloadForStyle(alloc, &.{"C:\\Program Files\\bar.txt"}, .{ .shift = true, .ctrl = true }, .windows);
    defer alloc.free(result);
    try std.testing.expectEqualStrings("C:\\Program Files", result);
}

test "empty paths array" {
    const alloc = std.testing.allocator;
    const result = try formatFilePayloadForStyle(alloc, &.{}, .{}, .windows);
    defer alloc.free(result);
    try std.testing.expectEqualStrings("", result);
}

// -- parentDir --

test "parentDir: windows path" {
    try std.testing.expectEqualStrings("C:\\foo", parentDir("C:\\foo\\bar.txt"));
}

test "parentDir: drive root" {
    try std.testing.expectEqualStrings("C:\\", parentDir("C:\\bar.txt"));
    try std.testing.expectEqualStrings("C:\\", parentDir("C:\\"));
}

test "parentDir: bare filename" {
    try std.testing.expectEqualStrings(".", parentDir("bar.txt"));
}

test "parentDir: unix-style separator" {
    try std.testing.expectEqualStrings("/usr/local/bin", parentDir("/usr/local/bin/bash"));
}

// -- requiresQuoting --

test "requiresQuoting: plain" {
    try std.testing.expect(!requiresQuoting("plain"));
}

test "requiresQuoting: with space" {
    try std.testing.expect(requiresQuoting("with space"));
}

test "requiresQuoting: with quote" {
    try std.testing.expect(requiresQuoting("with\"quote"));
}

test "requiresQuoting: with dollar" {
    try std.testing.expect(requiresQuoting("with$dollar"));
}

test "requiresQuoting: with ampersand" {
    try std.testing.expect(requiresQuoting("with&amp"));
}

test "requiresQuoting: empty" {
    try std.testing.expect(!requiresQuoting(""));
}

test "requiresQuoting: semicolon (command separator)" {
    // Regression for command-injection via crafted filenames.
    try std.testing.expect(requiresQuoting("foo;Start-Process calc.txt"));
    try std.testing.expect(requiresQuoting("foo;bar"));
}

test "requiresQuoting: caret, redirects, bang, quote" {
    try std.testing.expect(requiresQuoting("a^b")); // cmd.exe escape
    try std.testing.expect(requiresQuoting("a<b")); // redirect
    try std.testing.expect(requiresQuoting("a>b"));
    try std.testing.expect(requiresQuoting("a!b")); // POSIX history
    try std.testing.expect(requiresQuoting("a'b")); // POSIX single-quote
}

// -- formatTextPayload --

test "text: no modifiers" {
    const alloc = std.testing.allocator;
    const result = try formatTextPayload(alloc, "hello", .{});
    defer alloc.free(result);
    try std.testing.expectEqualStrings("hello", result);
}

test "text: shift strips trailing crlf" {
    const alloc = std.testing.allocator;
    const result = try formatTextPayload(alloc, "hello\r\n", .{ .shift = true });
    defer alloc.free(result);
    try std.testing.expectEqualStrings("hello", result);
}

test "text: shift strips trailing lf" {
    const alloc = std.testing.allocator;
    const result = try formatTextPayload(alloc, "hello\n", .{ .shift = true });
    defer alloc.free(result);
    try std.testing.expectEqualStrings("hello", result);
}

test "text: shift no trailing newline" {
    const alloc = std.testing.allocator;
    const result = try formatTextPayload(alloc, "hello", .{ .shift = true });
    defer alloc.free(result);
    try std.testing.expectEqualStrings("hello", result);
}

test "text: no-shift preserves trailing newline" {
    const alloc = std.testing.allocator;
    const result = try formatTextPayload(alloc, "hello\r\n", .{});
    defer alloc.free(result);
    try std.testing.expectEqualStrings("hello\n", result);
}

test "text: CRLF line endings become LF" {
    const alloc = std.testing.allocator;
    const result = try formatTextPayload(alloc, "a\r\nb\rc\nd", .{});
    defer alloc.free(result);
    try std.testing.expectEqualStrings("a\nb\rc\nd", result);

    const shifted = try formatTextPayload(alloc, "a\r\nb\r\n", .{ .shift = true });
    defer alloc.free(shifted);
    try std.testing.expectEqualStrings("a\nb", shifted);
}

// -- extractShellUrl --

test "extractShellUrl: null terminated" {
    try std.testing.expectEqualStrings(
        "https://example.com/",
        extractShellUrl("https://example.com/\x00extra"),
    );
}

test "extractShellUrl: trailing whitespace" {
    try std.testing.expectEqualStrings(
        "https://example.com",
        extractShellUrl("https://example.com\r\n"),
    );
}

test "extractShellUrl: clean input" {
    const input = "https://example.com/path";
    try std.testing.expectEqualStrings(input, extractShellUrl(input));
}

// -- extractHtmlFragment --

test "extractHtmlFragment: real CF_HTML" {
    // Byte positions hand-computed so the `StartFragment:` /
    // `EndFragment:` header offsets point exactly at `<b>…</b>`.
    // (`Version:0.9\r\n` = 13 bytes; four `Key:value\r\n` lines total
    // 13+22+20+26+24 = 105; `<html><body>\r\n` = 14 → offset 119;
    // `<!--StartFragment-->` = 20 → offset 139 (start of `<b>`);
    // `<b>hello world</b>` = 18 → offset 157.)
    const cf =
        "Version:0.9\r\n" ++
        "StartHTML:0000000105\r\n" ++
        "EndHTML:0000000175\r\n" ++
        "StartFragment:0000000139\r\n" ++
        "EndFragment:0000000157\r\n" ++
        "<html><body>\r\n" ++
        "<!--StartFragment-->" ++
        "<b>hello world</b>" ++
        "<!--EndFragment-->\r\n" ++
        "</body></html>";
    try std.testing.expectEqualStrings("<b>hello world</b>", extractHtmlFragment(cf));
}

test "extractHtmlFragment: malformed no markers" {
    const raw = "just some random text";
    try std.testing.expectEqualStrings(raw, extractHtmlFragment(raw));
}

test "extractHtmlFragment: only start marker" {
    const raw = "prefix<!--StartFragment-->trailing content";
    try std.testing.expectEqualStrings("trailing content", extractHtmlFragment(raw));
}

test "extractHtmlFragment: numeric offsets without comment markers" {
    // Spec-compliant CF_HTML that omits the <!--StartFragment-->
    // markers (some browsers / Office apps). Header-based offsets
    // must be honoured or the entire envelope leaks into the paste.
    //
    // Header lengths: 13+22+20+26+24 = 105, then `<html>` (6) → 111.
    // `hello world` (11) spans 111..122.
    const raw =
        "Version:0.9\r\n" ++
        "StartHTML:0000000105\r\n" ++
        "EndHTML:0000000128\r\n" ++
        "StartFragment:0000000111\r\n" ++
        "EndFragment:0000000122\r\n" ++
        "<html>hello world</html>";
    const frag = extractHtmlFragment(raw);
    try std.testing.expectEqualStrings("hello world", frag);
}

test "extractHtmlFragment: header offsets take precedence over markers" {
    // When both offsets AND markers are present, offsets win (they're
    // the mandatory spec-compliant source of truth). Offsets point at
    // "hello world" (bytes 111..122); the <!--StartFragment--> marker
    // sits at byte 128 so the old comment-marker path would have
    // extracted different content.
    //
    // Header lengths: 13+22+20+26+24 = 105, then `<html>` (6) → 111.
    const raw =
        "Version:0.9\r\n" ++
        "StartHTML:0000000105\r\n" ++
        "EndHTML:0000000200\r\n" ++
        "StartFragment:0000000111\r\n" ++
        "EndFragment:0000000122\r\n" ++
        "<html>hello world</html><!--StartFragment-->wrong<!--EndFragment-->";
    const frag = extractHtmlFragment(raw);
    try std.testing.expectEqualStrings("hello world", frag);
}

test "wsl-drop-paste: windowsPathToWsl table covers drives, roots, WSL UNC matching and other UNC" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        input: []const u8,
        distro: ?[]const u8 = null,
        expected: []const u8,
    }{
        .{ .input = "C:\\Users\\alice\\file.txt", .expected = "/mnt/c/Users/alice/file.txt" },
        .{ .input = "C:\\", .expected = "/mnt/c" },
        .{ .input = "d:\\", .expected = "/mnt/d" },
        .{ .input = "d:\\src\\main.zig", .expected = "/mnt/d/src/main.zig" },
        .{ .input = "C:/Users/alice/file.txt", .expected = "/mnt/c/Users/alice/file.txt" },
        .{ .input = "C:\\Users\\café\\日本語\\😀.txt", .expected = "/mnt/c/Users/café/日本語/😀.txt" },
        .{ .input = "\\\\wsl.localhost\\Ubuntu\\home\\alice\\file.txt", .distro = "Ubuntu", .expected = "/home/alice/file.txt" },
        .{ .input = "\\\\wsl.localhost\\Ubuntu\\home\\alice\\file.txt", .distro = "ubuntu", .expected = "/home/alice/file.txt" },
        .{ .input = "\\\\WSL.LOCALHOST\\Ubuntu\\home\\alice\\file.txt", .distro = "Ubuntu", .expected = "\\\\WSL.LOCALHOST\\Ubuntu\\home\\alice\\file.txt" },
        .{ .input = "\\\\wsl$\\Ubuntu\\etc\\hosts", .distro = "Ubuntu", .expected = "/etc/hosts" },
        .{ .input = "\\\\wsl$\\Ubuntu\\", .distro = "Ubuntu", .expected = "/" },
        .{ .input = "\\\\WSL$\\Ubuntu\\", .distro = "Ubuntu", .expected = "\\\\WSL$\\Ubuntu\\" },
        .{ .input = "\\\\wsl.localhost\\Ubuntu", .distro = "Ubuntu", .expected = "/" },
        .{ .input = "\\\\wsl.localhost\\Debian\\home\\alice\\file.txt", .distro = "Ubuntu", .expected = "\\\\wsl.localhost\\Debian\\home\\alice\\file.txt" },
        .{ .input = "\\\\wsl$\\Debian\\etc\\hosts", .distro = "Ubuntu", .expected = "\\\\wsl$\\Debian\\etc\\hosts" },
        .{ .input = "\\\\wsl.localhost\\Ubuntu-22.04\\etc\\hosts", .distro = "Ubuntu", .expected = "\\\\wsl.localhost\\Ubuntu-22.04\\etc\\hosts" },
        .{ .input = "\\\\wsl.localhost\\Ubuntu\\home\\alice\\file.txt", .distro = null, .expected = "\\\\wsl.localhost\\Ubuntu\\home\\alice\\file.txt" },
        .{ .input = "\\\\wsl$\\Ubuntu\\etc\\hosts", .distro = null, .expected = "\\\\wsl$\\Ubuntu\\etc\\hosts" },
        .{ .input = "\\\\wsl.localhost\\", .distro = "Ubuntu", .expected = "\\\\wsl.localhost\\" },
        .{ .input = "\\\\server\\share\\dir\\file.txt", .distro = "Ubuntu", .expected = "\\\\server\\share\\dir\\file.txt" },
        .{ .input = "\\\\server\\share\\dir\\file.txt", .distro = null, .expected = "\\\\server\\share\\dir\\file.txt" },
        .{ .input = "C:relative.txt", .expected = "C:relative.txt" },
    };

    for (cases) |case| {
        const got = try windowsPathToWsl(alloc, case.input, case.distro);
        defer alloc.free(got);
        try std.testing.expectEqualStrings(case.expected, got);
    }
}

test "wsl-drop-paste: POSIX quoting and formatting table covers metacharacters, non-ASCII, multiple files and modifiers" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        paths: []const []const u8,
        mods: Modifiers = .{},
        distro: ?[]const u8 = null,
        expected: []const u8,
    }{
        .{ .paths = &.{"C:\\Program Files\\my doc.txt"}, .expected = "'/mnt/c/Program Files/my doc.txt'" },
        .{ .paths = &.{"C:\\Users\\o'connor\\it's.txt"}, .expected = "'/mnt/c/Users/o'\\''connor/it'\\''s.txt'" },
        .{ .paths = &.{"C:\\weird\\say\"hi.txt"}, .expected = "'/mnt/c/weird/say\"hi.txt'" },
        .{ .paths = &.{"C:\\tmp\\$HOME\\$(id).txt"}, .expected = "'/mnt/c/tmp/$HOME/$(id).txt'" },
        .{ .paths = &.{"C:\\tmp\\`uname`.txt"}, .expected = "'/mnt/c/tmp/`uname`.txt'" },
        .{ .paths = &.{"C:\\tmp\\hi!world.txt"}, .expected = "'/mnt/c/tmp/hi!world.txt'" },
        .{ .paths = &.{"C:\\Users\\café\\résumé 日本語.txt"}, .expected = "'/mnt/c/Users/café/résumé 日本語.txt'" },
        .{ .paths = &.{"C:\\"}, .expected = "'/mnt/c'" },
        .{ .paths = &.{"e:\\work\\file.txt"}, .expected = "'/mnt/e/work/file.txt'" },
        .{ .paths = &.{"\\\\wsl.localhost\\Ubuntu\\home\\a\\my file.txt"}, .distro = "Ubuntu", .expected = "'/home/a/my file.txt'" },
        .{ .paths = &.{"\\\\wsl$\\Ubuntu\\var\\log\\it's.log"}, .distro = "Ubuntu", .expected = "'/var/log/it'\\''s.log'" },
        .{ .paths = &.{"\\\\wsl.localhost\\Debian\\home\\a\\f.txt"}, .distro = "Ubuntu", .expected = "'\\\\wsl.localhost\\Debian\\home\\a\\f.txt'" },
        .{ .paths = &.{"\\\\wsl.localhost\\Ubuntu\\home\\a\\f.txt"}, .distro = null, .expected = "'\\\\wsl.localhost\\Ubuntu\\home\\a\\f.txt'" },
        .{ .paths = &.{"\\\\server\\share\\a b\\f.txt"}, .distro = "Ubuntu", .expected = "'\\\\server\\share\\a b\\f.txt'" },
        // Quote each path on its own, joined by a single space with no trailing space.
        .{ .paths = &.{ "C:\\a b", "C:\\c'd" }, .expected = "'/mnt/c/a b' '/mnt/c/c'\\''d'" },
        .{
            .paths = &.{
                "C:\\plain\\a.txt",
                "\\\\wsl.localhost\\Ubuntu\\home\\me\\b.txt",
                "\\\\server\\share\\c.txt",
            },
            .distro = "Ubuntu",
            .expected = "'/mnt/c/plain/a.txt' '/home/me/b.txt' '\\\\server\\share\\c.txt'",
        },
        .{ .paths = &.{"C:\\foo\\bar.txt"}, .mods = .{ .shift = true }, .expected = "'/mnt/c/foo'" },
        .{ .paths = &.{"C:\\bar.txt"}, .mods = .{ .shift = true }, .expected = "'/mnt/c'" },
        .{ .paths = &.{"\\\\wsl.localhost\\Ubuntu\\file.txt"}, .mods = .{ .shift = true }, .distro = "Ubuntu", .expected = "'/'" },
        .{ .paths = &.{"C:\\Program Files\\it's.txt"}, .mods = .{ .ctrl = true }, .expected = "/mnt/c/Program Files/it's.txt" },
        .{ .paths = &.{}, .expected = "" },
    };

    for (cases) |case| {
        const got = try formatFilePayloadForStyle(alloc, case.paths, case.mods, .{ .wsl = .{ .distro = case.distro } });
        defer alloc.free(got);
        try std.testing.expectEqualStrings(case.expected, got);
    }
}

test "wsl-drop-paste: non-WSL formatting matches Windows payload byte-for-byte" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        paths: []const []const u8,
        mods: Modifiers = .{},
        expected: []const u8,
    }{
        .{ .paths = &.{"C:\\Users\\test\\file.txt"}, .expected = "C:\\Users\\test\\file.txt" },
        .{ .paths = &.{"C:\\Program Files\\x"}, .expected = "\"C:\\Program Files\\x\"" },
        .{ .paths = &.{"C:\\weird\\name\"escaped"}, .expected = "\"C:\\weird\\name\\\"escaped\"" },
        .{ .paths = &.{ "C:\\a b\\x.txt", "C:\\plain\\y.txt" }, .expected = "\"C:\\a b\\x.txt\" C:\\plain\\y.txt" },
        .{ .paths = &.{"\\\\wsl.localhost\\Ubuntu\\home\\a\\f.txt"}, .expected = "\\\\wsl.localhost\\Ubuntu\\home\\a\\f.txt" },
        .{ .paths = &.{"\\\\server\\share\\a b\\f.txt"}, .expected = "\"\\\\server\\share\\a b\\f.txt\"" },
        .{ .paths = &.{"C:\\foo\\bar.txt"}, .mods = .{ .shift = true }, .expected = "C:\\foo" },
        .{ .paths = &.{"C:\\Program Files\\x"}, .mods = .{ .ctrl = true }, .expected = "C:\\Program Files\\x" },
        .{ .paths = &.{}, .expected = "" },
    };

    for (cases) |case| {
        const windows = try formatFilePayloadForStyle(alloc, case.paths, case.mods, .windows);
        defer alloc.free(windows);
        try std.testing.expectEqualStrings(case.expected, windows);
    }
}

test "wsl-drop-paste: MSYS Git Bash translation and POSIX quoting table" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        paths: []const []const u8,
        mods: Modifiers = .{},
        expected: []const u8,
    }{
        .{ .paths = &.{"C:\\Users\\alice\\file.txt"}, .expected = "'/c/Users/alice/file.txt'" },
        .{ .paths = &.{"C:\\"}, .expected = "'/c'" },
        .{ .paths = &.{"d:\\work\\it's.txt"}, .expected = "'/d/work/it'\\''s.txt'" },
        .{ .paths = &.{ "C:\\a b", "C:\\c'd" }, .expected = "'/c/a b' '/c/c'\\''d'" },
        .{ .paths = &.{"\\\\server\\share\\a b\\f.txt"}, .expected = "'\\\\server\\share\\a b\\f.txt'" },
        .{ .paths = &.{"C:\\foo\\bar.txt"}, .mods = .{ .shift = true }, .expected = "'/c/foo'" },
        .{ .paths = &.{"C:\\Program Files\\x.txt"}, .mods = .{ .ctrl = true }, .expected = "/c/Program Files/x.txt" },
        .{ .paths = &.{}, .expected = "" },
    };

    for (cases) |case| {
        const got = try formatFilePayloadForStyle(alloc, case.paths, case.mods, .msys);
        defer alloc.free(got);
        try std.testing.expectEqualStrings(case.expected, got);
    }
}

test "wsl-drop-paste: windowsPathToMsys converts Windows drive paths and keeps UNC/relative" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        input: []const u8,
        expected: []const u8,
    }{
        .{ .input = "C:\\Users\\alice\\src", .expected = "/c/Users/alice/src" },
        .{ .input = "C:\\", .expected = "/c" },
        .{ .input = "d:\\work\\file.txt", .expected = "/d/work/file.txt" },
        .{ .input = "C:/Users/alice/src", .expected = "/c/Users/alice/src" },
        .{ .input = "\\\\server\\share\\dir\\file.txt", .expected = "\\\\server\\share\\dir\\file.txt" },
        .{ .input = "\\\\wsl.localhost\\Ubuntu\\home\\aman", .expected = "\\\\wsl.localhost\\Ubuntu\\home\\aman" },
        .{ .input = "C:relative.txt", .expected = "C:relative.txt" },
        .{ .input = "", .expected = "" },
    };

    for (cases) |case| {
        const got = try windowsPathToMsys(alloc, case.input);
        defer alloc.free(got);
        try std.testing.expectEqualStrings(case.expected, got);
    }
}
