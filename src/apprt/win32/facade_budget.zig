//! Test-only guard on the Win32 facade, `../win32.zig`. New code imports each
//! name from the module that owns it: no new `*_runtime` dependency bag, no
//! bag entry and no forwarding alias on the facade. The budget is exact both
//! ways, so the change that shrinks the facade pastes the numbers this test
//! prints and no later change can regrow into the slack; raising a row needs a
//! `// why:` on that row. The facts comptime cannot see (which files import
//! win32.zig, and that bags are declared only there) are pinned in
//! test/windows/flagship/contracts/Contracts.20-Zig.ps1.
const std = @import("std");
const win32 = @import("../win32.zig");

const budget = .{
    // Entries in each `pub const *_runtime` bag on the facade.
    .bags = .{
        .chrome_scene_runtime = 51,
        .chrome_scene_test_runtime = 4,
        .overlay_session_runtime = 26,
        .overlay_session_test_runtime = 5,
        .palette_controller_runtime = 39,
        .palette_controller_test_runtime = 7,
        .surface_presentation_runtime = 12,
        .surface_presentation_test_runtime = 3,
        .session_runtime = 26,
        .quick_terminal_host_runtime = 21,
        .test_support_runtime = 46,
    },
    // The facade's pub declarations: what the files that import it can reach.
    .facade_pub_decls = 476,
    // Root declarations of win32.zig whose value is a field access (`a.b`).
    .facade_aliases = 188,
    // Fields of win32.App named `test_*`.
    // why: 11, `test_clipboard_write`: a confirmed OSC 52 write is tested
    // through Allow without the real clipboard (`writeTestClipboard`).
    .app_test_hooks = 11,
};

/// Leaf modules under win32/, each `.{ .file, .module, .source, .pub_decls }`.
/// None of a leaf's own `@import`s may be a `facade_owners` path; what those
/// imports import in turn is not checked.
const leaves = .{
    .{
        .file = "child_window.zig",
        .module = @import("child_window.zig"),
        .source = @embedFile("child_window.zig"),
        .pub_decls = 16,
    },
    .{
        .file = "confirm_text.zig",
        .module = @import("confirm_text.zig"),
        .source = @embedFile("confirm_text.zig"),
        .pub_decls = 9,
    },
    .{
        .file = "docked_search.zig",
        .module = @import("docked_search.zig"),
        .source = @embedFile("docked_search.zig"),
        .pub_decls = 6,
    },
    .{
        .file = "notifications.zig",
        .module = @import("notifications.zig"),
        .source = @embedFile("notifications.zig"),
        .pub_decls = 12,
    },
    .{
        .file = "overlay_view.zig",
        .module = @import("overlay_view.zig"),
        .source = @embedFile("overlay_view.zig"),
        // why: `feedbackRow`, which host.zig asks whether the overlay band
        // has its second row (`Host.overlayBandHeight`): the rule belongs
        // with `compose`, whose `feedback` is what that row shows.
        .pub_decls = 10,
    },
    .{
        .file = "pane_divider.zig",
        .module = @import("pane_divider.zig"),
        .source = @embedFile("pane_divider.zig"),
        .pub_decls = 7,
    },
    .{
        .file = "profile_pick.zig",
        .module = @import("profile_pick.zig"),
        .source = @embedFile("profile_pick.zig"),
        .pub_decls = 7,
    },
    .{
        .file = "tab_label.zig",
        .module = @import("tab_label.zig"),
        .source = @embedFile("tab_label.zig"),
        // why: `title_glyph` and `withTitleGlyph`, because the window
        // caption shows the bell glyph too, and `tooltip_max_width`, which
        // sizes Host's tooltip paint buffer.
        .pub_decls = 11,
    },
    .{
        .file = "window_start.zig",
        .module = @import("window_start.zig"),
        .source = @embedFile("window_start.zig"),
        // why: `Occupied`, the port `place` asks for the windows on screen
        // as it places a copy, so window_start.zig stays free of `sys`; and
        // `composedFullscreenRect`, the rect a fullscreen OpenGL window
        // covers (#598), which window_state.zig asks with the monitors it
        // lists.
        // why: `Drop` and `placeTearOff`, where a torn-off tab's window
        // goes, which window_state.zig asks with the monitor under the drop.
        .pub_decls = 32,
    },
    .{
        .file = "tab_drag.zig",
        .module = @import("tab_drag.zig"),
        .source = @embedFile("tab_drag.zig"),
        // why: the pure decisions of a tab drag and of the only tab's window
        // move, each with its inputs, so their tables need no window:
        // `decide`/`Input`/`Target`/`Over`, `movesWindow`, `leavesStrip`,
        // `insertIndex`/`InsertScan`/`Button`, `grabOffset`/`Offset`,
        // `windowMoveMerges`/`WindowMoveEnd`, `moveResized`/`Size`, and
        // `looksSnapped`/`Edges`/`snapped`/`keptSize` for Windows 10 builds
        // without `IsWindowArranged`.
        .pub_decls = 19,
    },
};

/// The facade, the files that own its App, Host and Surface, and
/// `../../apprt.zig`, which re-exports the facade as `apprt.win32` (a leaf
/// that needs an `apprt` type imports the file that owns it, such as
/// `../action.zig`).
const facade_owners = [_][]const u8{
    "../win32.zig",
    "app.zig",
    "host.zig",
    "terminal_window.zig",
    "../../apprt.zig",
};

const import_the_owner = "import the name from the module that owns it; do not add a bag entry or a facade alias";

test "win32 facade budget: bags, aliases, pub surface and App test hooks do not grow" {
    @setEvalBranchQuota(100_000);
    const decls = @typeInfo(win32).@"struct".decl_names;
    inline for (decls) |decl_name| {
        if (comptime !std.mem.endsWith(u8, decl_name, "_runtime")) continue;
        if (!@hasField(@TypeOf(budget.bags), decl_name)) {
            std.debug.print("win32.{s} is a new dependency bag: {s}\n", .{ decl_name, import_the_owner });
            return error.NewDependencyBag;
        }
        try ratchet(
            "win32." ++ decl_name ++ " entries",
            @typeInfo(@TypeOf(@field(win32, decl_name))).@"struct".field_names.len,
            @field(budget.bags, decl_name),
            error.FacadeBudgetExceeded,
            import_the_owner,
        );
    }
    inline for (@typeInfo(@TypeOf(budget.bags)).@"struct".field_names) |row_name| {
        if (!@hasDecl(win32, row_name)) {
            std.debug.print("win32.{s} is gone: delete its row from the budget\n", .{row_name});
            return error.FacadeBudgetStale;
        }
    }
    try rejectPrivateBags(std.testing.allocator, @embedFile("../win32.zig"));
    try ratchet("win32.zig pub declarations", decls.len, budget.facade_pub_decls, error.FacadeBudgetExceeded, import_the_owner);
    try ratchet(
        "win32.zig forwarding aliases",
        try aliasCount(std.testing.allocator, @embedFile("../win32.zig")),
        budget.facade_aliases,
        error.FacadeBudgetExceeded,
        import_the_owner,
    );
    try ratchet(
        "win32.App test_* fields",
        comptime testHookCount(win32.App),
        budget.app_test_hooks,
        error.FacadeBudgetExceeded,
        "give the module under test its own seam instead of an App test hook",
    );
}

test "win32 leaf modules import no facade owner and keep their pub surface" {
    inline for (leaves) |leaf| {
        var imports = std.mem.splitSequence(u8, leaf.source, "@import(\"");
        _ = imports.first();
        while (imports.next()) |chunk| {
            const path = chunk[0..std.mem.indexOfScalar(u8, chunk, '"').?];
            if (try isFacadeOwner(std.testing.allocator, path)) {
                std.debug.print("{s} imports {s}: a leaf takes nothing from the facade or its owners\n", .{ leaf.file, path });
                return error.LeafImportsFacade;
            }
        }
        try ratchet(
            leaf.file ++ " pub declarations",
            @typeInfo(leaf.module).@"struct".decl_names.len,
            leaf.pub_decls,
            error.LeafSurfaceGrew,
            "keep the new declaration private to the leaf",
        );
    }
}

/// Compares resolved paths, so `./host.zig`, `../win32/host.zig` or a
/// backslash spelling of an owner is still that owner.
fn isFacadeOwner(gpa: std.mem.Allocator, path: []const u8) !bool {
    const resolved = try resolveFromLeafDir(gpa, path);
    defer gpa.free(resolved);
    for (facade_owners) |owner| {
        const want = try resolveFromLeafDir(gpa, owner);
        defer gpa.free(want);
        if (std.mem.eql(u8, resolved, want)) return true;
    }
    return false;
}

fn resolveFromLeafDir(gpa: std.mem.Allocator, path: []const u8) ![]u8 {
    const slashed = try gpa.dupe(u8, path);
    defer gpa.free(slashed);
    std.mem.replaceScalar(u8, slashed, '\\', '/');
    return std.fs.path.resolvePosix(gpa, &.{ "src/apprt/win32", slashed });
}

test "win32 leaf import check sees an owner through any spelling of its path" {
    const gpa = std.testing.allocator;
    for ([_][]const u8{ "host.zig", "./host.zig", "../win32/host.zig", ".\\app.zig", "../win32.zig", "./../win32.zig", "../../apprt.zig", "../../../src/apprt.zig" }) |owner| {
        try std.testing.expect(try isFacadeOwner(gpa, owner));
    }
    for ([_][]const u8{ "chrome_layout.zig", "../action.zig", "../win32_uia/events.zig", "../../apprt/win32/text.zig" }) |other| {
        try std.testing.expect(!try isFacadeOwner(gpa, other));
    }
}

fn ratchet(what: []const u8, measured: usize, row: usize, over: anyerror, fix: []const u8) anyerror!void {
    if (measured > row) {
        std.debug.print("{s}: {d}, budget {d}: {s}\n", .{ what, measured, row, fix });
        return over;
    }
    if (measured < row) {
        std.debug.print("{s}: {d}, budget {d}: paste {d} into src/apprt/win32/facade_budget.zig\n", .{ what, measured, row, measured });
        return error.FacadeBudgetStale;
    }
}

fn aliasCount(gpa: std.mem.Allocator, source: [:0]const u8) !usize {
    var tree = try std.zig.Ast.parse(gpa, source, .{ .mode = .zig });
    defer tree.deinit(gpa);
    var count: usize = 0;
    for (tree.rootDecls()) |node| {
        const decl = tree.fullVarDecl(node) orelse continue;
        const value = decl.ast.init_node.unwrap() orelse continue;
        if (tree.nodeTag(value) == .field_access) count += 1;
    }
    return count;
}

/// `@typeInfo` lists only pub declarations, so a private bag (one a
/// generic such as Fixtures takes as an argument) is found in the source.
fn rejectPrivateBags(gpa: std.mem.Allocator, source: [:0]const u8) !void {
    var tree = try std.zig.Ast.parse(gpa, source, .{ .mode = .zig });
    defer tree.deinit(gpa);
    for (tree.rootDecls()) |node| {
        const decl = tree.fullVarDecl(node) orelse continue;
        if (decl.visib_token != null) continue;
        const name = tree.tokenSlice(decl.ast.mut_token + 1);
        if (!std.mem.endsWith(u8, name, "_runtime")) continue;
        std.debug.print("win32.{s} is a new dependency bag: {s}\n", .{ name, import_the_owner });
        return error.NewDependencyBag;
    }
}

fn testHookCount(comptime T: type) usize {
    var count: usize = 0;
    for (@typeInfo(T).@"struct".field_names) |field_name| {
        if (std.mem.startsWith(u8, field_name, "test_")) count += 1;
    }
    return count;
}
