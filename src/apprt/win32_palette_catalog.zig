//! Production adapter between Ghostty action snapshots and the universal
//! Win32 palette ranker.
//!
//! The catalog borrows all display and payload strings. Callers own parallel
//! item/payload storage and must keep source data alive until the catalog is
//! reset. No HWND or terminal Surface references are retained.

const std = @import("std");
const universal = @import("win32_universal_palette.zig");

pub const Kind = universal.Kind;
pub const Item = universal.Item;
pub const Ranked = universal.Ranked;
pub const RankOptions = universal.Options;

pub const TransferDirection = enum { left, right, up, down };

pub const TabTransfer = struct {
    source_tab: u64,
    target_pane: u64,
    direction: TransferDirection,
};

pub const ActionPayload = struct {
    snapshot_index: ?usize = null,
    /// Canonical binding-action text accepted by the existing dispatcher.
    action: []const u8 = "",
    /// Built-in shell transaction that has no Ghostty binding-action syntax.
    tab_transfer: ?TabTransfer = null,
};

/// Closed, reviewed destinations. Runtime integration must map these values to
/// native UI or known documentation URLs; no catalog string is executable.
pub const HelpTarget = enum {
    keyboard_shortcuts,
    settings,
    configuration,
    config_problems,
    troubleshooting,
    diagnostics,
    accessibility,
};

pub const ThemeEntry = struct {
    /// Installed theme name from a caller-owned snapshot.
    name: []const u8,
    /// Optional bounded label for display. Identity and invocation always use
    /// the exact `name` above.
    display_name: ?[]const u8 = null,
    description: []const u8 = "Theme",
    enabled: bool = true,
    disabled_reason: ?[]const u8 = null,
};

pub const Payload = union(Kind) {
    action: ActionPayload,
    tab: u64,
    pane: u64,
    profile: []const u8,
    setting: []const u8,
    theme: []const u8,
    help: HelpTarget,
    /// Always resolved against a current action snapshot before dispatch.
    /// This is action MRU, never arbitrary shell command history.
    recent_command: ActionPayload,
    layout: []const u8,
};

pub const Descriptor = struct {
    item: Item,
    payload: Payload,
};

pub const Error = error{
    StorageLengthMismatch,
    StorageTooSmall,
    SnapshotLengthMismatch,
    DuplicateStableId,
    PayloadKindMismatch,
    DisabledReasonMissing,
    InvalidShortcut,
};

pub const reviewed_help = [_]struct {
    target: HelpTarget,
    title: []const u8,
    description: []const u8,
    keywords: []const u8,
}{
    .{ .target = .keyboard_shortcuts, .title = "Keyboard shortcuts", .description = "Review keyboard navigation and bindings", .keywords = "keys keybindings commands" },
    .{ .target = .settings, .title = "Open settings", .description = "Configure noctty", .keywords = "preferences options" },
    .{ .target = .configuration, .title = "Configuration guide", .description = "Learn the noctty configuration format", .keywords = "config file syntax" },
    .{ .target = .config_problems, .title = "Config problems", .description = "Show what noctty could not use from the config file", .keywords = "errors invalid unknown key theme font diagnostics validate" },
    .{ .target = .troubleshooting, .title = "Troubleshooting", .description = "Resolve common terminal problems", .keywords = "help repair support" },
    .{ .target = .diagnostics, .title = "Export diagnostics", .description = "Create a local redacted diagnostic bundle", .keywords = "logs debug bundle" },
    .{ .target = .accessibility, .title = "Accessibility", .description = "Keyboard, screen reader, contrast, and motion guidance", .keywords = "narrator nvda contrast reduced motion" },
};

/// Caller-owned, allocation-free palette catalog. `items()` is directly
/// consumable by the universal ranker; payloads remain parallel and are
/// checked against ranked stable IDs before dispatch.
pub const Catalog = struct {
    item_storage: []Item,
    payload_storage: []Payload,
    count: usize = 0,

    pub fn init(item_storage: []Item, payload_storage: []Payload) Error!Catalog {
        if (item_storage.len != payload_storage.len) return error.StorageLengthMismatch;
        return .{
            .item_storage = item_storage,
            .payload_storage = payload_storage,
        };
    }

    pub fn reset(self: *Catalog) void {
        self.count = 0;
    }

    pub fn capacity(self: *const Catalog) usize {
        return self.item_storage.len;
    }

    pub fn items(self: *const Catalog) []const Item {
        return self.item_storage[0..self.count];
    }

    pub fn append(self: *Catalog, descriptor: Descriptor) Error!void {
        try validateDescriptor(descriptor);
        if (self.count == self.item_storage.len) return error.StorageTooSmall;
        if (self.containsId(descriptor.item.id)) return error.DuplicateStableId;
        self.item_storage[self.count] = descriptor.item;
        self.payload_storage[self.count] = descriptor.payload;
        self.count += 1;
    }

    /// Append an existing `win32_palette.Snapshot` without coupling this module
    /// to the legacy `zf` matcher. The generic contract is the snapshot's
    /// `commands` and `cvals` fields; strings remain borrowed.
    pub fn appendActionSnapshot(self: *Catalog, snapshot: anytype) Error!void {
        if (snapshot.commands.len != snapshot.cvals.len) return error.SnapshotLengthMismatch;
        if (snapshot.commands.len > self.item_storage.len - self.count) return error.StorageTooSmall;

        // Preflight the complete batch so errors never leave a partial catalog.
        for (snapshot.commands, snapshot.cvals, 0..) |command, cval, index| {
            const action = std.mem.span(cval.action);
            if (!listsAction(action)) continue;
            const id = actionStableId(command.title, action);
            if (self.containsId(id)) return error.DuplicateStableId;
            var previous: usize = 0;
            while (previous < index) : (previous += 1) {
                const previous_action = std.mem.span(snapshot.cvals[previous].action);
                if (!listsAction(previous_action)) continue;
                if (actionStableId(snapshot.commands[previous].title, previous_action).eql(id)) {
                    return error.DuplicateStableId;
                }
            }
        }

        // A command left out leaves no row, so a row's catalog index is not
        // its snapshot index past it: the payload carries the snapshot's.
        for (snapshot.commands, snapshot.cvals, 0..) |command, cval, index| {
            const action = std.mem.span(cval.action);
            if (!listsAction(action)) continue;
            const descriptor: Descriptor = .{
                .item = .{
                    .id = actionStableId(command.title, action),
                    .title = command.title,
                    .subtitle = command.description,
                    .keywords = action,
                    .destructive = actionIsDestructive(action),
                },
                .payload = .{ .action = .{
                    .snapshot_index = index,
                    .action = action,
                } },
            };
            // Capacity, uniqueness, and descriptor shape were preflighted.
            self.item_storage[self.count] = descriptor.item;
            self.payload_storage[self.count] = descriptor.payload;
            self.count += 1;
        }
    }

    /// Append a caller-supplied snapshot of themes that are actually installed
    /// and selectable. All strings are borrowed until reset; callers must keep
    /// the snapshot backing storage alive through rank, paint, UIA, and invoke.
    pub fn appendThemes(self: *Catalog, themes: []const ThemeEntry) Error!void {
        _ = try self.appendThemesBounded(themes, themes.len);
    }

    /// Append at most `limit` themes. The accepted prefix is still
    /// transactional: validation/capacity errors leave the catalog unchanged.
    /// This lets production expose a deterministic installed-theme subset when
    /// the machine has more themes than the fixed palette storage can hold.
    pub fn appendThemesBounded(self: *Catalog, themes: []const ThemeEntry, limit: usize) Error!usize {
        const selected_len = @min(themes.len, limit);
        const selected = themes[0..selected_len];
        if (selected.len == 0) return 0;
        if (selected.len > self.item_storage.len - self.count) return error.StorageTooSmall;
        // Stage rows beyond count so each name is hashed once. Keep
        // staged rows out of lookups until the whole prefix succeeds.
        for (selected, self.count..) |theme, index| {
            const id = stableStringId(.theme, theme.name);
            if (self.containsId(id)) return error.DuplicateStableId;
            if (!theme.enabled and (theme.disabled_reason == null or theme.disabled_reason.?.len == 0)) {
                return error.DisabledReasonMissing;
            }
            for (self.item_storage[self.count..index]) |previous| {
                if (previous.id.eql(id)) return error.DuplicateStableId;
            }
            self.item_storage[index] = .{
                .id = id,
                .title = theme.display_name orelse theme.name,
                .subtitle = theme.description,
                .keywords = "theme appearance colors",
                .enabled = theme.enabled,
                .disabled_reason = theme.disabled_reason,
            };
            self.payload_storage[index] = .{ .theme = theme.name };
        }
        self.count += selected.len;
        return selected.len;
    }

    /// Append the built-in reviewed help surface. Titles and targets have
    /// static lifetime and cannot encode arbitrary URLs or commands.
    pub fn appendReviewedHelp(self: *Catalog) Error!void {
        if (reviewed_help.len > self.item_storage.len - self.count) return error.StorageTooSmall;
        for (reviewed_help) |entry| {
            if (self.containsId(stableStringId(.help, @tagName(entry.target)))) {
                return error.DuplicateStableId;
            }
        }
        for (reviewed_help) |entry| {
            self.item_storage[self.count] = .{
                .id = stableStringId(.help, @tagName(entry.target)),
                .title = entry.title,
                .subtitle = entry.description,
                .keywords = entry.keywords,
            };
            self.payload_storage[self.count] = .{ .help = entry.target };
            self.count += 1;
        }
    }

    /// Append action MRU entries only when each string exactly matches the
    /// current reviewed palette action snapshot. Unknown/stale history is
    /// ignored; it is never interpreted as a shell command.
    pub fn appendRecentActionMru(
        self: *Catalog,
        snapshot: anytype,
        newest_first: []const []const u8,
    ) Error!void {
        if (snapshot.commands.len != snapshot.cvals.len) return error.SnapshotLengthMismatch;
        var accepted: usize = 0;
        for (newest_first, 0..) |action, mru_index| {
            const snapshot_index = findAction(snapshot, action) orelse continue;
            _ = snapshot_index;
            if (seenRecentBefore(newest_first[0..mru_index], action)) continue;
            const id = stableStringId(.recent_command, action);
            if (self.containsId(id)) return error.DuplicateStableId;
            accepted += 1;
        }
        if (accepted > self.item_storage.len - self.count) return error.StorageTooSmall;

        for (newest_first, 0..) |action, mru_index| {
            const snapshot_index = findAction(snapshot, action) orelse continue;
            if (seenRecentBefore(newest_first[0..mru_index], action)) continue;
            self.item_storage[self.count] = .{
                .id = stableStringId(.recent_command, action),
                .title = snapshot.commands[snapshot_index].title,
                .subtitle = "Recent action",
                .keywords = action,
                .recency = .{
                    .mru_rank = @intCast(@min(mru_index, std.math.maxInt(u16))),
                },
            };
            self.payload_storage[self.count] = .{ .recent_command = .{
                .snapshot_index = snapshot_index,
                .action = std.mem.span(snapshot.cvals[snapshot_index].action),
            } };
            self.count += 1;
        }
    }

    pub fn rank(
        self: *const Catalog,
        query: []const u8,
        options: RankOptions,
        output: []Ranked,
    ) []Ranked {
        return universal.rank(self.items(), query, options, output);
    }

    /// Resolve a result from the current catalog. The ID comparison rejects a
    /// ranked result retained across reset/rebuild even when its index is valid.
    pub fn payloadFor(self: *const Catalog, result: Ranked) ?Payload {
        if (result.index >= self.count) return null;
        if (!self.item_storage[result.index].id.eql(result.id)) return null;
        return self.payload_storage[result.index];
    }

    pub fn descriptorFor(self: *const Catalog, result: Ranked) ?Descriptor {
        const payload = self.payloadFor(result) orelse return null;
        return .{
            .item = self.item_storage[result.index],
            .payload = payload,
        };
    }

    pub fn payloadById(self: *const Catalog, id: universal.StableId) ?Payload {
        for (self.items(), 0..) |item, index| {
            if (item.id.eql(id)) return self.payload_storage[index];
        }
        return null;
    }

    fn containsId(self: *const Catalog, id: universal.StableId) bool {
        return self.payloadById(id) != null;
    }
};

/// Whether the Win32 palette lists a command whose action text is `action`
/// (`Command.C.action`). Upstream 1.4 lists `open_config:new_window` ("Open
/// Config in New Terminal Window", the config in $EDITOR or $VISUAL in a new
/// terminal window), a GTK-only behaviour: Win32's `.open_config` handler
/// ignores the parameter and opens Settings, so that row would only repeat
/// the `open_config` row. The palette leaves it out, a recent action of it
/// too; a keybind to `open_config:new_window` still parses and opens what
/// `open_config` opens.
pub fn listsAction(action: []const u8) bool {
    return !std.mem.eql(u8, action, "open_config:new_window");
}

pub fn actionStableId(title: []const u8, action: []const u8) universal.StableId {
    const title_hash = std.hash.Wyhash.hash(0x7769_6e67_686f_7374, title);
    return .{
        .kind = .action,
        .value = std.hash.Wyhash.hash(title_hash, action),
    };
}

pub fn stableStringId(kind: Kind, key: []const u8) universal.StableId {
    return .{
        .kind = kind,
        .value = std.hash.Wyhash.hash(
            @as(u64, 0x7061_6c65_7474_6500) + @backingInt(kind),
            key,
        ),
    };
}

pub fn actionIsDestructive(action: []const u8) bool {
    const destructive = [_][]const u8{
        "close_window",
        "close_tab",
        "close_surface",
        "quit",
        "reset",
        "clear_screen",
    };
    for (destructive) |prefix| {
        if (std.mem.startsWith(u8, action, prefix) and
            (action.len == prefix.len or action[prefix.len] == ':')) return true;
    }
    return false;
}

fn validateDescriptor(descriptor: Descriptor) Error!void {
    if (std.meta.activeTag(descriptor.payload) != descriptor.item.id.kind) {
        return error.PayloadKindMismatch;
    }
    if (!descriptor.item.enabled) {
        const reason = descriptor.item.disabled_reason orelse return error.DisabledReasonMissing;
        if (reason.len == 0) return error.DisabledReasonMissing;
    }
    if (descriptor.item.shortcut) |shortcut| {
        if (shortcut.chord_count == 0 or shortcut.label.len == 0) return error.InvalidShortcut;
    }
}

fn findAction(snapshot: anytype, action: []const u8) ?usize {
    if (!listsAction(action)) return null;
    for (snapshot.cvals, 0..) |cval, index| {
        if (std.mem.eql(u8, std.mem.span(cval.action), action)) return index;
    }
    return null;
}

fn seenRecentBefore(previous: []const []const u8, action: []const u8) bool {
    for (previous) |value| {
        if (std.mem.eql(u8, value, action)) return true;
    }
    return false;
}

const FakeCommand = struct {
    title: []const u8,
    description: []const u8 = "",
};

const FakeCval = struct {
    action: [*:0]const u8,
};

test "action snapshot and blended targets share one ranked catalog" {
    const commands = [_]FakeCommand{
        .{ .title = "New Tab", .description = "Open a terminal tab" },
        .{ .title = "Close Tab", .description = "Close the active tab" },
    };
    const cvals = [_]FakeCval{
        .{ .action = "new_tab" },
        .{ .action = "close_tab" },
    };
    const snapshot = .{ .commands = &commands, .cvals = &cvals };
    var item_storage: [8]Item = undefined;
    var payload_storage: [8]Payload = undefined;
    var catalog = try Catalog.init(&item_storage, &payload_storage);
    try catalog.appendActionSnapshot(snapshot);
    try catalog.append(.{
        .item = .{
            .id = .{ .kind = .tab, .value = 42 },
            .title = "Build server",
            .subtitle = "PowerShell",
            .recency = .{ .mru_rank = 0 },
        },
        .payload = .{ .tab = 42 },
    });
    try catalog.append(.{
        .item = .{
            .id = stableStringId(.theme, "Noctty Dark"),
            .title = "Noctty Dark",
            .keywords = "appearance",
        },
        .payload = .{ .theme = "Noctty Dark" },
    });

    var ranked_storage: [8]Ranked = undefined;
    const action_results = catalog.rank("new tab", .{}, &ranked_storage);
    try std.testing.expect(action_results.len > 0);
    const action = catalog.payloadFor(action_results[0]).?.action;
    try std.testing.expectEqualStrings("new_tab", action.action);
    try std.testing.expectEqual(@as(?usize, 0), action.snapshot_index);

    const tab_results = catalog.rank("@build", .{}, &ranked_storage);
    try std.testing.expectEqual(@as(usize, 1), tab_results.len);
    try std.testing.expectEqual(@as(u64, 42), catalog.payloadFor(tab_results[0]).?.tab);

    const theme_results = catalog.rank("%appearance", .{}, &ranked_storage);
    try std.testing.expectEqualStrings("Noctty Dark", catalog.payloadFor(theme_results[0]).?.theme);
}

test "snapshot append is transactional on duplicate IDs" {
    const commands = [_]FakeCommand{
        .{ .title = "New Tab" },
        .{ .title = "New Tab" },
    };
    const cvals = [_]FakeCval{
        .{ .action = "new_tab" },
        .{ .action = "new_tab" },
    };
    var item_storage: [4]Item = undefined;
    var payload_storage: [4]Payload = undefined;
    var catalog = try Catalog.init(&item_storage, &payload_storage);
    try std.testing.expectError(
        error.DuplicateStableId,
        catalog.appendActionSnapshot(.{ .commands = &commands, .cvals = &cvals }),
    );
    try std.testing.expectEqual(@as(usize, 0), catalog.items().len);
}

test "descriptor validation and stale ranked results fail closed" {
    var item_storage: [2]Item = undefined;
    var payload_storage: [2]Payload = undefined;
    var catalog = try Catalog.init(&item_storage, &payload_storage);
    try std.testing.expectError(error.PayloadKindMismatch, catalog.append(.{
        .item = .{ .id = .{ .kind = .pane, .value = 1 }, .title = "Pane" },
        .payload = .{ .tab = 1 },
    }));
    try std.testing.expectError(error.DisabledReasonMissing, catalog.append(.{
        .item = .{
            .id = .{ .kind = .setting, .value = 2 },
            .title = "Managed setting",
            .enabled = false,
        },
        .payload = .{ .setting = "managed-setting" },
    }));

    try catalog.append(.{
        .item = .{ .id = .{ .kind = .pane, .value = 1 }, .title = "Pane" },
        .payload = .{ .pane = 1 },
    });
    var ranked_storage: [1]Ranked = undefined;
    const stale = catalog.rank("pane", .{}, &ranked_storage)[0];
    catalog.reset();
    try catalog.append(.{
        .item = .{ .id = .{ .kind = .pane, .value = 2 }, .title = "Pane" },
        .payload = .{ .pane = 2 },
    });
    try std.testing.expectEqual(@as(?Payload, null), catalog.payloadFor(stale));
}

test "installed theme snapshot and reviewed help produce typed payloads" {
    const themes = [_]ThemeEntry{
        .{ .name = "Noctty Dark", .description = "Dark built-in theme" },
        .{ .name = "Managed Light", .enabled = false, .disabled_reason = "Managed by policy" },
    };
    var item_storage: [16]Item = undefined;
    var payload_storage: [16]Payload = undefined;
    var catalog = try Catalog.init(&item_storage, &payload_storage);
    try catalog.appendThemes(&themes);
    try catalog.appendReviewedHelp();

    var ranked_storage: [16]Ranked = undefined;
    const theme_results = catalog.rank("%dark", .{}, &ranked_storage);
    try std.testing.expectEqualStrings("Noctty Dark", catalog.payloadFor(theme_results[0]).?.theme);
    const help_results = catalog.rank("?keyboard", .{}, &ranked_storage);
    try std.testing.expectEqual(HelpTarget.keyboard_shortcuts, catalog.payloadFor(help_results[0]).?.help);
    // The way to the problems the banner counts is a typed row.
    const problem_results = catalog.rank("?config problems", .{}, &ranked_storage);
    try std.testing.expect(problem_results.len > 0);
    try std.testing.expectEqual(HelpTarget.config_problems, catalog.payloadFor(problem_results[0]).?.help);
}

test "theme display labels do not truncate identity or invocation payloads" {
    const exact_name = "A theme name long enough to require a separately bounded display label";
    const themes = [_]ThemeEntry{.{
        .name = exact_name,
        .display_name = exact_name[0..16],
    }};
    var item_storage: [1]Item = undefined;
    var payload_storage: [1]Payload = undefined;
    var catalog = try Catalog.init(&item_storage, &payload_storage);
    try catalog.appendThemes(&themes);

    try std.testing.expectEqualStrings(exact_name[0..16], catalog.items()[0].title);
    var ranked_storage: [1]Ranked = undefined;
    const ranked = catalog.rank("%theme", .{}, &ranked_storage);
    try std.testing.expectEqualStrings(exact_name, catalog.payloadFor(ranked[0]).?.theme);
    try std.testing.expect(catalog.items()[0].id.eql(stableStringId(.theme, exact_name)));
}

test "bounded theme append keeps deterministic prefix under storage pressure" {
    const themes = [_]ThemeEntry{
        .{ .name = "Alpha", .description = "First" },
        .{ .name = "Beta", .description = "Second" },
        .{ .name = "Gamma", .description = "Third" },
    };
    var item_storage: [2]Item = undefined;
    var payload_storage: [2]Payload = undefined;
    var catalog = try Catalog.init(&item_storage, &payload_storage);

    const appended = try catalog.appendThemesBounded(&themes, 2);
    try std.testing.expectEqual(@as(usize, 2), appended);
    try std.testing.expectEqual(@as(usize, 2), catalog.items().len);

    var ranked_storage: [2]Ranked = undefined;
    const alpha_results = catalog.rank("%alpha", .{}, &ranked_storage);
    try std.testing.expectEqual(@as(usize, 1), alpha_results.len);
    try std.testing.expectEqualStrings("Alpha", catalog.payloadFor(alpha_results[0]).?.theme);

    const gamma_results = catalog.rank("%gamma", .{}, &ranked_storage);
    try std.testing.expectEqual(@as(usize, 0), gamma_results.len);
}

test "failed theme batches preserve prior results and reject staged payloads" {
    var items: [4]Item = undefined;
    var payloads: [4]Payload = undefined;
    var catalog = try Catalog.init(&items, &payloads);
    try catalog.appendThemes(&.{.{ .name = "First" }});
    var ranked: [1]Ranked = undefined;
    const first = catalog.rank("%first", .{}, &ranked)[0];

    const second: ThemeEntry = .{ .name = "Second" };
    // Existing IDs win over a missing reason. For duplicates within
    // this batch, the missing reason is reported first.
    try std.testing.expectError(error.DuplicateStableId, catalog.appendThemes(&.{
        second, .{ .name = "First", .enabled = false },
    }));
    try std.testing.expectError(error.DisabledReasonMissing, catalog.appendThemes(&.{
        second, .{ .name = "Second", .enabled = false },
    }));
    try std.testing.expectError(error.DuplicateStableId, catalog.appendThemes(&.{ second, .{ .name = "Third" }, second }));
    try std.testing.expectEqual(1, catalog.items().len);
    try std.testing.expectEqualStrings("First", catalog.payloadFor(first).?.theme);
    try std.testing.expect(catalog.payloadById(stableStringId(.theme, second.name)) == null);

    const other: ThemeEntry = .{ .name = "Other" };
    try std.testing.expectEqual(1, try catalog.appendThemesBounded(&.{ other, other }, 1));
    try std.testing.expectEqualStrings("Other", catalog.items()[1].title);
    try std.testing.expectEqualStrings("Other", catalog.payloadById(stableStringId(.theme, other.name)).?.theme);
}

test "named layout palette entries preserve launch identity" {
    var item_storage: [2]Item = undefined;
    var payload_storage: [2]Payload = undefined;
    var catalog = try Catalog.init(&item_storage, &payload_storage);
    try catalog.append(.{
        .item = .{
            .id = stableStringId(.layout, "demo"),
            .title = "Launch layout: demo",
            .subtitle = "Layout",
            .keywords = "layout workspace window tabs splits launch",
        },
        .payload = .{ .layout = "demo" },
    });

    var ranked_storage: [2]Ranked = undefined;
    const ranked = catalog.rank("^demo", .{}, &ranked_storage);
    try std.testing.expectEqual(@as(usize, 1), ranked.len);
    try std.testing.expectEqual(Kind.layout, ranked[0].id.kind);
    try std.testing.expect(ranked[0].id.eql(stableStringId(.layout, "demo")));
    const descriptor = catalog.descriptorFor(ranked[0]).?;
    try std.testing.expectEqualStrings("Launch layout: demo", descriptor.item.title);
    try std.testing.expectEqualStrings("demo", descriptor.payload.layout);
    try std.testing.expectEqual(@as(usize, 0), catalog.rank("^missing", .{}, &ranked_storage).len);
}

test "recent history accepts only exact current palette actions" {
    const commands = [_]FakeCommand{
        .{ .title = "New Tab" },
        .{ .title = "Close Tab" },
    };
    const cvals = [_]FakeCval{
        .{ .action = "new_tab" },
        .{ .action = "close_tab" },
    };
    const snapshot = .{ .commands = &commands, .cvals = &cvals };
    const mru = [_][]const u8{ "new_tab", "echo arbitrary", "new_tab", "close_tab" };
    var item_storage: [8]Item = undefined;
    var payload_storage: [8]Payload = undefined;
    var catalog = try Catalog.init(&item_storage, &payload_storage);
    try catalog.appendRecentActionMru(snapshot, &mru);
    try std.testing.expectEqual(@as(usize, 2), catalog.items().len);

    var ranked_storage: [8]Ranked = undefined;
    const results = catalog.rank("!new", .{}, &ranked_storage);
    try std.testing.expectEqual(@as(usize, 1), results.len);
    const payload = catalog.payloadFor(results[0]).?.recent_command;
    try std.testing.expectEqual(@as(usize, 0), payload.snapshot_index);
    try std.testing.expectEqualStrings("new_tab", payload.action);
}

test "the palette leaves out open_config:new_window, as a row and as a recent action" {
    // The left-out command twice: listed, the copies would be a duplicate
    // (`DuplicateStableId`); left out, neither takes part in that check.
    const commands = [_]FakeCommand{
        .{ .title = "Open Config in New Terminal Window" },
        .{ .title = "Open Config in New Terminal Window" },
        .{ .title = "Open Config Using OS editor" },
        .{ .title = "New Tab" },
    };
    const cvals = [_]FakeCval{
        .{ .action = "open_config:new_window" },
        .{ .action = "open_config:new_window" },
        .{ .action = "open_config:os_open" },
        .{ .action = "new_tab" },
    };
    const snapshot = .{ .commands = &commands, .cvals = &cvals };
    var item_storage: [8]Item = undefined;
    var payload_storage: [8]Payload = undefined;
    var catalog = try Catalog.init(&item_storage, &payload_storage);
    try catalog.appendActionSnapshot(snapshot);
    try catalog.appendRecentActionMru(snapshot, &.{ "open_config:new_window", "open_config:os_open" });

    // Two command rows and one recent action, none of them the one left out.
    try std.testing.expectEqual(@as(usize, 3), catalog.items().len);
    for (catalog.items(), catalog.payload_storage[0..catalog.items().len]) |item, payload| {
        try std.testing.expect(!std.mem.eql(u8, item.title, "Open Config in New Terminal Window"));
        const action = switch (payload) {
            .action, .recent_command => |value| value,
            else => return error.TestUnexpectedResult,
        };
        try std.testing.expect(!std.mem.eql(u8, action.action, "open_config:new_window"));
        // Each row still names its own command: the snapshot index is not
        // the catalog index past a command left out.
        const snapshot_index = action.snapshot_index.?;
        try std.testing.expectEqualStrings(std.mem.span(cvals[snapshot_index].action), action.action);
        try std.testing.expectEqualStrings(commands[snapshot_index].title, item.title);
    }
    try std.testing.expectEqual(@as(?usize, 2), catalog.payload_storage[0].action.snapshot_index);
    try std.testing.expectEqual(@as(?usize, 3), catalog.payload_storage[1].action.snapshot_index);
    try std.testing.expectEqual(@as(?usize, 2), catalog.payload_storage[2].recent_command.snapshot_index);

    var ranked_storage: [8]Ranked = undefined;
    try std.testing.expectEqual(@as(usize, 0), catalog.rank("new window", .{}, &ranked_storage).len);
    const config_rows = catalog.rank("open config", .{}, &ranked_storage);
    try std.testing.expect(config_rows.len > 0);
    for (config_rows) |row| {
        const payload = catalog.payloadFor(row).?;
        const action = switch (payload) {
            .action, .recent_command => |value| value,
            else => return error.TestUnexpectedResult,
        };
        try std.testing.expectEqualStrings("open_config:os_open", action.action);
    }

    // Every other action is listed.
    try std.testing.expect(!listsAction("open_config:new_window"));
    try std.testing.expect(listsAction("open_config:os_open"));
    try std.testing.expect(listsAction("open_config"));
    try std.testing.expect(listsAction("new_window"));
}

test "provider batches fail before mutation when capacity is exhausted" {
    const commands = [_]FakeCommand{
        .{ .title = "New Tab" },
        .{ .title = "Close Tab" },
    };
    const cvals = [_]FakeCval{
        .{ .action = "new_tab" },
        .{ .action = "close_tab" },
    };
    const snapshot = .{ .commands = &commands, .cvals = &cvals };
    var item_storage: [1]Item = undefined;
    var payload_storage: [1]Payload = undefined;
    var catalog = try Catalog.init(&item_storage, &payload_storage);

    try std.testing.expectError(error.StorageTooSmall, catalog.appendThemes(&.{
        .{ .name = "Dark" },
        .{ .name = "Light" },
    }));
    try std.testing.expectEqual(@as(usize, 0), catalog.items().len);
    try std.testing.expectError(error.StorageTooSmall, catalog.appendReviewedHelp());
    try std.testing.expectEqual(@as(usize, 0), catalog.items().len);
    try std.testing.expectError(
        error.StorageTooSmall,
        catalog.appendRecentActionMru(snapshot, &.{ "new_tab", "close_tab" }),
    );
    try std.testing.expectEqual(@as(usize, 0), catalog.items().len);
}
