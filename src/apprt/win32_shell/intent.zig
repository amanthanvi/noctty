const model = @import("model.zig");

pub const Intent = union(enum) {
    create_window,
    close_window: model.WindowId,
    create_tab: struct {
        window: model.WindowId,
        /// Where the tab goes in the window's order, as the native strip
        /// inserts it (`window-new-tab-position`); null appends.
        index: ?usize = null,
    },
    close_tab: model.TabId,
    detach_tab: model.TabId,
    restore_tab: struct {
        tab: model.TabId,
        index: usize,
        /// Bring the tab to the front, as when the tab that closed was in
        /// front. A tab that closed behind the front one comes back behind
        /// it. A window with no tab in front always gets the restored one.
        activate: bool = true,
    },
    discard_detached_tab: model.TabId,
    /// A live tab leaves its window for another one, or for a new window
    /// when `window` is null, with its panes, nodes and IDs: nothing in it
    /// restarts. It comes to the front of the window it joins, which becomes
    /// the focused window. The window it left gives the front to the tab
    /// beside it, as a close does, and goes when nothing is left in it (no
    /// tab, none kept for undo). Transfer history naming the tab must be gone
    /// first: a transfer's undo would cross windows.
    move_tab_to_window: struct {
        tab: model.TabId,
        window: ?model.WindowId = null,
        /// Where the tab goes in the window it joins; null appends.
        index: ?usize = null,
    },
    reorder_tab: struct {
        tab: model.TabId,
        index: usize,
    },
    swap_panes: struct {
        first: model.PaneId,
        second: model.PaneId,
    },
    split_pane: struct {
        pane: model.PaneId,
        direction: model.Direction,
        ratio: f32 = 0.5,
    },
    /// Graft `source_root` (or its whole tab when it is the tab root) at the
    /// target pane. Existing pane/node identities are retained.
    transfer_subtree: struct {
        source_root: model.NodeId,
        target_pane: model.PaneId,
        direction: model.Direction,
        ratio: f32 = 0.5,
    },
    /// Exact history toggle for a prior transfer. `applied=false` is undo;
    /// `applied=true` is redo. The durable record is keyed by source_root.
    set_transfer_applied: struct {
        source_root: model.NodeId,
        applied: bool,
    },
    /// Expire transfer history. Applied whole-tab transfers release only the
    /// empty retained Tab/Window shell; moved Pane/Node IDs stay target-owned.
    discard_transfer: model.NodeId,
    close_pane: model.PaneId,
    /// Undo of a split: the pane leaves its tab as `close_pane` would, but
    /// its window retains its ID for redo instead of releasing it.
    detach_pane: model.PaneId,
    /// Redo of a split: a pane `detach_pane` retained splits `at` again on
    /// the `direction` side, in half, with its own ID.
    restore_pane: struct {
        pane: model.PaneId,
        at: model.PaneId,
        direction: model.Direction,
    },
    /// Expire the redo that retained `pane`: its ID is released.
    discard_detached_pane: model.PaneId,
    focus_window: model.WindowId,
    focus_tab: model.TabId,
    focus_pane: model.PaneId,
};
