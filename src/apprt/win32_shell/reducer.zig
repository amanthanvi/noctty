const std = @import("std");
const model = @import("model.zig");
const intent_mod = @import("intent.zig");
const effect_mod = @import("effect.zig");
const selectors = @import("selectors.zig");

pub const Intent = intent_mod.Intent;
pub const Effect = effect_mod.Effect;

pub const Reduction = struct {
    effects: std.ArrayList(Effect) = .empty,

    pub fn deinit(self: *Reduction, allocator: std.mem.Allocator) void {
        self.effects.deinit(allocator);
    }
};

pub const ReduceError = error{
    StaleId,
    InvalidIndex,
    InvalidRatio,
    LastPane,
    SameTab,
    InvalidTransfer,
    SameWindow,
} || std.mem.Allocator.Error;

pub fn apply(state: *model.ShellState, intent: Intent) ReduceError!Reduction {
    var reduction: Reduction = .{};
    errdefer reduction.deinit(state.allocator);

    switch (intent) {
        .create_window => try createWindow(state, &reduction),
        .close_window => |id| try closeWindow(state, &reduction, id),
        .create_tab => |create| try createTab(state, &reduction, create.window, create.index),
        .close_tab => |id| try closeTab(state, &reduction, id),
        .detach_tab => |id| try detachTab(state, &reduction, id),
        .restore_tab => |restore| try restoreTab(state, &reduction, restore.tab, restore.index, restore.activate),
        .discard_detached_tab => |id| try discardDetachedTab(state, id),
        .move_tab_to_window => |move| try moveTabToWindow(state, &reduction, move.tab, move.window, move.index),
        .reorder_tab => |reorder| try reorderTab(state, &reduction, reorder.tab, reorder.index),
        .swap_panes => |swap| try swapPanes(state, &reduction, swap.first, swap.second),
        .split_pane => |split| try splitPane(state, &reduction, split.pane, split.direction, split.ratio),
        .transfer_subtree => |transfer| try transferSubtree(state, &reduction, transfer.source_root, transfer.target_pane, transfer.direction, transfer.ratio),
        .set_transfer_applied => |transfer| try setTransferApplied(state, &reduction, transfer.source_root, transfer.applied),
        .discard_transfer => |source_root| try discardTransfer(state, source_root),
        .close_pane => |id| try removePaneLeaf(state, &reduction, id, .release),
        .detach_pane => |id| try removePaneLeaf(state, &reduction, id, .retain),
        .restore_pane => |restore| try restorePane(state, &reduction, restore.pane, restore.at, restore.direction),
        .discard_detached_pane => |id| try discardDetachedPane(state, id),
        .focus_window => |id| try focusWindow(state, &reduction, id),
        .focus_tab => |id| try focusTab(state, &reduction, id),
        .focus_pane => |id| try focusPane(state, &reduction, id),
    }
    return reduction;
}

fn createWindow(state: *model.ShellState, out: *Reduction) !void {
    var window: model.Window = undefined;
    window = .{ .id = undefined };
    errdefer window.deinit(state.allocator);
    try window.tabs.ensureUnusedCapacity(state.allocator, 1);
    try state.windows.ensureUnusedCapacity(state.allocator, 1);
    try state.tabs.ensureUnusedCapacity(state.allocator, 1);
    try state.panes.ensureUnusedCapacity(state.allocator, 1);
    try state.nodes.ensureUnusedCapacity(state.allocator, 1);
    try state.window_ids.reserve(state.allocator);
    try state.tab_ids.reserve(state.allocator);
    try state.pane_ids.reserve(state.allocator);
    try state.node_ids.reserve(state.allocator);
    try out.effects.ensureUnusedCapacity(state.allocator, 4);

    const window_id = state.window_ids.acquireAssumeCapacity();
    const tab_id = state.tab_ids.acquireAssumeCapacity();
    const pane_id = state.pane_ids.acquireAssumeCapacity();
    const node_id = state.node_ids.acquireAssumeCapacity();

    window.id = window_id;
    window.active_tab = tab_id;
    window.tabs.appendAssumeCapacity(tab_id);

    state.windows.appendAssumeCapacity(window);
    window.tabs = .empty;
    state.tabs.appendAssumeCapacity(.{ .id = tab_id, .window = window_id, .root = node_id, .focused_pane = pane_id });
    state.panes.appendAssumeCapacity(.{ .id = pane_id, .tab = tab_id });
    state.nodes.appendAssumeCapacity(.{ .id = node_id, .tab = tab_id, .value = .{ .pane = pane_id } });
    state.focused_window = window_id;

    out.effects.appendAssumeCapacity(.{ .create_window = window_id });
    out.effects.appendAssumeCapacity(.{ .create_surface = pane_id });
    out.effects.appendAssumeCapacity(.{ .focus_surface = pane_id });
    out.effects.appendAssumeCapacity(.persist_session);
}

fn createTab(state: *model.ShellState, out: *Reduction, window_id: model.WindowId, index: ?usize) !void {
    const window = state.window(window_id) orelse return error.StaleId;
    try window.tabs.ensureUnusedCapacity(state.allocator, 1);
    try state.tabs.ensureUnusedCapacity(state.allocator, 1);
    try state.panes.ensureUnusedCapacity(state.allocator, 1);
    try state.nodes.ensureUnusedCapacity(state.allocator, 1);
    try state.tab_ids.reserve(state.allocator);
    try state.pane_ids.reserve(state.allocator);
    try state.node_ids.reserve(state.allocator);
    try out.effects.ensureUnusedCapacity(state.allocator, 3);

    const tab_id = state.tab_ids.acquireAssumeCapacity();
    const pane_id = state.pane_ids.acquireAssumeCapacity();
    const node_id = state.node_ids.acquireAssumeCapacity();
    window.tabs.insertAssumeCapacity(@min(index orelse window.tabs.items.len, window.tabs.items.len), tab_id);
    window.active_tab = tab_id;
    state.tabs.appendAssumeCapacity(.{ .id = tab_id, .window = window_id, .root = node_id, .focused_pane = pane_id });
    state.panes.appendAssumeCapacity(.{ .id = pane_id, .tab = tab_id });
    state.nodes.appendAssumeCapacity(.{ .id = node_id, .tab = tab_id, .value = .{ .pane = pane_id } });
    state.focused_window = window_id;

    out.effects.appendAssumeCapacity(.{ .create_surface = pane_id });
    out.effects.appendAssumeCapacity(.{ .focus_surface = pane_id });
    out.effects.appendAssumeCapacity(.persist_session);
}

/// Two panes of one live tab trade leaves. The splits, their ratios and the
/// tab's focused pane stay. A tab kept for undo comes back as it closed, so
/// its panes are refused.
fn swapPanes(state: *model.ShellState, out: *Reduction, first: model.PaneId, second: model.PaneId) !void {
    const pane = state.pane(first) orelse return error.StaleId;
    if (activeWindowForTab(state, pane.tab) == null) return error.StaleId;
    const a = findPaneNode(state, pane.tab, first) orelse return error.StaleId;
    const b = findPaneNode(state, pane.tab, second) orelse return error.StaleId;
    if (a == b) return;
    try out.effects.append(state.allocator, .persist_session);
    std.mem.swap(model.PaneId, &a.value.pane, &b.value.pane);
}

fn splitPane(state: *model.ShellState, out: *Reduction, pane_id: model.PaneId, direction: model.Direction, ratio: f32) !void {
    const place = try findPaneInsert(state, pane_id, direction, ratio);
    try reservePaneInsert(state, out);
    try state.pane_ids.reserve(state.allocator);

    const new_pane = state.pane_ids.acquireAssumeCapacity();
    insertPaneAssumeCapacity(state, place, new_pane);

    out.effects.appendAssumeCapacity(.{ .create_surface = new_pane });
    out.effects.appendAssumeCapacity(.{ .focus_surface = new_pane });
    out.effects.appendAssumeCapacity(.persist_session);
}

/// Redo of a split: the retained pane splits `at` again, as `splitPane`
/// would split it with a new pane, and keeps its ID. The redo shows the
/// tab it changes with focus, so the tab comes to the front of its window
/// and the window becomes the focused one.
fn restorePane(
    state: *model.ShellState,
    out: *Reduction,
    pane_id: model.PaneId,
    at: model.PaneId,
    direction: model.Direction,
) !void {
    const place = try findPaneInsert(state, at, direction, 0.5);
    const window = activeWindowForTab(state, place.tab.id).?;
    const retained_index = indexOfPaneId(window.retained_panes.items, pane_id) orelse return error.StaleId;
    try reservePaneInsert(state, out);

    _ = window.retained_panes.orderedRemove(retained_index);
    insertPaneAssumeCapacity(state, place, pane_id);
    window.active_tab = place.tab.id;
    state.focused_window = window.id;

    out.effects.appendAssumeCapacity(.{ .attach_surface = .{ .pane = pane_id, .beside = at, .direction = direction } });
    out.effects.appendAssumeCapacity(.{ .focus_surface = pane_id });
    out.effects.appendAssumeCapacity(.persist_session);
}

/// Where a pane goes in when it splits `at`.
const PaneInsert = struct {
    tab: *model.Tab,
    /// `at`'s leaf, which becomes the split.
    leaf: model.NodeId,
    at: model.PaneId,
    direction: model.Direction,
    ratio: f32,
};

fn findPaneInsert(state: *model.ShellState, at: model.PaneId, direction: model.Direction, ratio: f32) !PaneInsert {
    if (!(ratio > 0 and ratio < 1)) return error.InvalidRatio;
    const pane = state.pane(at) orelse return error.StaleId;
    const tab = state.tab(pane.tab) orelse return error.StaleId;
    if (activeWindowForTab(state, tab.id) == null) return error.StaleId;
    const leaf_id = (findPaneNode(state, tab.id, at) orelse return error.StaleId).id;
    return .{ .tab = tab, .leaf = leaf_id, .at = at, .direction = direction, .ratio = ratio };
}

/// Everything `insertPaneAssumeCapacity` and three effects need.
fn reservePaneInsert(state: *model.ShellState, out: *Reduction) !void {
    try state.panes.ensureUnusedCapacity(state.allocator, 1);
    try state.nodes.ensureUnusedCapacity(state.allocator, 2);
    try state.node_ids.reserveMany(state.allocator, 2);
    try out.effects.ensureUnusedCapacity(state.allocator, 3);
}

fn insertPaneAssumeCapacity(state: *model.ShellState, place: PaneInsert, new_pane: model.PaneId) void {
    const old_leaf = state.node_ids.acquireAssumeCapacity();
    const new_leaf = state.node_ids.acquireAssumeCapacity();
    const axis: model.Axis = switch (place.direction) {
        .left, .right => .horizontal,
        .up, .down => .vertical,
    };
    const new_first = place.direction == .left or place.direction == .up;

    state.panes.appendAssumeCapacity(.{ .id = new_pane, .tab = place.tab.id });
    state.nodes.appendAssumeCapacity(.{ .id = old_leaf, .tab = place.tab.id, .value = .{ .pane = place.at } });
    state.nodes.appendAssumeCapacity(.{ .id = new_leaf, .tab = place.tab.id, .value = .{ .pane = new_pane } });
    state.node(place.leaf).?.value = .{ .split = .{
        .axis = axis,
        .ratio = place.ratio,
        .first = if (new_first) new_leaf else old_leaf,
        .second = if (new_first) old_leaf else new_leaf,
    } };
    place.tab.focused_pane = new_pane;
}

fn transferSubtree(
    state: *model.ShellState,
    out: *Reduction,
    source_root: model.NodeId,
    target_pane_id: model.PaneId,
    direction: model.Direction,
    ratio: f32,
) !void {
    if (!(ratio > 0 and ratio < 1)) return error.InvalidRatio;
    for (state.transfers.items) |transfer| if (transfer.source_root.eql(source_root)) return error.InvalidTransfer;

    const source_node = state.node(source_root) orelse return error.StaleId;
    const source_tab_id = source_node.tab;
    const source_tab = state.tab(source_tab_id) orelse return error.StaleId;
    const source_window = activeWindowForTab(state, source_tab_id) orelse return error.StaleId;
    const source_tab_index = indexOfId(source_window.tabs.items, source_tab_id) orelse return error.StaleId;
    const source_relation = findNodeRelation(state, source_tab.root, source_root, null) orelse return error.StaleId;

    const target_pane = state.pane(target_pane_id) orelse return error.StaleId;
    const target_tab_id = target_pane.tab;
    if (target_tab_id.eql(source_tab_id)) return error.SameTab;
    const target_tab = state.tab(target_tab_id) orelse return error.StaleId;
    _ = activeWindowForTab(state, target_tab_id) orelse return error.StaleId;
    const target_leaf = (findPaneNode(state, target_tab_id, target_pane_id) orelse return error.StaleId).id;
    const target_relation = findNodeRelation(state, target_tab.root, target_leaf, null) orelse return error.StaleId;
    const moved_focus = if (treeContainsPane(state, source_root, source_tab.focused_pane))
        source_tab.focused_pane
    else
        (firstPane(state, source_root) orelse return error.StaleId);

    try state.transfers.ensureUnusedCapacity(state.allocator, 1);
    try out.effects.ensureUnusedCapacity(state.allocator, 2);
    if (source_relation.parent == null) {
        try source_window.retained_tabs.ensureUnusedCapacity(state.allocator, 1);
        try state.nodes.ensureUnusedCapacity(state.allocator, 1);
        try state.node_ids.reserve(state.allocator);
    }

    const source_parent_parent = if (source_relation.parent) |parent|
        (findNodeRelation(state, source_tab.root, parent, null) orelse return error.StaleId).parent
    else
        null;
    const source_split: ?model.Split = if (source_relation.parent) |parent| switch (state.node(parent).?.value) {
        .split => |split| split,
        else => return error.InvalidTransfer,
    } else null;

    var record: model.Transfer = .{
        .source_tab = source_tab_id,
        .source_root = source_root,
        .source_parent = source_relation.parent,
        .source_parent_parent = source_parent_parent,
        .source_split = source_split,
        .source_tab_index = source_tab_index,
        .source_focus = source_tab.focused_pane,
        .moved_focus = moved_focus,
        .target_tab = target_tab_id,
        .target_leaf = target_leaf,
        .target_parent = target_relation.parent,
        .target_focus = target_tab.focused_pane,
        .direction = direction,
        .ratio = ratio,
        .displaced_target = null,
        .applied = true,
    };
    try applyTransferTopology(state, &record);
    state.transfers.appendAssumeCapacity(record);
    appendTransferEffects(out, moved_focus);
}

fn setTransferApplied(state: *model.ShellState, out: *Reduction, source_root: model.NodeId, applied: bool) !void {
    const index = transferIndex(state, source_root) orelse return error.StaleId;
    if (state.transfers.items[index].applied == applied) return;
    try out.effects.ensureUnusedCapacity(state.allocator, 2);
    if (applied) {
        if (state.transfers.items[index].source_parent == null) {
            const source_window = activeWindowForTab(state, state.transfers.items[index].source_tab) orelse return error.InvalidTransfer;
            try source_window.retained_tabs.ensureUnusedCapacity(state.allocator, 1);
            try state.nodes.ensureUnusedCapacity(state.allocator, 1);
            try state.node_ids.reserve(state.allocator);
        }
        try applyTransferTopology(state, &state.transfers.items[index]);
    } else {
        const record = &state.transfers.items[index];
        if (record.source_parent == null) {
            const source_tab = state.tab(record.source_tab) orelse return error.StaleId;
            const source_window = state.window(source_tab.window) orelse return error.StaleId;
            try source_window.tabs.ensureUnusedCapacity(state.allocator, 1);
            try state.node_ids.free.ensureUnusedCapacity(state.allocator, 1);
        }
        try undoTransferTopology(state, record);
    }
    const record = &state.transfers.items[index];
    appendTransferEffects(out, if (applied) record.moved_focus else record.source_focus);
}

/// Expiring history changes nothing on screen, so nothing is persisted.
fn discardTransfer(state: *model.ShellState, source_root: model.NodeId) !void {
    const index = transferIndex(state, source_root) orelse return error.StaleId;
    const record = state.transfers.items[index];
    const discard_source_shell = record.applied and record.source_parent == null;
    var remove_window = false;
    var source_window_id: ?model.WindowId = null;
    if (discard_source_shell) {
        const source_tab = state.tab(record.source_tab) orelse return error.InvalidTransfer;
        const source_window = retainingWindowForTab(state, record.source_tab) orelse return error.InvalidTransfer;
        source_window_id = source_window.id;
        remove_window = source_window.tabs.items.len == 0 and source_window.retained_tabs.items.len == 1;
        try state.tab_ids.free.ensureUnusedCapacity(state.allocator, 1);
        if (remove_window) {
            try state.window_ids.free.ensureUnusedCapacity(state.allocator, 1);
            try state.pane_ids.free.ensureUnusedCapacity(state.allocator, source_window.retained_panes.items.len);
        }
        _ = source_tab;
    }

    if (discard_source_shell) {
        const source_window = retainingWindowForTab(state, record.source_tab).?;
        const retained_index = indexOfId(source_window.retained_tabs.items, record.source_tab).?;
        _ = source_window.retained_tabs.orderedRemove(retained_index);
        removeTab(state, record.source_tab);
        try state.tab_ids.release(state.allocator, record.source_tab);
        if (remove_window) {
            const window_id = source_window_id.?;
            try releaseRetainedPanes(state, source_window);
            removeWindow(state, window_id);
            try state.window_ids.release(state.allocator, window_id);
        }
    }
    _ = state.transfers.orderedRemove(index);
}

fn applyTransferTopology(state: *model.ShellState, record: *model.Transfer) !void {
    const source_tab = state.tab(record.source_tab) orelse return error.StaleId;
    const target_tab = state.tab(record.target_tab) orelse return error.StaleId;
    const axis: model.Axis = switch (record.direction) {
        .left, .right => .horizontal,
        .up, .down => .vertical,
    };
    const source_first = record.direction == .left or record.direction == .up;

    if (record.source_parent) |wrapper| {
        const split = record.source_split orelse return error.InvalidTransfer;
        const sibling = if (split.first.eql(record.source_root)) split.second else split.first;
        replaceChildOrRoot(state, source_tab, record.source_parent_parent, wrapper, sibling) catch return error.InvalidTransfer;
        replaceChildOrRoot(state, target_tab, record.target_parent, record.target_leaf, wrapper) catch return error.InvalidTransfer;
        state.node(wrapper).?.value = .{ .split = .{
            .axis = axis,
            .ratio = record.ratio,
            .first = if (source_first) record.source_root else record.target_leaf,
            .second = if (source_first) record.target_leaf else record.source_root,
        } };
        state.node(wrapper).?.tab = target_tab.id;
        if (treeContainsPane(state, record.source_root, source_tab.focused_pane)) {
            source_tab.focused_pane = firstPane(state, sibling) orelse return error.InvalidTransfer;
        }
    } else {
        const source_window = activeWindowForTab(state, source_tab.id) orelse return error.InvalidTransfer;
        const active_index = indexOfId(source_window.tabs.items, source_tab.id) orelse return error.InvalidTransfer;
        _ = source_window.tabs.orderedRemove(active_index);
        source_window.retained_tabs.appendAssumeCapacity(source_tab.id);
        if (source_window.tabs.items.len == 0) source_window.active_tab = null else if (source_window.active_tab.?.eql(source_tab.id))
            source_window.active_tab = source_window.tabs.items[@min(active_index, source_window.tabs.items.len - 1)];

        const displaced = state.node_ids.acquireAssumeCapacity();
        const old_value = state.node(record.target_leaf).?.value;
        state.nodes.appendAssumeCapacity(.{ .id = displaced, .tab = target_tab.id, .value = old_value });
        record.displaced_target = displaced;
        state.node(record.target_leaf).?.value = .{ .split = .{
            .axis = axis,
            .ratio = record.ratio,
            .first = if (source_first) record.source_root else displaced,
            .second = if (source_first) displaced else record.source_root,
        } };
    }
    retagTree(state, record.source_root, target_tab.id);
    target_tab.focused_pane = if (treeContainsPane(state, record.source_root, record.source_focus))
        record.source_focus
    else
        (firstPane(state, record.source_root) orelse return error.InvalidTransfer);
    state.window(target_tab.window).?.active_tab = target_tab.id;
    state.focused_window = target_tab.window;
    record.applied = true;
}

fn undoTransferTopology(state: *model.ShellState, record: *model.Transfer) !void {
    const source_tab = state.tab(record.source_tab) orelse return error.StaleId;
    const target_tab = state.tab(record.target_tab) orelse return error.StaleId;
    if (record.source_parent == null) {
        const source_window = retainingWindowForTab(state, source_tab.id) orelse return error.InvalidTransfer;
        if (record.source_tab_index > source_window.tabs.items.len) return error.InvalidTransfer;
    }
    retagTree(state, record.source_root, source_tab.id);
    if (record.source_parent) |wrapper| {
        const split = record.source_split orelse return error.InvalidTransfer;
        const sibling = if (split.first.eql(record.source_root)) split.second else split.first;
        replaceChildOrRoot(state, target_tab, record.target_parent, wrapper, record.target_leaf) catch return error.InvalidTransfer;
        replaceChildOrRoot(state, source_tab, record.source_parent_parent, sibling, wrapper) catch return error.InvalidTransfer;
        state.node(wrapper).?.value = .{ .split = split };
        state.node(wrapper).?.tab = source_tab.id;
    } else {
        const displaced = record.displaced_target orelse return error.InvalidTransfer;
        const displaced_node = state.node(displaced) orelse return error.InvalidTransfer;
        state.node(record.target_leaf).?.value = displaced_node.value;
        removeNode(state, displaced);
        try state.node_ids.release(state.allocator, displaced);
        record.displaced_target = null;
        const source_window = retainingWindowForTab(state, source_tab.id) orelse return error.InvalidTransfer;
        const retained_index = indexOfId(source_window.retained_tabs.items, source_tab.id) orelse return error.InvalidTransfer;
        _ = source_window.retained_tabs.orderedRemove(retained_index);
        source_window.tabs.insertAssumeCapacity(record.source_tab_index, source_tab.id);
        source_window.active_tab = source_tab.id;
    }
    source_tab.focused_pane = record.source_focus;
    target_tab.focused_pane = record.target_focus;
    state.window(source_tab.window).?.active_tab = source_tab.id;
    state.focused_window = source_tab.window;
    record.applied = false;
}

fn appendTransferEffects(out: *Reduction, focus: model.PaneId) void {
    out.effects.appendAssumeCapacity(.{ .focus_surface = focus });
    out.effects.appendAssumeCapacity(.persist_session);
}

fn focusWindow(state: *model.ShellState, out: *Reduction, window_id: model.WindowId) !void {
    const window = state.window(window_id) orelse return error.StaleId;
    if (window.tabs.items.len == 0) return error.StaleId;
    const pane = selectors.focusedPane(state, window_id) orelse return error.StaleId;
    try out.effects.ensureUnusedCapacity(state.allocator, 1);
    state.focused_window = window_id;
    out.effects.appendAssumeCapacity(.{ .focus_surface = pane });
}

fn focusTab(state: *model.ShellState, out: *Reduction, tab_id: model.TabId) !void {
    const tab = state.tab(tab_id) orelse return error.StaleId;
    const window = activeWindowForTab(state, tab_id) orelse return error.StaleId;
    try out.effects.ensureUnusedCapacity(state.allocator, 1);
    window.active_tab = tab_id;
    state.focused_window = window.id;
    out.effects.appendAssumeCapacity(.{ .focus_surface = tab.focused_pane });
}

fn focusPane(state: *model.ShellState, out: *Reduction, pane_id: model.PaneId) !void {
    const pane = state.pane(pane_id) orelse return error.StaleId;
    const tab = state.tab(pane.tab) orelse return error.StaleId;
    const window = activeWindowForTab(state, tab.id) orelse return error.StaleId;
    try out.effects.ensureUnusedCapacity(state.allocator, 1);
    tab.focused_pane = pane_id;
    window.active_tab = tab.id;
    state.focused_window = window.id;
    out.effects.appendAssumeCapacity(.{ .focus_surface = pane_id });
}

/// What becomes of a pane that leaves its tab's tree.
const PaneRemoval = enum {
    /// `close_pane`: its ID is released.
    release,
    /// `detach_pane`: its window retains its ID for redo, and the undo
    /// shows the tab it changes with focus, so the tab comes to the front
    /// of its window and the window becomes the focused one.
    retain,
};

/// The pane's parent split takes its sibling's place. The tab keeps its
/// focused pane unless that is the pane leaving; then the first pane of
/// the sibling takes over.
fn removePaneLeaf(state: *model.ShellState, out: *Reduction, pane_id: model.PaneId, removal: PaneRemoval) !void {
    const pane = state.pane(pane_id) orelse return error.StaleId;
    const tab = state.tab(pane.tab) orelse return error.StaleId;
    const window = activeWindowForTab(state, tab.id) orelse return error.StaleId;
    if (selectors.paneCount(state, tab.id) == 1) return error.LastPane;

    const relation = findPaneRelation(state, tab.root, pane_id, null) orelse return error.StaleId;
    const parent_id = relation.parent orelse return error.LastPane;
    const parent = state.node(parent_id) orelse return error.StaleId;
    const split = switch (parent.value) {
        .split => |value| value,
        else => unreachable,
    };
    const sibling_id = if (split.first.eql(relation.node)) split.second else split.first;
    const sibling = state.node(sibling_id) orelse return error.StaleId;
    const sibling_value = sibling.value;
    const next_focus = firstPane(state, sibling_id) orelse return error.StaleId;
    try out.effects.ensureUnusedCapacity(state.allocator, 3);
    try state.node_ids.free.ensureUnusedCapacity(state.allocator, 2);
    switch (removal) {
        .release => try state.pane_ids.free.ensureUnusedCapacity(state.allocator, 1),
        .retain => try window.retained_panes.ensureUnusedCapacity(state.allocator, 1),
    }

    parent.value = sibling_value;
    removeNode(state, relation.node);
    removeNode(state, sibling_id);
    removePane(state, pane_id);
    try state.node_ids.release(state.allocator, relation.node);
    try state.node_ids.release(state.allocator, sibling_id);
    if (tab.focused_pane.eql(pane_id)) tab.focused_pane = next_focus;
    switch (removal) {
        .release => try state.pane_ids.release(state.allocator, pane_id),
        .retain => {
            window.retained_panes.appendAssumeCapacity(pane_id);
            window.active_tab = tab.id;
            state.focused_window = window.id;
            out.effects.appendAssumeCapacity(.{ .detach_surface = pane_id });
        },
    }

    out.effects.appendAssumeCapacity(.{ .focus_surface = tab.focused_pane });
    out.effects.appendAssumeCapacity(.persist_session);
}

/// A pane kept for redo is in no tree, so the saved session never had it;
/// nothing to persist.
fn discardDetachedPane(state: *model.ShellState, pane_id: model.PaneId) !void {
    for (state.windows.items) |*window| {
        const index = indexOfPaneId(window.retained_panes.items, pane_id) orelse continue;
        try state.pane_ids.free.ensureUnusedCapacity(state.allocator, 1);
        _ = window.retained_panes.orderedRemove(index);
        try state.pane_ids.release(state.allocator, pane_id);
        return;
    }
    return error.StaleId;
}

fn closeTab(state: *model.ShellState, out: *Reduction, tab_id: model.TabId) !void {
    const tab = state.tab(tab_id) orelse return error.StaleId;
    const window = activeWindowForTab(state, tab_id) orelse return error.StaleId;
    if (window.tabs.items.len == 1) return closeWindow(state, out, tab.window);
    const active_index = indexOfId(window.tabs.items, tab_id) orelse return error.StaleId;

    const pane_count = selectors.paneCount(state, tab_id);
    try out.effects.ensureUnusedCapacity(state.allocator, 2);
    try state.pane_ids.free.ensureUnusedCapacity(state.allocator, pane_count);
    var node_count: usize = 0;
    for (state.nodes.items) |node| if (node.tab.eql(tab_id)) {
        node_count += 1;
    };
    try state.node_ids.free.ensureUnusedCapacity(state.allocator, node_count);
    try state.tab_ids.free.ensureUnusedCapacity(state.allocator, 1);

    var i = state.panes.items.len;
    while (i > 0) {
        i -= 1;
        if (state.panes.items[i].tab.eql(tab_id)) {
            const id = state.panes.items[i].id;
            _ = state.panes.swapRemove(i);
            try state.pane_ids.release(state.allocator, id);
        }
    }
    i = state.nodes.items.len;
    while (i > 0) {
        i -= 1;
        if (state.nodes.items[i].tab.eql(tab_id)) {
            const id = state.nodes.items[i].id;
            _ = state.nodes.swapRemove(i);
            try state.node_ids.release(state.allocator, id);
        }
    }
    removeTab(state, tab_id);
    try state.tab_ids.release(state.allocator, tab_id);
    removeTabId(window, tab_id);
    if (window.active_tab.?.eql(tab_id)) {
        window.active_tab = window.tabs.items[@min(active_index, window.tabs.items.len - 1)];
    }
    const focused = state.tab(window.active_tab.?).?.focused_pane;
    out.effects.appendAssumeCapacity(.{ .focus_surface = focused });
    out.effects.appendAssumeCapacity(.persist_session);
}

fn detachTab(state: *model.ShellState, out: *Reduction, tab_id: model.TabId) !void {
    const window = activeWindowForTab(state, tab_id) orelse return error.StaleId;
    const active_index = indexOfId(window.tabs.items, tab_id) orelse return error.StaleId;
    const was_active = window.active_tab != null and window.active_tab.?.eql(tab_id);
    const was_focused_window = state.focused_window != null and state.focused_window.?.eql(window.id);

    try window.retained_tabs.ensureUnusedCapacity(state.allocator, 1);
    // persist, with one optional replacement focus.
    try out.effects.ensureUnusedCapacity(state.allocator, 2);

    _ = window.tabs.orderedRemove(active_index);
    window.retained_tabs.appendAssumeCapacity(tab_id);
    if (window.tabs.items.len == 0) {
        window.active_tab = null;
        if (was_focused_window) state.focused_window = firstActiveWindow(state);
    } else if (was_active) {
        window.active_tab = window.tabs.items[@min(active_index, window.tabs.items.len - 1)];
    }

    if (was_active and was_focused_window) {
        if (state.focused_window) |focused_window| {
            if (selectors.focusedPane(state, focused_window)) |focused_pane| {
                out.effects.appendAssumeCapacity(.{ .focus_surface = focused_pane });
            }
        }
    }
    out.effects.appendAssumeCapacity(.persist_session);
}

fn restoreTab(
    state: *model.ShellState,
    out: *Reduction,
    tab_id: model.TabId,
    index: usize,
    activate: bool,
) !void {
    const tab = state.tab(tab_id) orelse return error.StaleId;
    const window = retainingWindowForTab(state, tab_id) orelse return error.StaleId;
    if (index > window.tabs.items.len) return error.InvalidIndex;
    const retained_index = indexOfId(window.retained_tabs.items, tab_id) orelse return error.StaleId;

    try window.tabs.ensureUnusedCapacity(state.allocator, 1);
    try out.effects.ensureUnusedCapacity(state.allocator, 2);

    _ = window.retained_tabs.orderedRemove(retained_index);
    window.tabs.insertAssumeCapacity(index, tab_id);
    if (activate or window.active_tab == null) {
        window.active_tab = tab_id;
        state.focused_window = window.id;
        out.effects.appendAssumeCapacity(.{ .focus_surface = tab.focused_pane });
    }
    out.effects.appendAssumeCapacity(.persist_session);
}

/// A retained tab was never part of the saved session; nothing to persist.
fn discardDetachedTab(state: *model.ShellState, tab_id: model.TabId) !void {
    const window = retainingWindowForTab(state, tab_id) orelse return error.StaleId;
    const retained_index = indexOfId(window.retained_tabs.items, tab_id) orelse return error.StaleId;
    const window_id = window.id;
    const pane_count = selectors.paneCount(state, tab_id);
    var node_count: usize = 0;
    for (state.nodes.items) |node| {
        if (node.tab.eql(tab_id)) node_count += 1;
    }
    const remove_window = window.tabs.items.len == 0 and window.retained_tabs.items.len == 1;
    const retained_pane_count = if (remove_window) window.retained_panes.items.len else 0;

    try state.pane_ids.free.ensureUnusedCapacity(state.allocator, pane_count + retained_pane_count);
    try state.node_ids.free.ensureUnusedCapacity(state.allocator, node_count);
    try state.tab_ids.free.ensureUnusedCapacity(state.allocator, 1);
    if (remove_window) try state.window_ids.free.ensureUnusedCapacity(state.allocator, 1);

    _ = window.retained_tabs.orderedRemove(retained_index);
    var i = state.panes.items.len;
    while (i > 0) {
        i -= 1;
        if (state.panes.items[i].tab.eql(tab_id)) {
            const id = state.panes.items[i].id;
            _ = state.panes.swapRemove(i);
            try state.pane_ids.release(state.allocator, id);
        }
    }
    i = state.nodes.items.len;
    while (i > 0) {
        i -= 1;
        if (state.nodes.items[i].tab.eql(tab_id)) {
            const id = state.nodes.items[i].id;
            _ = state.nodes.swapRemove(i);
            try state.node_ids.release(state.allocator, id);
        }
    }
    removeTab(state, tab_id);
    try state.tab_ids.release(state.allocator, tab_id);

    if (remove_window) {
        try releaseRetainedPanes(state, window);
        removeWindow(state, window_id);
        try state.window_ids.release(state.allocator, window_id);
    }
}

/// Tear-off and a drop into another window (`move_tab_to_window`). Every
/// allocation is reserved before anything moves.
fn moveTabToWindow(
    state: *model.ShellState,
    out: *Reduction,
    tab_arg: model.TabId,
    window_arg: ?model.WindowId,
    index: ?usize,
) !void {
    // Scalars first: an argument may alias state that moves below (the
    // 2026-10-19 `closeWindow` entry in tabs-panes.md).
    const tab_id: model.TabId = .{ .index = tab_arg.index, .generation = tab_arg.generation };
    const target_arg: ?model.WindowId = if (window_arg) |w| .{ .index = w.index, .generation = w.generation } else null;
    for (state.transfers.items) |transfer| {
        if (transfer.source_tab.eql(tab_id) or transfer.target_tab.eql(tab_id)) return error.InvalidTransfer;
    }
    const found = activeWindowForTab(state, tab_id) orelse return error.StaleId;
    const source_id: model.WindowId = .{ .index = found.id.index, .generation = found.id.generation };
    if (target_arg) |target_id| {
        if (target_id.eql(source_id)) return error.SameWindow;
        if (state.window(target_id) == null) return error.StaleId;
    }

    // Reserve. `state.windows` grows first: the window pointers below are
    // taken after it can move.
    try out.effects.ensureUnusedCapacity(state.allocator, 3);
    if (target_arg == null) {
        try state.windows.ensureUnusedCapacity(state.allocator, 1);
        try state.window_ids.reserve(state.allocator);
    }
    var new_window: model.Window = .{ .id = undefined };
    errdefer new_window.deinit(state.allocator);
    if (target_arg) |target_id| {
        try state.window(target_id).?.tabs.ensureUnusedCapacity(state.allocator, 1);
    } else {
        try new_window.tabs.ensureUnusedCapacity(state.allocator, 1);
    }
    const source = state.window(source_id).?;
    const source_index = indexOfId(source.tabs.items, tab_id).?;
    const source_goes = source.tabs.items.len == 1 and source.retained_tabs.items.len == 0;
    if (source_goes) {
        try state.window_ids.free.ensureUnusedCapacity(state.allocator, 1);
        try state.pane_ids.free.ensureUnusedCapacity(state.allocator, source.retained_panes.items.len);
    }

    // Out of the source, as a close leaves it.
    const was_active = source.active_tab != null and source.active_tab.?.eql(tab_id);
    _ = source.tabs.orderedRemove(source_index);
    if (source.tabs.items.len == 0) {
        source.active_tab = null;
    } else if (was_active) {
        source.active_tab = source.tabs.items[@min(source_index, source.tabs.items.len - 1)];
    }

    // Into the target, in front.
    var target_id: model.WindowId = undefined;
    if (target_arg) |id| {
        target_id = id;
        const target = state.window(target_id).?;
        target.tabs.insertAssumeCapacity(@min(index orelse target.tabs.items.len, target.tabs.items.len), tab_id);
        target.active_tab = tab_id;
    } else {
        target_id = state.window_ids.acquireAssumeCapacity();
        new_window.id = target_id;
        new_window.tabs.appendAssumeCapacity(tab_id);
        new_window.active_tab = tab_id;
        state.windows.appendAssumeCapacity(new_window);
        new_window = .{ .id = undefined };
        out.effects.appendAssumeCapacity(.{ .create_window = target_id });
    }
    const tab = state.tab(tab_id).?;
    tab.window = target_id;
    state.focused_window = target_id;
    const focused_pane = tab.focused_pane;

    if (source_goes) {
        try releaseRetainedPanes(state, state.window(source_id).?);
        removeWindow(state, source_id);
        try state.window_ids.release(state.allocator, source_id);
    }

    out.effects.appendAssumeCapacity(.{ .focus_surface = focused_pane });
    out.effects.appendAssumeCapacity(.persist_session);
}

fn reorderTab(state: *model.ShellState, out: *Reduction, tab_id: model.TabId, index: usize) !void {
    const window = activeWindowForTab(state, tab_id) orelse return error.StaleId;
    if (index >= window.tabs.items.len) return error.InvalidIndex;
    const old_index = indexOfId(window.tabs.items, tab_id) orelse return error.StaleId;
    if (old_index == index) return;

    try out.effects.ensureUnusedCapacity(state.allocator, 1);
    _ = window.tabs.orderedRemove(old_index);
    window.tabs.insertAssumeCapacity(index, tab_id);
    out.effects.appendAssumeCapacity(.persist_session);
}

fn closeWindow(state: *model.ShellState, out: *Reduction, window_arg: model.WindowId) !void {
    // Read field by field before anything moves. Zig may pass `window_arg` by
    // reference, and `closeTab` passes `tab.window`, a field of the tab this
    // swap-removes from `state.tabs`: the slot then holds a later tab, and the
    // wrong window closed. A `const` copy of the struct aliased it as well.
    const window_id: model.WindowId = .{ .index = window_arg.index, .generation = window_arg.generation };
    const window = state.window(window_id) orelse return error.StaleId;
    var pane_count: usize = 0;
    var node_count: usize = 0;
    for (state.tabs.items) |tab| if (tab.window.eql(window_id)) {
        pane_count += selectors.paneCount(state, tab.id);
        for (state.nodes.items) |node| if (node.tab.eql(tab.id)) {
            node_count += 1;
        };
    };
    try out.effects.ensureUnusedCapacity(state.allocator, 1);
    try state.pane_ids.free.ensureUnusedCapacity(state.allocator, pane_count + window.retained_panes.items.len);
    try state.node_ids.free.ensureUnusedCapacity(state.allocator, node_count);
    try state.tab_ids.free.ensureUnusedCapacity(state.allocator, window.tabs.items.len + window.retained_tabs.items.len);
    try state.window_ids.free.ensureUnusedCapacity(state.allocator, 1);

    try releaseRetainedPanes(state, window);

    var tab_i = state.tabs.items.len;
    while (tab_i > 0) {
        tab_i -= 1;
        if (!state.tabs.items[tab_i].window.eql(window_id)) continue;
        const tab_id = state.tabs.items[tab_i].id;
        var i = state.panes.items.len;
        while (i > 0) {
            i -= 1;
            if (state.panes.items[i].tab.eql(tab_id)) {
                const id = state.panes.items[i].id;
                _ = state.panes.swapRemove(i);
                try state.pane_ids.release(state.allocator, id);
            }
        }
        i = state.nodes.items.len;
        while (i > 0) {
            i -= 1;
            if (state.nodes.items[i].tab.eql(tab_id)) {
                const id = state.nodes.items[i].id;
                _ = state.nodes.swapRemove(i);
                try state.node_ids.release(state.allocator, id);
            }
        }
        _ = state.tabs.swapRemove(tab_i);
        try state.tab_ids.release(state.allocator, tab_id);
    }
    removeWindow(state, window_id);
    try state.window_ids.release(state.allocator, window_id);
    out.effects.appendAssumeCapacity(.persist_session);

    if (state.focused_window == null or state.focused_window.?.eql(window_id)) {
        state.focused_window = firstActiveWindow(state);
    }
}

fn indexOfId(items: []const model.TabId, id: model.TabId) ?usize {
    for (items, 0..) |item, index| if (item.eql(id)) return index;
    return null;
}

fn indexOfPaneId(items: []const model.PaneId, id: model.PaneId) ?usize {
    for (items, 0..) |item, index| if (item.eql(id)) return index;
    return null;
}

fn activeWindowForTab(state: *model.ShellState, tab_id: model.TabId) ?*model.Window {
    const tab = state.tab(tab_id) orelse return null;
    const window = state.window(tab.window) orelse return null;
    return if (indexOfId(window.tabs.items, tab_id) != null) window else null;
}

fn retainingWindowForTab(state: *model.ShellState, tab_id: model.TabId) ?*model.Window {
    const tab = state.tab(tab_id) orelse return null;
    const window = state.window(tab.window) orelse return null;
    return if (indexOfId(window.retained_tabs.items, tab_id) != null) window else null;
}

fn firstActiveWindow(state: *const model.ShellState) ?model.WindowId {
    for (state.windows.items) |window| if (window.tabs.items.len > 0) return window.id;
    return null;
}

const Relation = struct { node: model.NodeId, parent: ?model.NodeId };

fn findNodeRelation(state: *model.ShellState, root: model.NodeId, wanted: model.NodeId, parent: ?model.NodeId) ?Relation {
    if (root.eql(wanted)) return .{ .node = root, .parent = parent };
    const node = state.node(root) orelse return null;
    return switch (node.value) {
        .pane => null,
        .split => |split| findNodeRelation(state, split.first, wanted, root) orelse
            findNodeRelation(state, split.second, wanted, root),
    };
}

fn replaceChildOrRoot(
    state: *model.ShellState,
    tab: *model.Tab,
    parent_id: ?model.NodeId,
    old: model.NodeId,
    new: model.NodeId,
) error{InvalidTransfer}!void {
    if (parent_id) |id| {
        const parent = state.node(id) orelse return error.InvalidTransfer;
        switch (parent.value) {
            .pane => return error.InvalidTransfer,
            .split => |*split| {
                if (split.first.eql(old)) split.first = new else if (split.second.eql(old)) split.second = new else return error.InvalidTransfer;
            },
        }
    } else {
        if (!tab.root.eql(old)) return error.InvalidTransfer;
        tab.root = new;
    }
}

fn treeContainsPane(state: *model.ShellState, root: model.NodeId, pane: model.PaneId) bool {
    const node = state.node(root) orelse return false;
    return switch (node.value) {
        .pane => |id| id.eql(pane),
        .split => |split| treeContainsPane(state, split.first, pane) or treeContainsPane(state, split.second, pane),
    };
}

fn retagTree(state: *model.ShellState, root: model.NodeId, tab_id: model.TabId) void {
    const node = state.node(root) orelse return;
    node.tab = tab_id;
    switch (node.value) {
        .pane => |pane| state.pane(pane).?.tab = tab_id,
        .split => |split| {
            retagTree(state, split.first, tab_id);
            retagTree(state, split.second, tab_id);
        },
    }
}

fn transferIndex(state: *const model.ShellState, source_root: model.NodeId) ?usize {
    for (state.transfers.items, 0..) |transfer, index| if (transfer.source_root.eql(source_root)) return index;
    return null;
}

fn findPaneRelation(state: *model.ShellState, node_id: model.NodeId, pane_id: model.PaneId, parent: ?model.NodeId) ?Relation {
    const node = state.node(node_id) orelse return null;
    return switch (node.value) {
        .pane => |id| if (id.eql(pane_id)) .{ .node = node_id, .parent = parent } else null,
        .split => |split| findPaneRelation(state, split.first, pane_id, node_id) orelse
            findPaneRelation(state, split.second, pane_id, node_id),
    };
}

fn findPaneNode(state: *model.ShellState, tab_id: model.TabId, pane_id: model.PaneId) ?*model.Node {
    for (state.nodes.items) |*node| if (node.tab.eql(tab_id)) switch (node.value) {
        .pane => |id| if (id.eql(pane_id)) return node,
        .split => {},
    };
    return null;
}

fn firstPane(state: *model.ShellState, node_id: model.NodeId) ?model.PaneId {
    const node = state.node(node_id) orelse return null;
    return switch (node.value) {
        .pane => |id| id,
        .split => |split| firstPane(state, split.first),
    };
}

/// A window that goes releases the panes it kept for redo. The caller has
/// reserved `pane_ids.free` capacity for them.
fn releaseRetainedPanes(state: *model.ShellState, window: *model.Window) !void {
    for (window.retained_panes.items) |pane_id| try state.pane_ids.release(state.allocator, pane_id);
    window.retained_panes.clearRetainingCapacity();
}

fn removeWindow(state: *model.ShellState, id: model.WindowId) void {
    for (state.windows.items, 0..) |*window, i| if (window.id.eql(id)) {
        window.deinit(state.allocator);
        _ = state.windows.swapRemove(i);
        return;
    };
}

fn removeTab(state: *model.ShellState, id: model.TabId) void {
    for (state.tabs.items, 0..) |tab, i| if (tab.id.eql(id)) {
        _ = state.tabs.swapRemove(i);
        return;
    };
}

fn removePane(state: *model.ShellState, id: model.PaneId) void {
    for (state.panes.items, 0..) |pane, i| if (pane.id.eql(id)) {
        _ = state.panes.swapRemove(i);
        return;
    };
}

fn removeNode(state: *model.ShellState, id: model.NodeId) void {
    for (state.nodes.items, 0..) |node, i| if (node.id.eql(id)) {
        _ = state.nodes.swapRemove(i);
        return;
    };
}

fn removeTabId(window: *model.Window, id: model.TabId) void {
    for (window.tabs.items, 0..) |item, i| if (item.eql(id)) {
        _ = window.tabs.orderedRemove(i);
        return;
    };
}

test "a tab is created where the native strip puts it" {
    var state = model.ShellState.init(std.testing.allocator);
    defer state.deinit();

    var reduction = try apply(&state, .create_window);
    reduction.deinit(std.testing.allocator);
    const window_id = state.focused_window.?;
    reduction = try apply(&state, .{ .create_tab = .{ .window = window_id } });
    reduction.deinit(std.testing.allocator);
    const window = state.window(window_id).?;
    const first = window.tabs.items[0];
    const second = window.tabs.items[1];

    // Next to the first tab, as `window-new-tab-position = current` does.
    reduction = try apply(&state, .{ .create_tab = .{ .window = window_id, .index = 1 } });
    reduction.deinit(std.testing.allocator);
    try std.testing.expect(window.tabs.items[0].eql(first));
    try std.testing.expect(window.tabs.items[1].eql(window.active_tab.?));
    try std.testing.expect(window.tabs.items[2].eql(second));
    // An index past the end appends.
    reduction = try apply(&state, .{ .create_tab = .{ .window = window_id, .index = 9 } });
    reduction.deinit(std.testing.allocator);
    try std.testing.expect(window.tabs.items[3].eql(window.active_tab.?));
    try state.validate();
}

test "close active tab preserves adjacent focus instead of jumping to first tab" {
    var state = model.ShellState.init(std.testing.allocator);
    defer state.deinit();

    var reduction = try apply(&state, .create_window);
    reduction.deinit(std.testing.allocator);
    const window_id = state.focused_window.?;

    inline for (0..3) |_| {
        reduction = try apply(&state, .{ .create_tab = .{ .window = window_id } });
        reduction.deinit(std.testing.allocator);
    }

    const window = state.window(window_id).?;
    const tab_a = window.tabs.items[0];
    const tab_b = window.tabs.items[1];
    const tab_c = window.tabs.items[2];
    const tab_d = window.tabs.items[3];

    reduction = try apply(&state, .{ .focus_tab = tab_b });
    reduction.deinit(std.testing.allocator);
    try std.testing.expect(window.active_tab.?.eql(tab_b));

    reduction = try apply(&state, .{ .close_tab = tab_b });
    reduction.deinit(std.testing.allocator);

    try std.testing.expect(window.tabs.items[0].eql(tab_a));
    try std.testing.expect(window.tabs.items[1].eql(tab_c));
    try std.testing.expect(window.tabs.items[2].eql(tab_d));
    try std.testing.expect(window.active_tab.?.eql(tab_c));
}

test "close active last tab preserves previous adjacent focus" {
    var state = model.ShellState.init(std.testing.allocator);
    defer state.deinit();

    var reduction = try apply(&state, .create_window);
    reduction.deinit(std.testing.allocator);
    const window_id = state.focused_window.?;

    reduction = try apply(&state, .{ .create_tab = .{ .window = window_id } });
    reduction.deinit(std.testing.allocator);

    const window = state.window(window_id).?;
    const tab_a = window.tabs.items[0];
    const tab_b = window.tabs.items[1];
    try std.testing.expect(window.active_tab.?.eql(tab_b));

    reduction = try apply(&state, .{ .close_tab = tab_b });
    reduction.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), window.tabs.items.len);
    try std.testing.expect(window.tabs.items[0].eql(tab_a));
    try std.testing.expect(window.active_tab.?.eql(tab_a));
}

test "closing the only tab of a window opened before another closes that window" {
    var state = model.ShellState.init(std.testing.allocator);
    defer state.deinit();

    var reduction = try apply(&state, .create_window);
    reduction.deinit(std.testing.allocator);
    const first_window = state.focused_window.?;
    const first_tab = state.window(first_window).?.tabs.items[0];
    reduction = try apply(&state, .create_window);
    reduction.deinit(std.testing.allocator);
    const second_window = state.focused_window.?;

    // The first window's tab is not the last one in `state.tabs`, so closing
    // it moves the second window's tab into its slot. Before the fix that
    // closed the second window and left the first holding a freed tab, which
    // `validate` rejects (`MissingTab`): the caption X of the first of two
    // windows did nothing.
    reduction = try apply(&state, .{ .close_tab = first_tab });
    reduction.deinit(std.testing.allocator);
    try state.validate();
    try std.testing.expect(state.window(first_window) == null);
    try std.testing.expect(state.window(second_window) != null);
    try std.testing.expect(state.focused_window.?.eql(second_window));
}

test "discarding the undo tab of a window opened before another removes that window" {
    var state = model.ShellState.init(std.testing.allocator);
    defer state.deinit();

    var reduction = try apply(&state, .create_window);
    reduction.deinit(std.testing.allocator);
    const first_window = state.focused_window.?;
    const first_tab = state.window(first_window).?.tabs.items[0];
    reduction = try apply(&state, .create_window);
    reduction.deinit(std.testing.allocator);
    const second_window = state.focused_window.?;

    // `close_tab:this` on the first window's only tab keeps it for undo, and
    // its expiry discards it, removing the now empty first window, which is
    // not the last one in `state.windows`.
    reduction = try apply(&state, .{ .detach_tab = first_tab });
    reduction.deinit(std.testing.allocator);
    try state.validate();
    reduction = try apply(&state, .{ .discard_detached_tab = first_tab });
    reduction.deinit(std.testing.allocator);
    try state.validate();
    try std.testing.expect(state.window(first_window) == null);
    try std.testing.expect(state.window(second_window) != null);
}

test "a tab moved to a new window keeps its panes and IDs, and the window it left fronts its neighbour" {
    var state = model.ShellState.init(std.testing.allocator);
    defer state.deinit();

    var reduction = try apply(&state, .create_window);
    reduction.deinit(std.testing.allocator);
    const source_id = state.focused_window.?;
    reduction = try apply(&state, .{ .create_tab = .{ .window = source_id } });
    reduction.deinit(std.testing.allocator);
    reduction = try apply(&state, .{ .create_tab = .{ .window = source_id } });
    reduction.deinit(std.testing.allocator);
    const tab_a = state.window(source_id).?.tabs.items[0];
    const tab_b = state.window(source_id).?.tabs.items[1];
    const tab_c = state.window(source_id).?.tabs.items[2];
    // B, in front, splits: the move takes both panes and the split.
    reduction = try apply(&state, .{ .focus_tab = tab_b });
    reduction.deinit(std.testing.allocator);
    const first_pane = state.tab(tab_b).?.focused_pane;
    reduction = try apply(&state, .{ .split_pane = .{ .pane = first_pane, .direction = .right } });
    reduction.deinit(std.testing.allocator);
    const second_pane = state.tab(tab_b).?.focused_pane;
    const root = state.tab(tab_b).?.root;
    const panes_before = state.panes.items.len;
    const nodes_before = state.nodes.items.len;

    reduction = try apply(&state, .{ .move_tab_to_window = .{ .tab = tab_b } });
    defer reduction.deinit(std.testing.allocator);
    try state.validate();

    const created = reduction.effects.items[0].create_window;
    try std.testing.expect(!created.eql(source_id));
    const target = state.window(created).?;
    try std.testing.expectEqual(@as(usize, 1), target.tabs.items.len);
    try std.testing.expect(target.tabs.items[0].eql(tab_b));
    try std.testing.expect(target.active_tab.?.eql(tab_b));
    try std.testing.expect(state.focused_window.?.eql(created));
    // The same tab, root, panes and focus: nothing is made again.
    const moved = state.tab(tab_b).?;
    try std.testing.expect(moved.window.eql(created));
    try std.testing.expect(moved.root.eql(root));
    try std.testing.expect(moved.focused_pane.eql(second_pane));
    try std.testing.expect(state.pane(first_pane).?.tab.eql(tab_b));
    try std.testing.expectEqual(panes_before, state.panes.items.len);
    try std.testing.expectEqual(nodes_before, state.nodes.items.len);
    // The source keeps A and C, and C, beside B, comes to the front.
    const source = state.window(source_id).?;
    try std.testing.expectEqual(@as(usize, 2), source.tabs.items.len);
    try std.testing.expect(source.tabs.items[0].eql(tab_a));
    try std.testing.expect(source.tabs.items[1].eql(tab_c));
    try std.testing.expect(source.active_tab.?.eql(tab_c));
    // Native focus follows the moved tab's focused pane; the session saves.
    try std.testing.expect(reduction.effects.items[1].focus_surface.eql(second_pane));
    try std.testing.expect(reduction.effects.items[2] == .persist_session);
}

test "a tab moved into another window lands at its index, in front, and the emptied window goes" {
    var state = model.ShellState.init(std.testing.allocator);
    defer state.deinit();

    var reduction = try apply(&state, .create_window);
    reduction.deinit(std.testing.allocator);
    const first_id = state.focused_window.?;
    const lone = state.window(first_id).?.tabs.items[0];
    reduction = try apply(&state, .create_window);
    reduction.deinit(std.testing.allocator);
    const second_id = state.focused_window.?;
    reduction = try apply(&state, .{ .create_tab = .{ .window = second_id } });
    reduction.deinit(std.testing.allocator);
    const x = state.window(second_id).?.tabs.items[0];
    const y = state.window(second_id).?.tabs.items[1];

    // The first window's only tab, between X and Y. The first window is not
    // the last one in `state.windows`, so its removal moves another into its
    // slot (the aliasing trap the scalar copies guard against).
    reduction = try apply(&state, .{ .move_tab_to_window = .{ .tab = lone, .window = second_id, .index = 1 } });
    defer reduction.deinit(std.testing.allocator);
    try state.validate();
    try std.testing.expect(state.window(first_id) == null);
    try std.testing.expectEqual(@as(usize, 1), state.windows.items.len);
    const target = state.window(second_id).?;
    try std.testing.expectEqual(@as(usize, 3), target.tabs.items.len);
    try std.testing.expect(target.tabs.items[0].eql(x));
    try std.testing.expect(target.tabs.items[1].eql(lone));
    try std.testing.expect(target.tabs.items[2].eql(y));
    try std.testing.expect(target.active_tab.?.eql(lone));
    try std.testing.expect(state.focused_window.?.eql(second_id));
    try std.testing.expect(reduction.effects.items[0] == .focus_surface);
}

test "moving a tab is refused into its own window, while a transfer names it, and for a tab kept for undo" {
    var state = model.ShellState.init(std.testing.allocator);
    defer state.deinit();

    var reduction = try apply(&state, .create_window);
    reduction.deinit(std.testing.allocator);
    const window_id = state.focused_window.?;
    reduction = try apply(&state, .{ .create_tab = .{ .window = window_id } });
    reduction.deinit(std.testing.allocator);
    const first = state.window(window_id).?.tabs.items[0];
    const second = state.window(window_id).?.tabs.items[1];

    try std.testing.expectError(error.SameWindow, apply(&state, .{ .move_tab_to_window = .{ .tab = first, .window = window_id } }));

    // A tab dragged into a split of another: the transfer's undo would cross
    // windows.
    const target_pane = state.tab(second).?.focused_pane;
    reduction = try apply(&state, .{ .transfer_subtree = .{
        .source_root = state.tab(first).?.root,
        .target_pane = target_pane,
        .direction = .right,
    } });
    reduction.deinit(std.testing.allocator);
    try std.testing.expectError(error.InvalidTransfer, apply(&state, .{ .move_tab_to_window = .{ .tab = second } }));
    try state.validate();

    // A tab kept for undo is no live tab.
    var other = model.ShellState.init(std.testing.allocator);
    defer other.deinit();
    reduction = try apply(&other, .create_window);
    reduction.deinit(std.testing.allocator);
    const other_window = other.focused_window.?;
    reduction = try apply(&other, .{ .create_tab = .{ .window = other_window } });
    reduction.deinit(std.testing.allocator);
    const kept = other.window(other_window).?.tabs.items[0];
    reduction = try apply(&other, .{ .detach_tab = kept });
    reduction.deinit(std.testing.allocator);
    try std.testing.expectError(error.StaleId, apply(&other, .{ .move_tab_to_window = .{ .tab = kept } }));
    try other.validate();
}

test "a window that keeps a tab for undo stays, with no live tab, when its last live tab moves out" {
    var state = model.ShellState.init(std.testing.allocator);
    defer state.deinit();

    var reduction = try apply(&state, .create_window);
    reduction.deinit(std.testing.allocator);
    const source_id = state.focused_window.?;
    reduction = try apply(&state, .{ .create_tab = .{ .window = source_id } });
    reduction.deinit(std.testing.allocator);
    const kept = state.window(source_id).?.tabs.items[0];
    const moving = state.window(source_id).?.tabs.items[1];
    reduction = try apply(&state, .{ .detach_tab = kept });
    reduction.deinit(std.testing.allocator);

    reduction = try apply(&state, .{ .move_tab_to_window = .{ .tab = moving } });
    defer reduction.deinit(std.testing.allocator);
    try state.validate();
    const source = state.window(source_id).?;
    try std.testing.expectEqual(@as(usize, 0), source.tabs.items.len);
    try std.testing.expect(source.active_tab == null);
    try std.testing.expectEqual(@as(usize, 1), source.retained_tabs.items.len);
    try std.testing.expectEqual(@as(usize, 2), state.windows.items.len);
}

test "a move that runs out of memory at any step leaves the model as it was" {
    var state = model.ShellState.init(std.testing.allocator);
    defer state.deinit();
    var reduction = try apply(&state, .create_window);
    reduction.deinit(std.testing.allocator);
    const first_id = state.focused_window.?;
    const lone = state.window(first_id).?.tabs.items[0];
    reduction = try apply(&state, .create_window);
    reduction.deinit(std.testing.allocator);
    const second_id = state.focused_window.?;

    // To a new window, and into the other window, which empties the first.
    const moves = [_]intent_mod.Intent{
        .{ .move_tab_to_window = .{ .tab = lone } },
        .{ .move_tab_to_window = .{ .tab = lone, .window = second_id } },
    };
    for (moves) |move| {
        var fail_index: usize = 0;
        while (fail_index < 64) : (fail_index += 1) {
            var candidate = try state.clone();
            defer candidate.deinit();
            var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
            candidate.allocator = failing.allocator();
            const result = apply(&candidate, move);
            candidate.allocator = std.testing.allocator;
            if (result) |done| {
                var finished = done;
                finished.deinit(std.testing.allocator);
                try candidate.validate();
                break;
            } else |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                try candidate.validate();
                try std.testing.expectEqual(@as(usize, 2), candidate.windows.items.len);
                try std.testing.expect(candidate.tab(lone).?.window.eql(first_id));
                try std.testing.expect(candidate.focused_window.?.eql(state.focused_window.?));
            }
        } else return error.TestMoveNeverSucceeded;
    }
}

/// A window whose front tab is split [first | (second / third)], for the
/// `swap_panes` tests.
const SwapTestTab = struct {
    window: model.WindowId,
    tab: model.TabId,
    first: model.PaneId,
    second: model.PaneId,
    third: model.PaneId,

    fn init(state: *model.ShellState) !SwapTestTab {
        try applyForTest(state, .create_window);
        const window = state.focused_window.?;
        const tab = state.window(window).?.active_tab.?;
        const first = state.tab(tab).?.focused_pane;
        try applyForTest(state, .{ .split_pane = .{ .pane = first, .direction = .right, .ratio = 0.375 } });
        const second = state.tab(tab).?.focused_pane;
        try applyForTest(state, .{ .split_pane = .{ .pane = second, .direction = .down, .ratio = 0.75 } });
        return .{ .window = window, .tab = tab, .first = first, .second = second, .third = state.tab(tab).?.focused_pane };
    }

    /// The panes of the tab from left to right and top to bottom, the splits
    /// checked against how `init` made them.
    fn expectPanes(self: SwapTestTab, state: *model.ShellState, panes: [3]model.PaneId) !void {
        try state.validate();
        const root = state.node(state.tab(self.tab).?.root).?.value.split;
        try std.testing.expectEqual(model.Axis.horizontal, root.axis);
        try std.testing.expectEqual(@as(f32, 0.375), root.ratio);
        const nested = state.node(root.second).?.value.split;
        try std.testing.expectEqual(model.Axis.vertical, nested.axis);
        try std.testing.expectEqual(@as(f32, 0.75), nested.ratio);
        try std.testing.expect(state.node(root.first).?.value.pane.eql(panes[0]));
        try std.testing.expect(state.node(nested.first).?.value.pane.eql(panes[1]));
        try std.testing.expect(state.node(nested.second).?.value.pane.eql(panes[2]));
    }
};

fn applyForTest(state: *model.ShellState, intent: Intent) !void {
    var reduction = try apply(state, intent);
    reduction.deinit(std.testing.allocator);
}

test "swapping two panes trades their places across a nested split and keeps the splits, ratios and focus" {
    var state = model.ShellState.init(std.testing.allocator);
    defer state.deinit();
    const t = try SwapTestTab.init(&state);
    try applyForTest(&state, .{ .focus_pane = t.first });

    var reduction = try apply(&state, .{ .swap_panes = .{ .first = t.first, .second = t.third } });
    defer reduction.deinit(std.testing.allocator);
    try t.expectPanes(&state, .{ t.third, t.second, t.first });
    try std.testing.expect(state.tab(t.tab).?.focused_pane.eql(t.first));
    try std.testing.expectEqualSlices(Effect, &.{.persist_session}, reduction.effects.items);

    // The same swap again puts them back, whichever pane is named first.
    try applyForTest(&state, .{ .swap_panes = .{ .first = t.third, .second = t.first } });
    try t.expectPanes(&state, .{ t.first, t.second, t.third });
    try std.testing.expect(state.tab(t.tab).?.focused_pane.eql(t.first));
}

test "swapping a pane with itself changes nothing, and with a pane that is not in its live tab is refused" {
    var state = model.ShellState.init(std.testing.allocator);
    defer state.deinit();
    const t = try SwapTestTab.init(&state);
    const panes = [3]model.PaneId{ t.first, t.second, t.third };

    var same = try apply(&state, .{ .swap_panes = .{ .first = t.second, .second = t.second } });
    defer same.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), same.effects.items.len);
    try t.expectPanes(&state, panes);

    // A pane of another tab, either way round.
    try applyForTest(&state, .{ .create_tab = .{ .window = t.window } });
    const elsewhere = state.tab(state.window(t.window).?.active_tab.?).?.focused_pane;
    // A pane that closed.
    try applyForTest(&state, .{ .split_pane = .{ .pane = elsewhere, .direction = .right } });
    const closed = state.tab(state.window(t.window).?.active_tab.?).?.focused_pane;
    try applyForTest(&state, .{ .close_pane = closed });
    for ([_]model.PaneId{ elsewhere, closed }) |other| {
        try std.testing.expectError(error.StaleId, apply(&state, .{ .swap_panes = .{ .first = t.first, .second = other } }));
        try std.testing.expectError(error.StaleId, apply(&state, .{ .swap_panes = .{ .first = other, .second = t.first } }));
        try t.expectPanes(&state, panes);
    }

    // The panes of a tab kept for undo: the undo puts the tab back as it
    // closed.
    try applyForTest(&state, .{ .detach_tab = t.tab });
    try std.testing.expectError(error.StaleId, apply(&state, .{ .swap_panes = .{ .first = t.first, .second = t.second } }));
    try t.expectPanes(&state, panes);
}

test "a pane swap that runs out of memory leaves the model as it was" {
    var state = model.ShellState.init(std.testing.allocator);
    defer state.deinit();
    const t = try SwapTestTab.init(&state);

    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    state.allocator = failing.allocator();
    const result = apply(&state, .{ .swap_panes = .{ .first = t.first, .second = t.second } });
    state.allocator = std.testing.allocator;
    try std.testing.expectError(error.OutOfMemory, result);
    try t.expectPanes(&state, .{ t.first, t.second, t.third });
}
