//! Taskbar jump list: a "Recent" category of working directories and a
//! "Profiles" category of detected shells.
//!
//! Recent entries come from the terminal's pwd stream, which means a program
//! running inside a session can emit OSC 7 for any path it likes and seed a
//! persistent, user-visible entry. That is inherent to the data source and the
//! blast radius is small (activating an entry only sets noctty's working
//! directory), but titles are rendered by the shell, so `buildTitleAlloc`
//! strips Unicode bidi/isolate controls to keep a seeded entry from
//! misrepresenting where it points.

const std = @import("std");
const win32_types = @import("win32_types.zig");
const windows = std.os.windows;
const windows_shell = @import("../config/windows_shell.zig");
const windows_ssh_hosts = @import("../config/windows_ssh_hosts.zig");
const Command = @import("../config/command.zig").Command;
const win32_aumid = @import("win32_aumid.zig");
const persistence = @import("win32_session_persistence.zig");
const global = @import("../global.zig");
const sys = @import("win32/sys.zig");
const paint_text = @import("win32/text.zig");
const consts = @import("win32/consts.zig");

const Allocator = std.mem.Allocator;
const DWORD = u32;
const HRESULT = win32_types.HRESULT;
const GUID = windows.GUID;
const HWND = ?*anyopaque;
const UINT = u32;
const UINT_PTR = usize;
const WORD = u16;

const log = std.log.scoped(.win32_jump_list);

pub const state_filename = "jump-list-recents.json";
pub const max_recents: usize = 10;
pub const max_state_bytes: usize = 64 * 1024;
pub const debounce_ms: UINT = 500;
const max_profile_tombstones: usize = 128;
const max_profile_events: usize = max_profile_tombstones * 2;
const max_rebuild_retries: u8 = 3;

fn eventTimestamp() i64 {
    // The real clock is UTC calendar time, not a boot-relative clock.
    return @intCast(std.Io.Timestamp.now(global.io(), .real).toNanoseconds());
}

/// This executable's path, owned without a sentinel as 0.15's
/// `selfExePathAlloc` returned it (`JumpList.exe_path` is freed as `[]u8`).
fn executablePathAlloc(alloc: Allocator) ![]u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try std.process.executablePath(global.io(), &buf);
    return alloc.dupe(u8, buf[0..len]);
}

const max_shell_link_chars: usize = 32_768;
const profile_description_prefix = "noctty-profile:";

const CLSCTX_INPROC_SERVER: DWORD = 0x1;
const COINIT_APARTMENTTHREADED: DWORD = consts.COINIT_APARTMENTTHREADED;
const CO_E_NOTINITIALIZED: HRESULT = @bitCast(@as(u32, 0x800401F0));
const E_NOINTERFACE: HRESULT = @bitCast(@as(u32, 0x80004002));
const VT_LPWSTR: u16 = 31;

const CLSID_DestinationList = GUID.parse("{77F10CF0-3DB5-4966-B520-B7C54FD35ED6}");
const IID_ICustomDestinationList = GUID.parse("{6332DEBF-87B5-4670-90C0-5E57B408A49E}");
const CLSID_EnumerableObjectCollection = GUID.parse("{2D3468C1-36A7-43B6-AC24-D3F02FD9607A}");
const IID_IObjectCollection = GUID.parse("{5632B1A4-E38A-400A-928A-D4CD63230295}");
const IID_IObjectArray = GUID.parse("{92CA9DCD-5622-4BBA-A805-5E9F541BD8C9}");
const CLSID_ShellLink = GUID.parse("{00021401-0000-0000-C000-000000000046}");
const IID_IShellLinkW = GUID.parse("{000214F9-0000-0000-C000-000000000046}");
const IID_IPropertyStore = GUID.parse("{886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99}");

const PROPERTYKEY = extern struct {
    fmtid: GUID,
    pid: DWORD,
};

const PKEY_Title = PROPERTYKEY{
    .fmtid = GUID.parse("{F29F85E0-4FF9-1068-AB91-08002B27B3D9}"),
    .pid = 2,
};
const PKEY_AppUserModel_ID = PROPERTYKEY{
    .fmtid = GUID.parse("{9F4C2855-9F79-4B39-A8D0-E1D42DE1D5F3}"),
    .pid = 5,
};

const PROPVARIANT = extern struct {
    vt: u16,
    reserved1: u16 = 0,
    reserved2: u16 = 0,
    reserved3: u16 = 0,
    value: extern union {
        pwsz: [*:0]const u16,
        raw: [2]usize,
    },

    fn fromString(value: [:0]const u16) PROPVARIANT {
        return .{
            .vt = VT_LPWSTR,
            .value = .{ .pwsz = value.ptr },
        };
    }
};

// Aliased from the shared Win32 surface rather than re-declared, so this
// module cannot drift from src/apprt/win32/sys.zig.
const CoCreateInstance = sys.CoCreateInstance;
const GetCurrentProcessId = sys.GetCurrentProcessId;
const SetTimer = sys.SetTimer;
const KillTimer = sys.KillTimer;

// Only this module needs ordinal string comparison, so it stays local.
extern "kernel32" fn CompareStringOrdinal(
    [*]const u16,
    i32,
    [*]const u16,
    i32,
    i32,
) callconv(.winapi) i32;

const IObjectArrayVtbl = extern struct {
    QueryInterface: *const fn (*anyopaque, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT,
    AddRef: *const fn (*anyopaque) callconv(.winapi) u32,
    Release: *const fn (*anyopaque) callconv(.winapi) u32,
    GetCount: *const fn (*anyopaque, *UINT) callconv(.winapi) HRESULT,
    GetAt: *const fn (*anyopaque, UINT, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT,
};

const IObjectArray = extern struct {
    vtbl: *const IObjectArrayVtbl,

    fn fromRaw(raw: *anyopaque) *IObjectArray {
        return @ptrCast(@alignCast(raw));
    }

    fn asRaw(self: *IObjectArray) *anyopaque {
        return @ptrCast(self);
    }

    fn release(self: *IObjectArray) void {
        _ = self.vtbl.Release(self.asRaw());
    }
};

const IObjectCollectionVtbl = extern struct {
    QueryInterface: *const fn (*anyopaque, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT,
    AddRef: *const fn (*anyopaque) callconv(.winapi) u32,
    Release: *const fn (*anyopaque) callconv(.winapi) u32,
    GetCount: *const fn (*anyopaque, *UINT) callconv(.winapi) HRESULT,
    GetAt: *const fn (*anyopaque, UINT, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT,
    AddObject: *const fn (*anyopaque, *anyopaque) callconv(.winapi) HRESULT,
    AddFromArray: *const fn (*anyopaque, *IObjectArray) callconv(.winapi) HRESULT,
    RemoveObjectAt: *const fn (*anyopaque, UINT) callconv(.winapi) HRESULT,
    Clear: *const fn (*anyopaque) callconv(.winapi) HRESULT,
};

const IObjectCollection = extern struct {
    vtbl: *const IObjectCollectionVtbl,

    fn fromRaw(raw: *anyopaque) *IObjectCollection {
        return @ptrCast(@alignCast(raw));
    }

    fn asRaw(self: *IObjectCollection) *anyopaque {
        return @ptrCast(self);
    }

    fn asArray(self: *IObjectCollection) *IObjectArray {
        return @ptrCast(self);
    }

    fn release(self: *IObjectCollection) void {
        _ = self.vtbl.Release(self.asRaw());
    }

    fn addObject(self: *IObjectCollection, object: *anyopaque) HRESULT {
        return self.vtbl.AddObject(self.asRaw(), object);
    }
};

const ICustomDestinationListVtbl = extern struct {
    QueryInterface: *const fn (*anyopaque, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT,
    AddRef: *const fn (*anyopaque) callconv(.winapi) u32,
    Release: *const fn (*anyopaque) callconv(.winapi) u32,
    SetAppID: *const fn (*anyopaque, [*:0]const u16) callconv(.winapi) HRESULT,
    BeginList: *const fn (*anyopaque, *UINT, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT,
    AppendCategory: *const fn (*anyopaque, [*:0]const u16, *IObjectArray) callconv(.winapi) HRESULT,
    AppendKnownCategory: *const fn (*anyopaque, i32) callconv(.winapi) HRESULT,
    AddUserTasks: *const fn (*anyopaque, *IObjectArray) callconv(.winapi) HRESULT,
    CommitList: *const fn (*anyopaque) callconv(.winapi) HRESULT,
    GetRemovedDestinations: *const fn (*anyopaque, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT,
    DeleteList: *const fn (*anyopaque, ?[*:0]const u16) callconv(.winapi) HRESULT,
    AbortList: *const fn (*anyopaque) callconv(.winapi) HRESULT,
};

const ICustomDestinationList = extern struct {
    vtbl: *const ICustomDestinationListVtbl,

    fn fromRaw(raw: *anyopaque) *ICustomDestinationList {
        return @ptrCast(@alignCast(raw));
    }

    fn asRaw(self: *ICustomDestinationList) *anyopaque {
        return @ptrCast(self);
    }

    fn release(self: *ICustomDestinationList) void {
        _ = self.vtbl.Release(self.asRaw());
    }
};

const IShellLinkWVtbl = extern struct {
    QueryInterface: *const fn (*anyopaque, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT,
    AddRef: *const fn (*anyopaque) callconv(.winapi) u32,
    Release: *const fn (*anyopaque) callconv(.winapi) u32,
    GetPath: *const fn (*anyopaque, [*]u16, i32, ?*anyopaque, DWORD) callconv(.winapi) HRESULT,
    GetIDList: *const fn (*anyopaque, *?*anyopaque) callconv(.winapi) HRESULT,
    SetIDList: *const fn (*anyopaque, ?*const anyopaque) callconv(.winapi) HRESULT,
    GetDescription: *const fn (*anyopaque, [*]u16, i32) callconv(.winapi) HRESULT,
    SetDescription: *const fn (*anyopaque, [*:0]const u16) callconv(.winapi) HRESULT,
    GetWorkingDirectory: *const fn (*anyopaque, [*]u16, i32) callconv(.winapi) HRESULT,
    SetWorkingDirectory: *const fn (*anyopaque, [*:0]const u16) callconv(.winapi) HRESULT,
    GetArguments: *const fn (*anyopaque, [*]u16, i32) callconv(.winapi) HRESULT,
    SetArguments: *const fn (*anyopaque, [*:0]const u16) callconv(.winapi) HRESULT,
    GetHotkey: *const fn (*anyopaque, *WORD) callconv(.winapi) HRESULT,
    SetHotkey: *const fn (*anyopaque, WORD) callconv(.winapi) HRESULT,
    GetShowCmd: *const fn (*anyopaque, *i32) callconv(.winapi) HRESULT,
    SetShowCmd: *const fn (*anyopaque, i32) callconv(.winapi) HRESULT,
    GetIconLocation: *const fn (*anyopaque, [*]u16, i32, *i32) callconv(.winapi) HRESULT,
    SetIconLocation: *const fn (*anyopaque, [*:0]const u16, i32) callconv(.winapi) HRESULT,
    SetRelativePath: *const fn (*anyopaque, [*:0]const u16, DWORD) callconv(.winapi) HRESULT,
    Resolve: *const fn (*anyopaque, HWND, DWORD) callconv(.winapi) HRESULT,
    SetPath: *const fn (*anyopaque, [*:0]const u16) callconv(.winapi) HRESULT,
};

const IShellLinkW = extern struct {
    vtbl: *const IShellLinkWVtbl,

    fn fromRaw(raw: *anyopaque) *IShellLinkW {
        return @ptrCast(@alignCast(raw));
    }

    fn asRaw(self: *IShellLinkW) *anyopaque {
        return @ptrCast(self);
    }

    fn release(self: *IShellLinkW) void {
        _ = self.vtbl.Release(self.asRaw());
    }
};

const IPropertyStoreVtbl = extern struct {
    QueryInterface: *const fn (*anyopaque, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT,
    AddRef: *const fn (*anyopaque) callconv(.winapi) u32,
    Release: *const fn (*anyopaque) callconv(.winapi) u32,
    GetCount: *const fn (*anyopaque, *DWORD) callconv(.winapi) HRESULT,
    GetAt: *const fn (*anyopaque, DWORD, *PROPERTYKEY) callconv(.winapi) HRESULT,
    GetValue: *const fn (*anyopaque, *const PROPERTYKEY, *PROPVARIANT) callconv(.winapi) HRESULT,
    SetValue: *const fn (*anyopaque, *const PROPERTYKEY, *const PROPVARIANT) callconv(.winapi) HRESULT,
    Commit: *const fn (*anyopaque) callconv(.winapi) HRESULT,
};

const IPropertyStore = extern struct {
    vtbl: *const IPropertyStoreVtbl,

    fn fromRaw(raw: *anyopaque) *IPropertyStore {
        return @ptrCast(@alignCast(raw));
    }

    fn asRaw(self: *IPropertyStore) *anyopaque {
        return @ptrCast(self);
    }

    fn release(self: *IPropertyStore) void {
        _ = self.vtbl.Release(self.asRaw());
    }

    fn setValue(self: *IPropertyStore, key: *const PROPERTYKEY, value: *const PROPVARIANT) HRESULT {
        return self.vtbl.SetValue(self.asRaw(), key, value);
    }
};

const RecentState = struct {
    schema_version: u32 = 1,
    directories: []const []const u8 = &.{},
    removed_directories: []const []const u8 = &.{},
    hidden_profiles: []const []const u8 = &.{},
    recent_events: []const RecentEvent = &.{},
    profile_events: []const ProfileEvent = &.{},
};

const RecentEventKind = enum {
    used,
    removed,
};

const RecentEvent = struct {
    path: []const u8,
    kind: RecentEventKind,
    changed_ns: i64,
    order_seq: u64 = 0,
};

const ProfileEventKind = enum {
    hidden,
    used,
};

const ProfileEvent = struct {
    key: []const u8,
    kind: ProfileEventKind,
    changed_ns: i64,
    order_seq: u64 = 0,
};

// Older v1 readers reject extra JSON fields. Keep their order_seq field.
// QPC is common to concurrent processes, even when UTC steps backwards.
// Older writers can increment a sequence all the way to the next counter.
// Their Windows UTC timestamps are always multiples of 100 ns. Mark our
// counter events with one spare nanosecond, including after a clock clamp.
const counter_tag: u64 = 1 << 62;

fn eventSequence() u64 {
    const us = @import("../os/monotonic.zig").nowNs() / std.time.ns_per_us;
    if (us == 0 or us >= counter_tag >> 10) return 0;
    return counter_tag | (us << 10);
}

fn hasCounterTag(sequence: u64) bool {
    return (sequence & (counter_tag | 1023)) == counter_tag;
}

fn hasActionCounter(event: anytype) bool {
    return hasCounterTag(event.order_seq) and event.changed_ns & 1 != 0;
}

fn eventStamp(utc_ns: i64, counter: bool) i64 {
    return (utc_ns & ~@as(i64, 1)) | @as(i64, @intFromBool(counter));
}

fn eventUtc(changed_ns: i64, order_seq: u64) i64 {
    return if (hasCounterTag(order_seq)) changed_ns & ~@as(i64, 1) else changed_ns;
}

fn eventOrderAfter(
    changed_ns: i64,
    order_seq: u64,
    other_changed_ns: i64,
    other_order_seq: u64,
) bool {
    const time = eventUtc(changed_ns, order_seq);
    const other = eventUtc(other_changed_ns, other_order_seq);
    return time > other or (time == other and order_seq > other_order_seq);
}

const VersionHeader = struct {
    schema_version: u32,
};

fn parseRecentStateAlloc(alloc: Allocator, raw: []const u8) !std.json.Parsed(RecentState) {
    var header = try std.json.parseFromSlice(VersionHeader, alloc, raw, .{
        .ignore_unknown_fields = true,
    });
    defer header.deinit();
    if (header.value.schema_version != 1) return error.UnsupportedVersion;

    return try std.json.parseFromSlice(RecentState, alloc, raw, .{
        .ignore_unknown_fields = true,
    });
}

fn encodeRecentStateAlloc(
    alloc: Allocator,
    directories: []const []const u8,
    removed_directories: []const []const u8,
    hidden_profiles: []const []const u8,
    recent_events: []const RecentEvent,
    profile_events: []const ProfileEvent,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try std.json.Stringify.value(RecentState{
        .directories = directories,
        .removed_directories = removed_directories,
        .hidden_profiles = hidden_profiles,
        .recent_events = recent_events,
        .profile_events = profile_events,
    }, .{
        .whitespace = .minified,
    }, &out.writer);
    if (out.written().len > max_state_bytes) return error.StateTooLarge;
    return try out.toOwnedSlice();
}

const BoundedStateEncoding = struct {
    bytes: []u8,
    pruned_records: usize,
};

fn encodeRecentStateBoundedAlloc(
    alloc: Allocator,
    state: *LoadedState,
) !BoundedStateEncoding {
    var pruned_records: usize = 0;
    while (true) {
        const bytes = encodeRecentStateAlloc(
            alloc,
            state.recents.items.items,
            state.removed_recents.items.items,
            state.hidden_profiles.items.items,
            state.recent_events.items.items,
            state.profile_events.items.items,
        ) catch |err| switch (err) {
            error.StateTooLarge => {
                if (!try pruneOldestPersistedRecord(alloc, state)) return err;
                pruned_records += 1;
                continue;
            },
            else => return err,
        };
        return .{ .bytes = bytes, .pruned_records = pruned_records };
    }
}

fn pruneOldestPersistedRecord(alloc: Allocator, state: *LoadedState) !bool {
    const Record = union(enum) {
        recent: usize,
        profile: usize,
    };
    var oldest: ?Record = null;
    var oldest_changed_ns: i64 = 0;
    var oldest_order_seq: u64 = 0;

    for (state.recent_events.items.items, 0..) |event, index| {
        if (oldest == null or eventOrderAfter(
            oldest_changed_ns,
            oldest_order_seq,
            event.changed_ns,
            event.order_seq,
        )) {
            oldest = .{ .recent = index };
            oldest_changed_ns = event.changed_ns;
            oldest_order_seq = event.order_seq;
        }
    }
    for (state.profile_events.items.items, 0..) |event, index| {
        if (oldest == null or eventOrderAfter(
            oldest_changed_ns,
            oldest_order_seq,
            event.changed_ns,
            event.order_seq,
        )) {
            oldest = .{ .profile = index };
            oldest_changed_ns = event.changed_ns;
            oldest_order_seq = event.order_seq;
        }
    }

    if (oldest) |record| switch (record) {
        .recent => |index| {
            const event = state.recent_events.items.orderedRemove(index);
            defer alloc.free(event.path);
            switch (event.kind) {
                .used => _ = try state.recents.removePath(alloc, event.path),
                .removed => _ = try state.removed_recents.removePath(alloc, event.path),
            }
            return true;
        },
        .profile => |index| {
            const event = state.profile_events.items.orderedRemove(index);
            if (event.kind == .hidden) _ = state.hidden_profiles.remove(alloc, event.key);
            alloc.free(event.key);
            return true;
        },
    };

    // Schema-v1 snapshots can contain model entries without event records.
    // Drop their oldest retained entries only after all ordered history is
    // exhausted so any newer cross-process ordering evidence wins first.
    if (state.hidden_profiles.items.items.len > 0) {
        alloc.free(state.hidden_profiles.items.orderedRemove(0));
        return true;
    }
    if (state.removed_recents.items.items.len > 0) {
        alloc.free(state.removed_recents.items.pop().?);
        return true;
    }
    if (state.recents.items.items.len > 0) {
        alloc.free(state.recents.items.pop().?);
        return true;
    }
    return false;
}

const RecentList = struct {
    items: std.ArrayListUnmanaged([]u8) = .empty,

    fn deinit(self: *RecentList, alloc: Allocator) void {
        for (self.items.items) |item| alloc.free(item);
        self.items.deinit(alloc);
        self.* = .{};
    }

    fn insert(self: *RecentList, alloc: Allocator, path: []const u8) !bool {
        if (!isRecentLocalPath(path)) return false;
        const normalized = try normalizeRecentPathAlloc(alloc, path);
        var normalized_owned = true;
        defer if (normalized_owned) alloc.free(normalized);

        for (self.items.items, 0..) |item, index| {
            if (!try pathsEqualIgnoreCase(alloc, item, normalized)) continue;
            if (index == 0) return false;
            var i = index;
            while (i > 0) : (i -= 1) self.items.items[i] = self.items.items[i - 1];
            self.items.items[0] = item;
            return true;
        }

        if (self.items.items.len < max_recents) {
            try self.items.append(alloc, normalized);
        } else {
            alloc.free(self.items.items[max_recents - 1]);
        }

        var i = @min(self.items.items.len, max_recents) - 1;
        while (i > 0) : (i -= 1) self.items.items[i] = self.items.items[i - 1];
        self.items.items[0] = normalized;
        normalized_owned = false;
        return true;
    }

    fn appendLoaded(self: *RecentList, alloc: Allocator, path: []const u8) !void {
        if (self.items.items.len >= max_recents or !isRecentLocalPath(path)) return;
        const normalized = try normalizeRecentPathAlloc(alloc, path);
        errdefer alloc.free(normalized);
        for (self.items.items) |item| {
            if (try pathsEqualIgnoreCase(alloc, item, normalized)) {
                alloc.free(normalized);
                return;
            }
        }
        try self.items.append(alloc, normalized);
    }

    fn contains(self: *const RecentList, alloc: Allocator, path: []const u8) !bool {
        for (self.items.items) |item| {
            if (try pathsEqualIgnoreCase(alloc, item, path)) return true;
        }
        return false;
    }

    fn removePath(self: *RecentList, alloc: Allocator, path: []const u8) !bool {
        for (self.items.items, 0..) |item, index| {
            if (!try pathsEqualIgnoreCase(alloc, item, path)) continue;
            alloc.free(item);
            _ = self.items.orderedRemove(index);
            return true;
        }
        return false;
    }

    fn removeArguments(
        self: *RecentList,
        alloc: Allocator,
        removed_arguments: []const []const u8,
        protected: *const RecentList,
        pending_removals: *RecentList,
    ) !bool {
        var changed = false;
        var index: usize = 0;
        while (index < self.items.items.len) {
            const arguments = try buildWorkingDirectoryArgumentsAlloc(alloc, self.items.items[index]);
            defer alloc.free(arguments);
            if (!containsArguments(removed_arguments, arguments)) {
                index += 1;
                continue;
            }

            if (try protected.contains(alloc, self.items.items[index])) {
                index += 1;
                continue;
            }

            _ = try pending_removals.insert(alloc, self.items.items[index]);
            alloc.free(self.items.items[index]);
            _ = self.items.orderedRemove(index);
            changed = true;
        }
        return changed;
    }
};

const RecentEventList = struct {
    items: std.ArrayListUnmanaged(RecentEvent) = .empty,

    fn deinit(self: *RecentEventList, alloc: Allocator) void {
        for (self.items.items) |item| alloc.free(item.path);
        self.items.deinit(alloc);
        self.* = .{};
    }

    fn latest(self: *const RecentEventList, alloc: Allocator, path: []const u8) !?RecentEvent {
        for (self.items.items) |item| {
            if (try pathsEqualIgnoreCase(alloc, item.path, path)) return item;
        }
        return null;
    }

    fn upsert(
        self: *RecentEventList,
        alloc: Allocator,
        path: []const u8,
        kind: RecentEventKind,
        changed_ns: i64,
    ) !void {
        const sequence = eventSequence();
        return self.upsertOrdered(alloc, path, kind, eventStamp(changed_ns, sequence != 0), sequence, .replace);
    }

    fn upsertOrdered(
        self: *RecentEventList,
        alloc: Allocator,
        path: []const u8,
        kind: RecentEventKind,
        changed_ns: i64,
        order_seq: u64,
        mode: EventWrite,
    ) !void {
        if (!isRecentLocalPath(path)) return;
        const normalized = try normalizeRecentPathAlloc(alloc, path);
        var normalized_owned = true;
        defer if (normalized_owned) alloc.free(normalized);
        for (self.items.items, 0..) |item, index| {
            if (!try pathsEqualIgnoreCase(alloc, item.path, normalized)) continue;
            if (mode == .decode and eventOrderAfter(item.changed_ns, item.order_seq, changed_ns, order_seq)) return;
            alloc.free(item.path);
            _ = self.items.orderedRemove(index);
            break;
        }

        try self.items.append(alloc, .{
            .path = normalized,
            .kind = kind,
            .changed_ns = changed_ns,
            .order_seq = order_seq,
        });
        normalized_owned = false;
        if (mode != .merge) try self.trim(alloc, mode, null);
    }

    fn trim(self: *RecentEventList, alloc: Allocator, mode: EventWrite, state: ?*const LoadedState) !void {
        while (self.items.items.len > max_recents * 2)
            alloc.free(self.items.orderedRemove(try oldestEventIndex(alloc, self.items.items, mode, state)).path);
    }
};

const ProfileEventList = struct {
    items: std.ArrayListUnmanaged(ProfileEvent) = .empty,

    fn deinit(self: *ProfileEventList, alloc: Allocator) void {
        for (self.items.items) |item| alloc.free(item.key);
        self.items.deinit(alloc);
        self.* = .{};
    }

    fn latest(self: *const ProfileEventList, key: []const u8) ?ProfileEvent {
        for (self.items.items) |item| {
            if (std.mem.eql(u8, item.key, key)) return item;
        }
        return null;
    }

    fn upsert(
        self: *ProfileEventList,
        alloc: Allocator,
        key: []const u8,
        kind: ProfileEventKind,
        changed_ns: i64,
    ) !void {
        const sequence = eventSequence();
        return self.upsertOrdered(alloc, key, kind, eventStamp(changed_ns, sequence != 0), sequence, .replace);
    }

    fn upsertOrdered(
        self: *ProfileEventList,
        alloc: Allocator,
        key: []const u8,
        kind: ProfileEventKind,
        changed_ns: i64,
        order_seq: u64,
        mode: EventWrite,
    ) !void {
        for (self.items.items, 0..) |item, index| {
            if (!std.mem.eql(u8, item.key, key)) continue;
            if (mode == .decode and eventOrderAfter(item.changed_ns, item.order_seq, changed_ns, order_seq)) return;
            alloc.free(item.key);
            _ = self.items.orderedRemove(index);
            break;
        }

        const owned = try alloc.dupe(u8, key);
        errdefer alloc.free(owned);
        try self.items.append(alloc, .{
            .key = owned,
            .kind = kind,
            .changed_ns = changed_ns,
            .order_seq = order_seq,
        });
        if (mode != .merge) try self.trim(alloc, mode, null);
    }

    fn trim(self: *ProfileEventList, alloc: Allocator, mode: EventWrite, state: ?*const LoadedState) !void {
        while (self.items.items.len > max_profile_events)
            alloc.free(self.items.orderedRemove(try oldestEventIndex(alloc, self.items.items, mode, state)).key);
    }
};

const EventWrite = enum { decode, replace, merge };

fn oldestEventIndex(alloc: Allocator, events: anytype, mode: EventWrite, state: ?*const LoadedState) !usize {
    // This process appends pending actions in order even if UTC goes back.
    if (mode == .replace) return 0;
    var oldest: ?usize = null;
    for (events, 0..) |item, index| {
        if (oldest) |i| {
            const current = events[i];
            if (!eventOrderAfter(current.changed_ns, current.order_seq, item.changed_ns, item.order_seq)) continue;
        }
        // Without its ordering record a retained removal can be undone by
        // a delayed writer that observed the folder or profile before it.
        if (state) |saved| {
            if (@TypeOf(item) == RecentEvent) {
                if (item.kind == .removed and try saved.removed_recents.contains(alloc, item.path)) continue;
            } else if (item.kind == .hidden and saved.hidden_profiles.contains(item.key)) continue;
        }
        oldest = index;
    }
    // Each tombstone list is at most half the size of its event history.
    return oldest.?;
}

const ProfileTombstones = struct {
    items: std.ArrayListUnmanaged([]u8) = .empty,

    fn deinit(self: *ProfileTombstones, alloc: Allocator) void {
        for (self.items.items) |item| alloc.free(item);
        self.items.deinit(alloc);
        self.* = .{};
    }

    fn contains(self: *const ProfileTombstones, key: []const u8) bool {
        for (self.items.items) |item| {
            if (std.mem.eql(u8, item, key)) return true;
        }
        return false;
    }

    fn insert(self: *ProfileTombstones, alloc: Allocator, key: []const u8) !bool {
        if (key.len == 0 or self.contains(key)) return false;
        const owned = try alloc.dupe(u8, key);
        errdefer alloc.free(owned);
        if (self.items.items.len == max_profile_tombstones) {
            alloc.free(self.items.orderedRemove(0));
        }
        try self.items.append(alloc, owned);
        return true;
    }

    fn remove(self: *ProfileTombstones, alloc: Allocator, key: []const u8) bool {
        for (self.items.items, 0..) |item, index| {
            if (!std.mem.eql(u8, item, key)) continue;
            alloc.free(item);
            _ = self.items.orderedRemove(index);
            return true;
        }
        return false;
    }
};

const LoadedState = struct {
    recents: RecentList = .{},
    removed_recents: RecentList = .{},
    hidden_profiles: ProfileTombstones = .{},
    recent_events: RecentEventList = .{},
    profile_events: ProfileEventList = .{},

    fn deinit(self: *LoadedState, alloc: Allocator) void {
        self.recents.deinit(alloc);
        self.removed_recents.deinit(alloc);
        self.hidden_profiles.deinit(alloc);
        self.recent_events.deinit(alloc);
        self.profile_events.deinit(alloc);
        self.* = .{};
    }
};

fn stringSlicesEqual(lhs: []const []const u8, rhs: []const []const u8) bool {
    if (lhs.len != rhs.len) return false;
    for (lhs, rhs) |left, right| {
        if (!std.mem.eql(u8, left, right)) return false;
    }
    return true;
}

fn recentListsEqual(lhs: *const RecentList, rhs: *const RecentList) bool {
    return stringSlicesEqual(lhs.items.items, rhs.items.items);
}

fn profileTombstonesEqual(lhs: *const ProfileTombstones, rhs: *const ProfileTombstones) bool {
    return stringSlicesEqual(lhs.items.items, rhs.items.items);
}

fn decodeStateAlloc(alloc: Allocator, raw: []const u8) !LoadedState {
    var result: LoadedState = .{};
    errdefer result.deinit(alloc);
    var parsed = try parseRecentStateAlloc(alloc, raw);
    defer parsed.deinit();

    for (parsed.value.directories) |directory| try result.recents.appendLoaded(alloc, directory);
    for (parsed.value.removed_directories) |directory| try result.removed_recents.appendLoaded(alloc, directory);
    for (parsed.value.hidden_profiles) |key| _ = try result.hidden_profiles.insert(alloc, key);
    for (parsed.value.recent_events) |event| {
        try result.recent_events.upsertOrdered(
            alloc,
            event.path,
            event.kind,
            event.changed_ns,
            event.order_seq,
            .decode,
        );
    }
    for (parsed.value.profile_events) |event| {
        try result.profile_events.upsertOrdered(
            alloc,
            event.key,
            event.kind,
            event.changed_ns,
            event.order_seq,
            .decode,
        );
    }
    return result;
}

fn loadStateForMergeAlloc(alloc: Allocator, path: []const u8) !LoadedState {
    const raw = persistence.readFileBoundedAlloc(alloc, path, max_state_bytes) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return err,
    };
    defer alloc.free(raw);
    return decodeStateAlloc(alloc, raw) catch |err| switch (err) {
        // A newer build's file is that build's to read.
        error.OutOfMemory, error.UnsupportedVersion => return err,
        // No later read can do better, so start over; the next persist
        // replaces the file.
        else => {
            log.warn("jump list recent state is damaged; starting empty err={}", .{err});
            return .{};
        },
    };
}

fn loadStateAlloc(alloc: Allocator, path: []const u8) LoadedState {
    const raw = persistence.readFileBoundedAlloc(alloc, path, max_state_bytes) catch |err| {
        switch (err) {
            error.FileNotFound => {},
            error.FileTooBig => log.warn("jump list recent state exceeds size limit path={s}", .{path}),
            else => log.warn("jump list recent state read failed path={s} err={}", .{ path, err }),
        }
        return .{};
    };
    defer alloc.free(raw);

    return decodeStateAlloc(alloc, raw) catch |err| {
        switch (err) {
            error.OutOfMemory => log.warn("jump list recent state parse allocation failed path={s}", .{path}),
            else => log.warn("jump list recent state ignored path={s} err={}", .{ path, err }),
        }
        return .{};
    };
}

pub fn isRecentLocalPath(path: []const u8) bool {
    if (!std.unicode.utf8ValidateSlice(path)) return false;
    if (path.len < 3 or !std.ascii.isAlphabetic(path[0]) or path[1] != ':' or
        (path[2] != '\\' and path[2] != '/'))
    {
        return false;
    }
    for (path, 0..) |byte, index| {
        if (byte < 32) return false;
        switch (byte) {
            '"', '<', '>', '|', '?', '*' => return false,
            ':' => if (index != 1) return false,
            else => {},
        }
    }
    return true;
}

fn normalizeRecentPathAlloc(alloc: Allocator, path: []const u8) ![]u8 {
    var end = path.len;
    while (end > 3 and (path[end - 1] == '\\' or path[end - 1] == '/')) end -= 1;
    const normalized = try alloc.dupe(u8, path[0..end]);
    for (normalized[2..]) |*byte| {
        if (byte.* == '/') byte.* = '\\';
    }
    return normalized;
}

fn pathsEqualIgnoreCase(alloc: Allocator, lhs: []const u8, rhs: []const u8) !bool {
    const lhs_normalized = try normalizeRecentPathAlloc(alloc, lhs);
    defer alloc.free(lhs_normalized);
    const rhs_normalized = try normalizeRecentPathAlloc(alloc, rhs);
    defer alloc.free(rhs_normalized);
    const lhs_w = try std.unicode.utf8ToUtf16LeAlloc(alloc, lhs_normalized);
    defer alloc.free(lhs_w);
    const rhs_w = try std.unicode.utf8ToUtf16LeAlloc(alloc, rhs_normalized);
    defer alloc.free(rhs_w);
    const result = CompareStringOrdinal(
        lhs_w.ptr,
        @intCast(lhs_w.len),
        rhs_w.ptr,
        @intCast(rhs_w.len),
        1,
    );
    if (result == 0) return error.PathComparisonFailed;
    return result == 2;
}

/// Copy `text` for use as a jump-list item title, dropping the bidi controls
/// that reorder or isolate the text around them: the shell draws the title, so
/// leaving them in lets a seeded Recent entry render as a path it does not
/// point at.
pub fn buildTitleAlloc(alloc: Allocator, text: []const u8) ![]u8 {
    var view = std.unicode.Utf8View.init(text) catch {
        // Not valid UTF-8; nothing to reorder, so copy it through unchanged.
        return try alloc.dupe(u8, text);
    };

    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();

    var iter = view.iterator();
    while (iter.nextCodepointSlice()) |slice| {
        const cp = std.unicode.utf8Decode(slice) catch continue;
        if (paint_text.isBidiFormatting(cp)) continue;
        try out.writer.writeAll(slice);
    }
    return try out.toOwnedSlice();
}

pub fn buildWorkingDirectoryArgumentsAlloc(alloc: Allocator, path: []const u8) ![]u8 {
    if (!isRecentLocalPath(path)) return error.InvalidWorkingDirectory;
    const option = try std.fmt.allocPrint(alloc, "--working-directory={s}", .{path});
    defer alloc.free(option);

    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try Command.writeDirectArg(&out.writer, option);
    return try out.toOwnedSlice();
}

pub fn buildProfileArgumentsAlloc(alloc: Allocator, command: Command) ![]u8 {
    return buildProfileArgumentsWithLaunchConfigAlloc(alloc, command, "home", false);
}

/// `visual_studio_arg` is the `--visual-studio-profiles=` argument noctty
/// was started with, if any, which a Visual Studio shell's link passes on
/// (see `buildSelectorArgumentsAlloc`).
fn buildProfileArgumentsForProfileAlloc(
    alloc: Allocator,
    profile: *const windows_shell.Profile,
    visual_studio_arg: ?[]const u8,
) ![]u8 {
    switch (profile.kind) {
        .user, .vs_dev_cmd, .vs_dev_shell => return buildSelectorArgumentsAlloc(alloc, profile, visual_studio_arg),
        else => {},
    }
    if (profile.kind != .ssh) return buildProfileArgumentsAlloc(alloc, profile.command);
    var home_buf: [std.fs.max_path_bytes]u8 = undefined;
    const home = (try windows_ssh_hosts.userProfileDir(&home_buf)) orelse
        return error.UnsupportedProfileCommand;
    return buildProfileArgumentsWithLaunchConfigAlloc(alloc, profile.command, home, true);
}

/// A user profile's link names the profile instead of carrying its launch:
/// a jump-list link is stored on disk and can roam with the Windows profile,
/// so it must not hold the profile's environment. The new process reads the
/// same config files and runs the profile as its `default-profile`; the
/// empty `command` and `initial-command` undo any the files set, which would
/// win over it. A profile with no directory of its own starts at home, as
/// it does from the picker. A Visual Studio shell's link names it the same
/// way (`vs:<instance>:cmd`), as Windows Terminal's `wt -p`: the new process
/// asks Visual Studio again, so the link follows an install that moved. It
/// also passes on a `--visual-studio-profiles=` argument noctty was started
/// with, which decides whether a `vs:` key names a profile at all, as an
/// elevated relaunch does: noctty started with `--visual-studio-profiles=all`
/// over a file's `none` lists these shells, and a link without it would read
/// `none` again and start the automatic shell. Only that argument: a value
/// from the config files is left to the files, so a later edit of
/// `visual-studio-profiles` still reaches a window the link started.
fn buildSelectorArgumentsAlloc(
    alloc: Allocator,
    profile: *const windows_shell.Profile,
    visual_studio_arg: ?[]const u8,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try out.writer.writeAll("--single-instance=false --command= --initial-command= ");
    switch (profile.kind) {
        .vs_dev_cmd, .vs_dev_shell => if (visual_studio_arg) |arg| {
            try Command.writeDirectArg(&out.writer, arg);
            try out.writer.writeAll(" ");
        },
        else => {},
    }
    const selector = try std.fmt.allocPrint(alloc, "--default-profile={s}", .{profile.key});
    defer alloc.free(selector);
    try Command.writeDirectArg(&out.writer, selector);
    if (profile.working_directory == null) try out.writer.writeAll(" --working-directory=home");
    return try out.toOwnedSlice();
}

fn buildProfileArgumentsWithLaunchConfigAlloc(
    alloc: Allocator,
    command: Command,
    working_directory: []const u8,
    disable_shell_integration: bool,
) ![]u8 {
    const argv = switch (command) {
        .direct => |value| value,
        .shell => return error.UnsupportedProfileCommand,
    };
    if (argv.len == 0) return error.UnsupportedProfileCommand;

    var command_value: std.Io.Writer.Allocating = .init(alloc);
    defer command_value.deinit();
    try command_value.writer.writeAll("direct:");
    for (argv, 0..) |arg, index| {
        if (index > 0) try command_value.writer.writeByte(' ');
        try Command.writeDirectArg(&command_value.writer, arg);
    }

    const command_option = try std.fmt.allocPrint(
        alloc,
        "--command={s}",
        .{command_value.written()},
    );
    defer alloc.free(command_option);

    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    // Profile command arguments are intentionally excluded from the
    // single-instance forwarding allowlist. Keep this shell link in its own
    // process so the selected command reaches the new surface unchanged.
    try out.writer.writeAll("--single-instance=false ");
    // Match in-app profile launches: start at home instead of inheriting the caller's cwd.
    const working_directory_option = try std.fmt.allocPrint(
        alloc,
        "--working-directory={s}",
        .{working_directory},
    );
    defer alloc.free(working_directory_option);
    try Command.writeDirectArg(&out.writer, working_directory_option);
    try out.writer.writeByte(' ');
    if (disable_shell_integration) {
        try out.writer.writeAll("--shell-integration=none ");
    }
    try Command.writeDirectArg(&out.writer, command_option);
    try out.writer.writeByte(' ');
    const initial_command_option = try std.fmt.allocPrint(
        alloc,
        "--initial-command={s}",
        .{command_value.written()},
    );
    defer alloc.free(initial_command_option);
    try Command.writeDirectArg(&out.writer, initial_command_option);
    return try out.toOwnedSlice();
}

fn containsArguments(values: []const []const u8, arguments: []const u8) bool {
    for (values) |value| {
        if (std.mem.eql(u8, value, arguments)) return true;
    }
    return false;
}

fn recentSlotCount(slot_budget: UINT, recent_count: usize, profile_count: usize) usize {
    const slots: usize = slot_budget;
    if (slots == 0 or recent_count == 0) return 0;
    if (profile_count == 0 or slots == 1) return @min(recent_count, slots);
    const reserved_profiles = @min(slots - 1, profile_count);
    return @min(recent_count, slots - reserved_profiles);
}

fn profileSlotCount(slot_budget: UINT, recent_count: usize, profile_count: usize) usize {
    return @min(profile_count, @as(usize, slot_budget) -| recent_count);
}

fn nextRebuildRetryCount(current: u8) ?u8 {
    if (current >= max_rebuild_retries) return null;
    return current + 1;
}

const RemovedArguments = struct {
    items: std.ArrayListUnmanaged([]u8) = .empty,
    profile_keys: ProfileTombstones = .{},
    complete: bool = true,

    fn deinit(self: *RemovedArguments, alloc: Allocator) void {
        for (self.items.items) |item| alloc.free(item);
        self.items.deinit(alloc);
        self.profile_keys.deinit(alloc);
        self.* = .{};
    }

    /// Whether the user removed `item`'s link, matched by its profile key
    /// or by its arguments.
    fn includesProfile(self: *const RemovedArguments, item: ProfileItem) bool {
        return self.profile_keys.contains(item.key) or
            containsArguments(self.items.items, item.arguments);
    }
};

const ProfileItem = struct {
    key: []u8,
    title: []u8,
    arguments: []u8,

    fn deinit(self: *ProfileItem, alloc: Allocator) void {
        alloc.free(self.key);
        alloc.free(self.title);
        alloc.free(self.arguments);
        self.* = undefined;
    }
};

pub const JumpList = struct {
    alloc: Allocator,
    state_path: []u8,
    exe_path: ?[]u8,
    recents: RecentList,
    removed_recents: RecentList,
    hidden_profiles: ProfileTombstones,
    recent_events: RecentEventList = .{},
    profile_events: ProfileEventList = .{},
    pending_recent_additions: RecentList = .{},
    pending_recent_uses: RecentList = .{},
    pending_recent_events: RecentEventList = .{},
    pending_profile_events: ProfileEventList = .{},
    pending_profile_hides: ProfileTombstones = .{},
    pending_profile_uses: ProfileTombstones = .{},
    profiles: std.ArrayListUnmanaged(ProfileItem) = .empty,
    timer_id: ?UINT_PTR = null,
    persist_dirty: bool = false,
    persist_retry_count: u8 = 0,
    rebuild_dirty: bool = true,
    rebuild_retry_count: u8 = 0,
    com_disabled: bool = false,
    startup_profile_discovery_pending: bool = false,
    startup_profile_discovery_retry_count: u8 = 0,
    use_guards_rebuild_committed: bool = false,
    /// Bumped by every change that dirties the Shell list, so a commit
    /// built from an older copy of the model does not mark it clean.
    rebuild_seq: u64 = 0,
    rebuild_in_flight: ?InFlightRebuild = null,
    /// Commits handed to the runner whose result has not landed, including
    /// ones given up on.
    rebuild_outstanding: u32 = 0,
    watchdog_timer_id: ?UINT_PTR = null,
    /// Commits given up on since the last one that finished.
    rebuild_abandons: u8 = 0,
    next_rebuild_id: u64 = 0,
    /// Runs the commit on another thread; null runs it on the caller's.
    runner: ?RebuildRunner = null,

    pub fn init(alloc: Allocator, state_path: []const u8) !JumpList {
        const owned_state_path = try alloc.dupe(u8, state_path);
        errdefer alloc.free(owned_state_path);
        // Do not publish an empty taskbar list when an existing state file is
        // temporarily unreadable or a newer build's. Failing initialization
        // preserves the Shell's last committed list; a later process can
        // retry safely.
        const loaded = try loadStateForMergeAlloc(alloc, state_path);
        return .{
            .alloc = alloc,
            .state_path = owned_state_path,
            .exe_path = executablePathAlloc(alloc) catch |err| exe: {
                log.warn("jump list executable path unavailable err={}", .{err});
                break :exe null;
            },
            .recents = loaded.recents,
            .removed_recents = loaded.removed_recents,
            .hidden_profiles = loaded.hidden_profiles,
            .recent_events = loaded.recent_events,
            .profile_events = loaded.profile_events,
        };
    }

    pub fn deinit(self: *JumpList) void {
        self.stopWatchdog();
        self.stopTimer();
        if (self.persist_dirty) _ = self.persist();
        self.stopTimer();
        self.recents.deinit(self.alloc);
        self.removed_recents.deinit(self.alloc);
        self.hidden_profiles.deinit(self.alloc);
        self.recent_events.deinit(self.alloc);
        self.profile_events.deinit(self.alloc);
        self.pending_recent_additions.deinit(self.alloc);
        self.pending_recent_uses.deinit(self.alloc);
        self.pending_recent_events.deinit(self.alloc);
        self.pending_profile_events.deinit(self.alloc);
        self.pending_profile_hides.deinit(self.alloc);
        self.pending_profile_uses.deinit(self.alloc);
        self.clearProfiles();
        self.profiles.deinit(self.alloc);
        if (self.exe_path) |path| self.alloc.free(path);
        self.alloc.free(self.state_path);
        self.* = undefined;
    }

    pub fn startup(self: *JumpList) void {
        self.stopTimer();
        self.flush();
        self.startup_profile_discovery_pending = true;
        self.startup_profile_discovery_retry_count = 0;
        self.schedule();
    }

    pub fn startupProfileDiscoveryPending(self: *const JumpList) bool {
        return self.startup_profile_discovery_pending;
    }

    pub fn completeStartupProfileDiscovery(self: *JumpList) void {
        self.startup_profile_discovery_pending = false;
        self.startup_profile_discovery_retry_count = 0;
    }

    pub fn requestProfileDiscovery(self: *JumpList) void {
        self.startup_profile_discovery_pending = true;
        self.startup_profile_discovery_retry_count = 0;
        self.schedule();
    }

    pub fn retryStartupProfileDiscovery(self: *JumpList) void {
        if (!self.startup_profile_discovery_pending) return;
        if (nextRebuildRetryCount(self.startup_profile_discovery_retry_count)) |next| {
            self.startup_profile_discovery_retry_count = next;
            self.schedule();
        } else {
            log.warn("jump list profile discovery retries exhausted; waiting for a new host", .{});
        }
    }

    pub fn updateProfiles(
        self: *JumpList,
        profiles: []const windows_shell.Profile,
        visual_studio_arg: ?[]const u8,
    ) void {
        self.updateProfilesAlloc(profiles, visual_studio_arg) catch |err| {
            log.warn("jump list profile snapshot failed err={}", .{err});
        };
    }

    fn updateProfilesAlloc(
        self: *JumpList,
        profiles: []const windows_shell.Profile,
        visual_studio_arg: ?[]const u8,
    ) !void {
        var next: std.ArrayListUnmanaged(ProfileItem) = .empty;
        errdefer {
            for (next.items) |*item| item.deinit(self.alloc);
            next.deinit(self.alloc);
        }

        for (profiles) |profile| {
            // `profile-hidden`: the caller passes the shown profiles, and a
            // hidden one never gets a link either way.
            if (profile.hidden) continue;
            const title = try buildTitleAlloc(self.alloc, profile.label);
            const key = self.alloc.dupe(u8, profile.key) catch |err| {
                self.alloc.free(title);
                return err;
            };
            const arguments = buildProfileArgumentsForProfileAlloc(self.alloc, &profile, visual_studio_arg) catch |err| switch (err) {
                error.UnsupportedProfileCommand => {
                    self.alloc.free(key);
                    self.alloc.free(title);
                    continue;
                },
                else => {
                    self.alloc.free(key);
                    self.alloc.free(title);
                    return err;
                },
            };
            next.append(self.alloc, .{ .key = key, .title = title, .arguments = arguments }) catch |err| {
                self.alloc.free(key);
                self.alloc.free(title);
                self.alloc.free(arguments);
                return err;
            };
        }

        if (profileItemsEqual(self.profiles.items, next.items)) {
            for (next.items) |*item| item.deinit(self.alloc);
            next.deinit(self.alloc);
            return;
        }

        self.clearProfiles();
        self.profiles.deinit(self.alloc);
        self.profiles = next;
        self.markRebuildDirty();
        self.schedule();
    }

    pub fn noteProfileUsed(self: *JumpList, key: []const u8) void {
        const changed_ns = eventTimestamp();
        const removed = self.hidden_profiles.remove(self.alloc, key);
        _ = self.pending_profile_hides.remove(self.alloc, key);
        const recorded = self.pending_profile_uses.insert(self.alloc, key) catch |err| {
            log.warn("jump list profile-use snapshot failed err={}", .{err});
            return;
        };
        self.pending_profile_events.upsert(self.alloc, key, .used, changed_ns) catch |err| {
            log.warn("jump list profile event snapshot failed err={}", .{err});
            return;
        };
        _ = removed;
        _ = recorded;
        self.persist_dirty = true;
        self.persist_retry_count = 0;
        self.markRebuildDirty();
        self.schedule();
    }

    pub fn noteRecent(self: *JumpList, path: []const u8) void {
        if (!isRecentLocalPath(path)) return;
        const normalized = normalizeRecentPathAlloc(self.alloc, path) catch |err| {
            log.warn("jump list recent normalization failed err={}", .{err});
            return;
        };
        defer self.alloc.free(normalized);
        const changed_ns = eventTimestamp();
        const reinstated = self.removed_recents.removePath(self.alloc, normalized) catch |err| {
            log.warn("jump list recent reinstatement failed err={}", .{err});
            return;
        };
        _ = self.pending_recent_uses.insert(self.alloc, normalized) catch |err| {
            log.warn("jump list recent-use snapshot failed err={}", .{err});
            return;
        };
        const changed = self.recents.insert(self.alloc, normalized) catch |err| {
            log.warn("jump list recent update failed err={}", .{err});
            return;
        };
        // A pwd report is also a use event when this process's stale MRU
        // already has the path at the front. Record it so a newer tombstone
        // written by another process is removed during the next merge.
        const recorded = self.pending_recent_additions.insert(self.alloc, normalized) catch |err| {
            log.warn("jump list recent persistence snapshot failed err={}", .{err});
            return;
        };
        self.pending_recent_events.upsert(self.alloc, normalized, .used, changed_ns) catch |err| {
            log.warn("jump list recent event snapshot failed err={}", .{err});
            return;
        };
        self.persist_dirty = true;
        self.persist_retry_count = 0;
        if (changed or reinstated or recorded) {
            self.markRebuildDirty();
        }
        // Directory activity is an external recovery trigger after the
        // bounded startup discovery retries have been exhausted.
        if (self.startup_profile_discovery_pending and
            self.startup_profile_discovery_retry_count == max_rebuild_retries)
        {
            self.startup_profile_discovery_retry_count = 0;
        }
        self.schedule();
    }

    pub fn handleTimer(self: *JumpList, timer_id: UINT_PTR) bool {
        if (self.watchdog_timer_id) |watchdog| {
            if (timer_id == watchdog) {
                // A commit outlived its wait: `startRebuild` replaces it.
                self.stopWatchdog();
                self.flush();
                return true;
            }
        }
        if (self.timer_id == null or timer_id != self.timer_id.?) return false;
        self.stopTimer();
        self.flush();
        return true;
    }

    pub fn flush(self: *JumpList) void {
        if (self.rebuild_dirty and !self.com_disabled) self.startRebuild();
        const persisted = if (self.persist_dirty) self.persist() else true;
        if (persisted) {
            self.persist_retry_count = 0;
        } else if (nextRebuildRetryCount(self.persist_retry_count)) |next| {
            self.persist_retry_count = next;
            self.schedule();
        } else {
            log.warn("jump list persistence retries exhausted; waiting for a model change", .{});
        }
        self.finishUseGuards(persisted);
    }

    fn finishUseGuards(self: *JumpList, persisted: bool) void {
        // A commit still out (one given up on included) was built with these
        // guards; its removals are applied against them when it lands.
        if (self.rebuild_outstanding > 0) return;
        if (self.use_guards_rebuild_committed and persisted) {
            self.pending_recent_uses.deinit(self.alloc);
            self.pending_profile_uses.deinit(self.alloc);
            self.use_guards_rebuild_committed = false;
        }
    }

    /// Re-arm the debounce if the deferred startup profile discovery still
    /// has not found a host. Called when one is created, so an
    /// `initial-window=false` launch is not stranded without a Profiles
    /// category until something else happens to dirty the model.
    pub fn scheduleIfStartupPending(self: *JumpList) void {
        if (self.startup_profile_discovery_pending) {
            self.startup_profile_discovery_retry_count = 0;
            self.schedule();
        }
    }

    fn schedule(self: *JumpList) void {
        self.stopTimer();
        const timer_id = SetTimer(null, 0, debounce_ms, null);
        if (timer_id == 0) {
            log.warn("jump list debounce timer unavailable", .{});
            return;
        }
        self.timer_id = timer_id;
    }

    fn stopTimer(self: *JumpList) void {
        if (self.timer_id) |timer_id| {
            _ = KillTimer(null, timer_id);
            self.timer_id = null;
        }
    }

    fn armWatchdog(self: *JumpList, ms: u64) void {
        self.stopWatchdog();
        const timer_id = SetTimer(null, 0, @intCast(@min(ms, std.math.maxInt(UINT))), null);
        if (timer_id == 0) {
            log.warn("jump list rebuild watchdog unavailable", .{});
            return;
        }
        self.watchdog_timer_id = timer_id;
    }

    fn stopWatchdog(self: *JumpList) void {
        if (self.watchdog_timer_id) |timer_id| {
            _ = KillTimer(null, timer_id);
            self.watchdog_timer_id = null;
        }
    }

    /// Serialize the cross-process read-modify-write transaction, reload the
    /// latest snapshot, and apply only this process's pending model events.
    /// This preserves another process's newer entries without letting a stale
    /// in-memory snapshot overwrite them.
    fn persist(self: *JumpList) bool {
        if (std.fs.path.dirname(self.state_path)) |directory| {
            std.Io.Dir.createDirAbsolute(global.io(), directory, .default_dir) catch |err| switch (err) {
                error.PathAlreadyExists => {},
                else => {
                    log.warn("jump list recent directory create failed path={s} err={}", .{ directory, err });
                    return false;
                },
            };
        }

        const lock_path = std.fmt.allocPrint(self.alloc, "{s}.lock", .{self.state_path}) catch |err| {
            log.warn("jump list state lock path allocation failed err={}", .{err});
            return false;
        };
        defer self.alloc.free(lock_path);
        // One attempt, on the UI thread's flush timer and at quit (re-check
        // item 34): a lock file another program holds, or one left pending
        // delete, fails this persist at once (`FileBusy`), and `flush`
        // retries it, where std 0.17 would wait about four seconds first.
        const lock_file = sys.dirCreateFileOnce(std.Io.Dir.cwd(), lock_path, .{
            .read = true,
            .truncate = false,
            .lock = .exclusive,
            .lock_nonblocking = true,
        }) catch |err| {
            log.warn("jump list state lock unavailable path={s} err={}", .{ lock_path, err });
            return false;
        };
        defer lock_file.close(global.io());

        var merged = loadStateForMergeAlloc(self.alloc, self.state_path) catch |err| {
            log.warn("jump list state reload failed; preserving prior snapshot path={s} err={}", .{
                self.state_path,
                err,
            });
            return false;
        };
        defer merged.deinit(self.alloc);
        self.assignPendingEventSequences(&merged) catch |err| {
            log.warn("jump list event ordering failed err={}", .{err});
            return false;
        };
        self.applyPendingState(&merged, eventTimestamp()) catch |err| {
            log.warn("jump list state merge failed err={}", .{err});
            return false;
        };

        const bounded = encodeRecentStateBoundedAlloc(self.alloc, &merged) catch |err| {
            log.warn("jump list recent encode failed err={}", .{err});
            return false;
        };
        defer self.alloc.free(bounded.bytes);
        if (bounded.pruned_records > 0) {
            log.warn("jump list state pruned to persistence budget records={}", .{bounded.pruned_records});
        }
        // The bounded encoder can prune visible model entries. Compare after
        // pruning so a committed Shell list cannot remain stale.
        const model_changed = !recentListsEqual(&self.recents, &merged.recents) or
            !recentListsEqual(&self.removed_recents, &merged.removed_recents) or
            !profileTombstonesEqual(&self.hidden_profiles, &merged.hidden_profiles);

        const temporary_path = std.fmt.allocPrint(
            self.alloc,
            "{s}.tmp-{x}-{x}",
            .{ self.state_path, GetCurrentProcessId(), @as(u64, @bitCast(std.Io.Timestamp.now(global.io(), .real).toMilliseconds())) },
        ) catch |err| {
            log.warn("jump list recent temp path allocation failed err={}", .{err});
            return false;
        };
        defer self.alloc.free(temporary_path);

        persistence.writeFileAtomic(self.state_path, temporary_path, bounded.bytes) catch |err| {
            log.warn("jump list recent write failed path={s} err={}", .{ self.state_path, err });
            return false;
        };

        self.recents.deinit(self.alloc);
        self.recents = merged.recents;
        merged.recents = .{};
        self.removed_recents.deinit(self.alloc);
        self.removed_recents = merged.removed_recents;
        merged.removed_recents = .{};
        self.hidden_profiles.deinit(self.alloc);
        self.hidden_profiles = merged.hidden_profiles;
        merged.hidden_profiles = .{};
        self.recent_events.deinit(self.alloc);
        self.recent_events = merged.recent_events;
        merged.recent_events = .{};
        self.profile_events.deinit(self.alloc);
        self.profile_events = merged.profile_events;
        merged.profile_events = .{};

        self.pending_recent_additions.deinit(self.alloc);
        self.pending_recent_events.deinit(self.alloc);
        self.pending_profile_events.deinit(self.alloc);
        self.pending_profile_hides.deinit(self.alloc);
        self.persist_dirty = false;
        if (model_changed) {
            self.markRebuildDirty();
            self.schedule();
        }
        return true;
    }

    fn applyPendingState(self: *const JumpList, merged: *LoadedState, now_ns: i64) !void {
        var recent_accepted: usize = 0;
        for (self.pending_recent_events.items.items) |event| {
            if (try merged.recent_events.latest(self.alloc, event.path)) |latest| {
                const known = try self.recent_events.latest(self.alloc, event.path);
                if (savedEventWins(latest, event, known, now_ns)) continue;
            }
            switch (event.kind) {
                .used => {
                    _ = try merged.removed_recents.removePath(self.alloc, event.path);
                },
                .removed => {
                    _ = try merged.recents.removePath(self.alloc, event.path);
                    _ = try merged.removed_recents.insert(self.alloc, event.path);
                },
            }
            try merged.recent_events.upsertOrdered(
                self.alloc,
                event.path,
                event.kind,
                event.changed_ns,
                event.order_seq,
                .merge,
            );
            recent_accepted += 1;
        }
        var profile_accepted: usize = 0;
        for (self.pending_profile_events.items.items) |event| {
            if (merged.profile_events.latest(event.key)) |latest| {
                const known = self.profile_events.latest(event.key);
                if (savedEventWins(latest, event, known, now_ns)) continue;
            }
            switch (event.kind) {
                .hidden => _ = try merged.hidden_profiles.insert(self.alloc, event.key),
                .used => _ = merged.hidden_profiles.remove(self.alloc, event.key),
            }
            try merged.profile_events.upsertOrdered(
                self.alloc,
                event.key,
                event.kind,
                event.changed_ns,
                event.order_seq,
                .merge,
            );
            profile_accepted += 1;
        }
        inline for (.{ &merged.recent_events, &merged.profile_events }, .{ recent_accepted, profile_accepted }) |list, accepted| {
            try self.clampMergedEvents(list.items.items, accepted, now_ns);
            try list.trim(self.alloc, .merge, merged);
        }
        try self.rebuildMergedRecents(merged);
    }

    // A merge appends accepted actions after the surviving saved records.
    // A rollback can split either group. Put comparable actions on the same
    // UTC tick when necessary so eventOrderAfter breaks the tie by counter.
    fn clampMergedEvents(self: *const JumpList, events: anytype, accepted: usize, now_ns: i64) !void {
        const saved_count = events.len - accepted;
        const Event = std.meta.Child(@TypeOf(events));
        const capacity = if (Event == RecentEvent) max_recents * 2 else max_profile_events;
        // Both the saved list and the pending list were bounded before merge.
        var actions: [capacity * 2]*Event = undefined;
        var count: usize = 0;
        var prior: [capacity]*Event = undefined;
        var prior_count: usize = 0;
        const pending = events[saved_count..];
        const now_seq = for (pending) |event| {
            if (hasActionCounter(event)) break eventSequence();
        } else 0;
        for (events[0..saved_count]) |*event| {
            // The loaded snapshot and counters from a prior boot predate
            // all our actions, even if UTC caught up before the flush.
            const comparable = now_seq != 0 and hasActionCounter(event.*);
            if (accepted == 0 or (comparable and event.order_seq > now_seq) or
                (!comparable and eventUtc(event.changed_ns, event.order_seq) > now_ns) or
                try self.alreadyObserved(event.*))
            {
                prior[prior_count] = event;
                prior_count += 1;
            } else if (comparable) {
                actions[count] = event;
                count += 1;
            }
        }
        for (pending) |*event| {
            if (!hasActionCounter(event.*)) continue;
            actions[count] = event;
            count += 1;
        }

        // Walk from newest to oldest without rearranging the stored lists.
        // An earlier pending use must never lower the time of a later save.
        std.mem.sort(*Event, actions[0..count], {}, struct {
            fn newer(_: void, a: *Event, b: *Event) bool {
                if (a.order_seq != b.order_seq) return a.order_seq > b.order_seq;
                return a.changed_ns > b.changed_ns;
            }
        }.newer);
        var limit = now_ns;
        for (actions[0..count]) |event| {
            limit = @min(limit, eventUtc(event.changed_ns, event.order_seq));
            event.changed_ns = eventStamp(limit, true);
        }

        // Leave room for the tag before the earliest adjusted pending time.
        var fallback = now_ns;
        for (pending) |*event| {
            const utc = eventUtc(event.changed_ns, event.order_seq);
            if (utc > now_ns) event.changed_ns = eventStamp(now_ns, false);
            fallback = @min(fallback, @min(now_ns, utc) -| 2);
        }

        // The snapshot can span multiple boots. Preserve its UTC order
        // instead of breaking a newly created tie with unrelated counters.
        for (prior[0..prior_count]) |event| {
            if (eventUtc(event.changed_ns, event.order_seq) > fallback) break;
        } else return;
        std.mem.sort(*Event, prior[0..prior_count], {}, struct {
            fn older(_: void, a: *Event, b: *Event) bool {
                return eventOrderAfter(b.changed_ns, b.order_seq, a.changed_ns, a.order_seq);
            }
        }.older);
        while (prior_count > 0) {
            prior_count -= 1;
            const event = prior[prior_count];
            if (eventUtc(event.changed_ns, event.order_seq) <= fallback) break;
            event.changed_ns = eventStamp(fallback, hasActionCounter(event.*));
            fallback -|= 2;
        }
    }

    fn alreadyObserved(self: *const JumpList, event: anytype) !bool {
        if (@TypeOf(event) == RecentEvent) {
            // Most merges see the same normalized bytes on both sides.
            // Avoid allocating UTF-16 buffers for every pair of paths.
            for (self.recent_events.items.items) |old| {
                if (old.order_seq != event.order_seq or old.kind != event.kind) continue;
                if (std.mem.eql(u8, old.path, event.path) or
                    try pathsEqualIgnoreCase(self.alloc, old.path, event.path)) return true;
            }
            return false;
        }
        const old = self.profile_events.latest(event.key) orelse return false;
        return old.kind == event.kind and old.order_seq == event.order_seq;
    }

    fn assignPendingEventSequences(self: *JumpList, merged: *const LoadedState) !void {
        // Only fall back to locked save order if the counter is unavailable.
        var sequence: u64 = 0;
        inline for (.{ merged.recent_events.items.items, merged.profile_events.items.items }) |events| {
            for (events) |event| sequence = @max(sequence, event.order_seq);
        }
        inline for (.{ self.pending_recent_events.items.items, self.pending_profile_events.items.items }) |events| {
            for (events) |*event| {
                if (hasActionCounter(event.*)) continue;
                sequence = std.math.add(u64, sequence, 1) catch return error.EventSequenceExhausted;
                if (hasCounterTag(sequence)) sequence += 1;
                event.order_seq = sequence;
            }
        }
    }

    fn savedEventWins(saved: anytype, pending: @TypeOf(saved), known: ?@TypeOf(saved), now_ns: i64) bool {
        // The last successful load or save predates all pending events.
        // Its counter may belong to a previous boot. An unseen replacement
        // by a concurrent writer belongs to this boot, regardless of UTC.
        if (hasActionCounter(pending) and hasActionCounter(saved)) {
            if (known) |old| {
                if (old.kind == saved.kind and old.order_seq == saved.order_seq) return false;
            }
            return saved.order_seq > pending.order_seq;
        }
        // Older writers only recorded UTC and a sequence assigned at save.
        if (eventUtc(saved.changed_ns, saved.order_seq) > now_ns and eventUtc(pending.changed_ns, pending.order_seq) <= now_ns) return false;
        return eventOrderAfter(saved.changed_ns, saved.order_seq, pending.changed_ns, pending.order_seq);
    }

    fn rebuildMergedRecents(self: *const JumpList, merged: *LoadedState) !void {
        var next: RecentList = .{};
        errdefer next.deinit(self.alloc);

        while (next.items.items.len < max_recents) {
            var chosen: ?usize = null;
            for (merged.recent_events.items.items, 0..) |event, index| {
                if (event.kind != .used or
                    !isRecentLocalPath(event.path) or
                    try merged.removed_recents.contains(self.alloc, event.path) or
                    try next.contains(self.alloc, event.path)) continue;
                const current = if (chosen) |value| merged.recent_events.items.items[value] else {
                    chosen = index;
                    continue;
                };
                if (!eventOrderAfter(
                    current.changed_ns,
                    current.order_seq,
                    event.changed_ns,
                    event.order_seq,
                )) chosen = index;
            }
            const index = chosen orelse break;
            try next.appendLoaded(self.alloc, merged.recent_events.items.items[index].path);
        }

        // Preserve legacy schema-v1 entries until they receive a timestamped
        // use/removal event. They follow all globally ordered event entries.
        for (merged.recents.items.items) |path| {
            if (next.items.items.len >= max_recents) break;
            if (try merged.recent_events.latest(self.alloc, path) != null) continue;
            try next.appendLoaded(self.alloc, path);
        }

        merged.recents.deinit(self.alloc);
        merged.recents = next;
    }

    fn clearProfiles(self: *JumpList) void {
        for (self.profiles.items) |*item| item.deinit(self.alloc);
        self.profiles.clearRetainingCapacity();
    }

    fn markRebuildDirty(self: *JumpList) void {
        self.rebuild_retry_count = 0;
        self.rebuild_dirty = true;
        self.rebuild_seq +%= 1;
    }

    /// Commit the Shell list from a copy of the model, on the runner's
    /// thread when there is one. The commit took 33-46 ms of the UI
    /// thread after every directory change here (CommitList alone about
    /// 9 ms), so it does not run there unless no thread can.
    fn startRebuild(self: *JumpList) void {
        if (self.rebuild_in_flight) |in_flight| {
            // Its completion re-checks `rebuild_seq`. One that never ends
            // must not keep the list from updating again.
            // Its watchdog replaces it once the wait is over.
            const wait_ms = rebuildAbandonMs(self.rebuild_abandons);
            const elapsed_ms = sys.GetTickCount64() -| in_flight.started_ms;
            if (elapsed_ms < wait_ms) {
                if (self.watchdog_timer_id == null) self.armWatchdog(wait_ms - elapsed_ms);
                return;
            }
            log.warn("jump list rebuild unfinished after {d} ms; starting another", .{wait_ms});
            // A wedged worker never exits; wait longer each time so a hung
            // Shell does not collect one thread per interval.
            self.rebuild_abandons +|= 1;
        }
        const job = self.snapshotRebuild() catch |err| {
            self.rebuildFailed(err);
            return;
        };
        self.next_rebuild_id +%= 1;
        job.id = self.next_rebuild_id;
        self.rebuild_in_flight = .{ .id = job.id, .started_ms = sys.GetTickCount64() };
        if (self.runner) |runner| {
            job.handed_off = true;
            if (runner.start(runner.ctx, job)) {
                self.rebuild_outstanding += 1;
                // Replaces the commit if it hangs or its result is lost.
                self.armWatchdog(rebuildAbandonMs(self.rebuild_abandons));
                return;
            }
            job.handed_off = false;
            log.warn("jump list rebuild thread unavailable; rebuilding on this thread", .{});
        }
        job.run();
        self.completeRebuild(job);
        job.deinit();
    }

    fn snapshotRebuild(self: *const JumpList) !*RebuildJob {
        const exe_path = self.exe_path orelse return error.ExecutableUnavailable;
        var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        errdefer arena.deinit();
        const alloc = arena.allocator();
        const job = try alloc.create(RebuildJob);
        job.* = .{
            .arena = undefined,
            .seq = self.rebuild_seq,
            .exe_w = try std.unicode.utf8ToUtf16LeAllocZ(alloc, exe_path),
            .recents = try copyStringList(RecentList, alloc, &self.recents),
            .recent_uses = try copyStringList(RecentList, alloc, &self.pending_recent_uses),
            .hidden_profiles = try copyStringList(ProfileTombstones, alloc, &self.hidden_profiles),
            .profile_uses = try copyStringList(ProfileTombstones, alloc, &self.pending_profile_uses),
            .profiles = try alloc.alloc(ProfileItem, self.profiles.items.len),
        };
        for (self.profiles.items, job.profiles) |item, *copy| copy.* = .{
            .key = try alloc.dupe(u8, item.key),
            .title = try alloc.dupe(u8, item.title),
            .arguments = try alloc.dupe(u8, item.arguments),
        };
        job.arena = arena;
        return job;
    }

    /// Apply a finished rebuild to the model. Runs on the UI thread; the
    /// caller still owns `job`.
    pub fn completeRebuild(self: *JumpList, job: *const RebuildJob) void {
        const current = if (self.rebuild_in_flight) |in_flight| in_flight.id == job.id else false;
        if (current) {
            self.rebuild_in_flight = null;
            self.stopWatchdog();
        }
        if (job.handed_off) self.rebuild_outstanding -|= 1;
        self.rebuild_abandons = 0;
        // As before the move off the UI thread, removals BeginList reported
        // are recorded even when the commit itself failed.
        self.applyRemoved(&job.removed) catch |err| {
            log.warn("jump list removal snapshot failed err={}", .{err});
        };
        if (job.result) |_| {
            if (current and job.seq == self.rebuild_seq) {
                self.rebuild_dirty = false;
                self.rebuild_retry_count = 0;
                self.use_guards_rebuild_committed = true;
            } else {
                // Built from an older model, or an abandoned commit that
                // landed after a newer one.
                self.markRebuildDirty();
                self.schedule();
            }
        } else |err| {
            if (current) self.rebuildFailed(err);
        }
        if (self.persist_dirty) self.schedule();
        self.finishUseGuards(!self.persist_dirty);
    }

    fn rebuildFailed(self: *JumpList, err: anyerror) void {
        switch (err) {
            error.ComNotInitialized => {
                self.com_disabled = true;
                log.warn("jump list COM unavailable; disabling rebuilds for this process", .{});
            },
            else => {
                log.warn("jump list rebuild unavailable err={}", .{err});
                if (nextRebuildRetryCount(self.rebuild_retry_count)) |next| {
                    self.rebuild_retry_count = next;
                    self.schedule();
                } else {
                    log.warn("jump list rebuild retries exhausted; waiting for a model change", .{});
                }
            },
        }
    }

    /// Record the entries the user removed from the Shell list: removed
    /// directories become tombstones and removed profiles are hidden,
    /// unless the item was used since the last commit.
    fn applyRemoved(self: *JumpList, removed: *const RemovedArguments) !void {
        // Only these: an earlier removal still waiting to be saved keeps the
        // time it was made, so a later use in another process outranks it.
        var removals: RecentList = .{};
        defer removals.deinit(self.alloc);
        if (try self.recents.removeArguments(
            self.alloc,
            removed.items.items,
            &self.pending_recent_uses,
            &removals,
        )) {
            for (removals.items.items) |path| {
                _ = try self.removed_recents.insert(self.alloc, path);
                _ = self.pending_recent_additions.removePath(self.alloc, path) catch false;
                try self.pending_recent_events.upsert(
                    self.alloc,
                    path,
                    .removed,
                    eventTimestamp(),
                );
            }
            self.persist_dirty = true;
            self.persist_retry_count = 0;
        }
        for (self.profiles.items) |item| {
            if (!removed.includesProfile(item)) continue;
            if (self.pending_profile_uses.contains(item.key)) continue;
            if (try self.hidden_profiles.insert(self.alloc, item.key)) {
                _ = try self.pending_profile_hides.insert(self.alloc, item.key);
                try self.pending_profile_events.upsert(
                    self.alloc,
                    item.key,
                    .hidden,
                    eventTimestamp(),
                );
                self.persist_dirty = true;
                self.persist_retry_count = 0;
            }
        }
    }
};

/// Starts a rebuild on another thread. `start` takes ownership of `job`
/// when it returns true and must hand it back through
/// `JumpList.completeRebuild` on the UI thread, then `RebuildJob.deinit`.
pub const RebuildRunner = struct {
    ctx: *anyopaque,
    start: *const fn (ctx: *anyopaque, job: *RebuildJob) bool,
};

const InFlightRebuild = struct {
    id: u64,
    started_ms: u64,
};

/// How long a commit may run before another replaces it: far longer than
/// one takes when it works, doubling per commit already given up on, up to
/// about 10 minutes.
fn rebuildAbandonMs(abandons: u8) u64 {
    const doublings: u6 = @intCast(@min(abandons, 6));
    return @as(u64, 10 * std.time.ms_per_s) << doublings;
}

/// One Shell list commit, built from a copy of the model so it can run on a
/// thread of its own. Everything lives in `arena`, so it borrows nothing
/// from the JumpList and may outlive it.
pub const RebuildJob = struct {
    arena: std.heap.ArenaAllocator,
    id: u64 = 0,
    /// `JumpList.rebuild_seq` when the copy was taken.
    seq: u64,
    exe_w: [:0]u16,
    recents: RecentList,
    recent_uses: RecentList,
    hidden_profiles: ProfileTombstones,
    profile_uses: ProfileTombstones,
    profiles: []ProfileItem,
    /// What BeginList reported the user removed since the last commit.
    removed: RemovedArguments = .{},
    /// Went to the runner's thread rather than running inline.
    handed_off: bool = false,
    result: anyerror!void = error.NotStarted,

    pub fn deinit(self: *RebuildJob) void {
        var arena = self.arena;
        arena.deinit();
    }

    /// Worker side: the commit in a single-threaded apartment of this
    /// thread's own, so no interface crosses apartments.
    pub fn runInOwnApartment(self: *RebuildJob) void {
        const hr = sys.CoInitializeEx(null, COINIT_APARTMENTTHREADED);
        if (hr < 0) {
            // Retried like any failed commit; ComNotInitialized would turn
            // the jump list off for the whole process.
            log.warn("jump list rebuild apartment unavailable hr=0x{x}", .{@as(u32, @bitCast(hr))});
            self.result = error.RebuildApartmentUnavailable;
            return;
        }
        defer sys.CoUninitialize();
        self.run();
    }

    /// The commit in the calling thread's apartment.
    pub fn run(self: *RebuildJob) void {
        self.result = self.commit();
    }

    /// The filtering `JumpList.applyRemoved` does to the model, applied to
    /// this copy so the list committed now leaves the removed items out.
    fn dropRemoved(self: *RebuildJob) !void {
        const alloc = self.arena.allocator();
        var removals: RecentList = .{};
        _ = try self.recents.removeArguments(alloc, self.removed.items.items, &self.recent_uses, &removals);
        for (self.profiles) |item| {
            if (!self.removed.includesProfile(item)) continue;
            if (self.profile_uses.contains(item.key)) continue;
            _ = try self.hidden_profiles.insert(alloc, item.key);
        }
    }

    fn commit(self: *RebuildJob) !void {
        const alloc = self.arena.allocator();
        const aumid_w = std.unicode.utf8ToUtf16LeStringLiteral(win32_aumid.aumid_utf8);

        var raw_destination: ?*anyopaque = null;
        const create_hr = CoCreateInstance(
            &CLSID_DestinationList,
            null,
            CLSCTX_INPROC_SERVER,
            &IID_ICustomDestinationList,
            &raw_destination,
        );
        if (create_hr == CO_E_NOTINITIALIZED) return error.ComNotInitialized;
        if (create_hr < 0 or raw_destination == null) return error.DestinationListUnavailable;
        const destination = ICustomDestinationList.fromRaw(raw_destination.?);
        defer destination.release();

        if (destination.vtbl.SetAppID(destination.asRaw(), aumid_w) < 0) {
            return error.SetAppIdFailed;
        }

        var slot_budget: UINT = 0;
        var raw_removed: ?*anyopaque = null;
        if (destination.vtbl.BeginList(
            destination.asRaw(),
            &slot_budget,
            &IID_IObjectArray,
            &raw_removed,
        ) < 0) return error.BeginListFailed;

        var transaction_open = true;
        defer if (transaction_open) {
            const abort_hr = destination.vtbl.AbortList(destination.asRaw());
            if (abort_hr < 0) log.debug("jump list AbortList failed hr=0x{x}", .{@as(u32, @bitCast(abort_hr))});
        };

        if (raw_removed) |raw| {
            const removed = IObjectArray.fromRaw(raw);
            defer removed.release();
            self.removed = try readRemovedArguments(alloc, removed);
        }
        try self.dropRemoved();
        if (!self.removed.complete) return error.RemovedDestinationsIncomplete;

        var visible_profile_count: usize = 0;
        for (self.profiles) |item| {
            if (!self.hidden_profiles.contains(item.key)) visible_profile_count += 1;
        }
        const recent_count = recentSlotCount(
            slot_budget,
            self.recents.items.items.len,
            visible_profile_count,
        );
        if (recent_count > 0) {
            try appendRecentCategory(alloc, destination, self.exe_w, self.recents.items.items[0..recent_count]);
        }
        const profile_count = profileSlotCount(slot_budget, recent_count, visible_profile_count);
        if (profile_count > 0) {
            try appendProfilesCategory(alloc, destination, self.exe_w, self.profiles, &self.hidden_profiles, profile_count);
        }
        // Named layouts (C17, #133) will add a third category here, built
        // from win32_layouts.listNamesAlloc + launchArgvAlloc rather than
        // any layout enumeration of our own.

        if (destination.vtbl.CommitList(destination.asRaw()) < 0) return error.CommitListFailed;
        transaction_open = false;
    }
};

/// A copy of `list`, a `RecentList` or `ProfileTombstones`, whose strings
/// `alloc` owns.
fn copyStringList(comptime List: type, alloc: Allocator, list: *const List) !List {
    var copy: List = .{};
    try copy.items.ensureTotalCapacity(alloc, list.items.items.len);
    for (list.items.items) |item| copy.items.appendAssumeCapacity(try alloc.dupe(u8, item));
    return copy;
}

fn appendRecentCategory(
    alloc: Allocator,
    destination: *ICustomDestinationList,
    exe_w: [:0]const u16,
    paths: []const []const u8,
) !void {
    const collection = try createObjectCollection();
    defer collection.release();

    for (paths) |path| {
        const title = try buildTitleAlloc(alloc, path);
        defer alloc.free(title);
        const arguments = try buildWorkingDirectoryArgumentsAlloc(alloc, path);
        defer alloc.free(arguments);
        const link = try createShellLink(alloc, exe_w, arguments, title, path, null);
        defer link.release();
        if (collection.addObject(link.asRaw()) < 0) return error.AddRecentLinkFailed;
    }

    const category = std.unicode.utf8ToUtf16LeStringLiteral("Recent");
    if (destination.vtbl.AppendCategory(destination.asRaw(), category, collection.asArray()) < 0) {
        return error.AppendRecentCategoryFailed;
    }
}

fn appendProfilesCategory(
    alloc: Allocator,
    destination: *ICustomDestinationList,
    exe_w: [:0]const u16,
    profiles: []const ProfileItem,
    hidden_profiles: *const ProfileTombstones,
    count: usize,
) !void {
    const collection = try createObjectCollection();
    defer collection.release();

    var appended: usize = 0;
    for (profiles) |item| {
        if (hidden_profiles.contains(item.key)) continue;
        if (appended == count) break;
        const link = try createShellLink(alloc, exe_w, item.arguments, item.title, null, item.key);
        defer link.release();
        if (collection.addObject(link.asRaw()) < 0) return error.AddProfileLinkFailed;
        appended += 1;
    }

    const category = std.unicode.utf8ToUtf16LeStringLiteral("Profiles");
    if (destination.vtbl.AppendCategory(destination.asRaw(), category, collection.asArray()) < 0) {
        return error.AppendProfilesCategoryFailed;
    }
}

fn readRemovedArguments(
    alloc: Allocator,
    removed: *IObjectArray,
) !RemovedArguments {
    var result: RemovedArguments = .{};
    errdefer result.deinit(alloc);

    var count: UINT = 0;
    if (removed.vtbl.GetCount(removed.asRaw(), &count) < 0) {
        log.debug("jump list removed item count unavailable", .{});
        result.complete = false;
        return result;
    }
    const arguments_buffer = try alloc.alloc(u16, max_shell_link_chars);
    defer alloc.free(arguments_buffer);

    for (0..count) |index| {
        var raw_link: ?*anyopaque = null;
        const get_hr = removed.vtbl.GetAt(
            removed.asRaw(),
            @intCast(index),
            &IID_IShellLinkW,
            &raw_link,
        );
        if (get_hr == E_NOINTERFACE) continue;
        if (get_hr < 0 or raw_link == null) {
            log.debug("jump list removed item ignored index={d} hr=0x{x}", .{
                index,
                @as(u32, @bitCast(get_hr)),
            });
            result.complete = false;
            continue;
        }
        const link = IShellLinkW.fromRaw(raw_link.?);
        defer link.release();

        const arguments = try readRemovedLinkText(alloc, link, "GetArguments", "arguments", arguments_buffer, index) orelse {
            result.complete = false;
            continue;
        };
        var arguments_owned = true;
        errdefer if (arguments_owned) alloc.free(arguments);
        try result.items.append(alloc, arguments);
        arguments_owned = false;

        const description = try readRemovedLinkText(alloc, link, "GetDescription", "description", arguments_buffer, index) orelse {
            result.complete = false;
            continue;
        };
        defer alloc.free(description);
        if (std.mem.startsWith(u8, description, profile_description_prefix)) {
            const key = description[profile_description_prefix.len..];
            _ = try result.profile_keys.insert(alloc, key);
        }
    }
    return result;
}

/// One string of a removed link (`getter` is `GetArguments` or
/// `GetDescription`), read through `buffer`. Null, logged as `what`, when it
/// cannot be read, is longer than `buffer` or is not valid UTF-16.
fn readRemovedLinkText(
    alloc: Allocator,
    link: *IShellLinkW,
    comptime getter: []const u8,
    comptime what: []const u8,
    buffer: []u16,
    index: usize,
) Allocator.Error!?[]u8 {
    @memset(buffer, 0);
    if (@field(link.vtbl, getter)(link.asRaw(), buffer.ptr, @intCast(buffer.len)) < 0) {
        log.debug("jump list removed link " ++ what ++ " unavailable index={d}", .{index});
        return null;
    }
    const len = std.mem.indexOfScalar(u16, buffer, 0) orelse {
        log.debug("jump list removed link " ++ what ++ " too long index={d}", .{index});
        return null;
    };
    return std.unicode.utf16LeToUtf8Alloc(alloc, buffer[0..len]) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            log.debug("jump list removed link " ++ what ++ " invalid index={d} err={}", .{ index, err });
            return null;
        },
    };
}

fn createShellLink(
    alloc: Allocator,
    exe_w: [:0]const u16,
    arguments: []const u8,
    title: []const u8,
    working_directory: ?[]const u8,
    profile_key: ?[]const u8,
) !*IShellLinkW {
    var raw_link: ?*anyopaque = null;
    const create_hr = CoCreateInstance(
        &CLSID_ShellLink,
        null,
        CLSCTX_INPROC_SERVER,
        &IID_IShellLinkW,
        &raw_link,
    );
    if (create_hr == CO_E_NOTINITIALIZED) return error.ComNotInitialized;
    if (create_hr < 0 or raw_link == null) return error.ShellLinkUnavailable;
    const link = IShellLinkW.fromRaw(raw_link.?);
    errdefer link.release();

    const arguments_w = try std.unicode.utf8ToUtf16LeAllocZ(alloc, arguments);
    defer alloc.free(arguments_w);
    const title_w = try std.unicode.utf8ToUtf16LeAllocZ(alloc, title);
    defer alloc.free(title_w);

    if (link.vtbl.SetPath(link.asRaw(), exe_w.ptr) < 0) return error.SetLinkPathFailed;
    if (link.vtbl.SetArguments(link.asRaw(), arguments_w.ptr) < 0) return error.SetLinkArgumentsFailed;
    if (link.vtbl.SetIconLocation(link.asRaw(), exe_w.ptr, 0) < 0) return error.SetLinkIconFailed;

    if (profile_key) |key| {
        const description = try std.fmt.allocPrint(
            alloc,
            "{s}{s}",
            .{ profile_description_prefix, key },
        );
        defer alloc.free(description);
        const description_w = try std.unicode.utf8ToUtf16LeAllocZ(alloc, description);
        defer alloc.free(description_w);
        if (link.vtbl.SetDescription(link.asRaw(), description_w.ptr) < 0) {
            return error.SetLinkDescriptionFailed;
        }
    }

    if (working_directory) |path| {
        const path_w = try std.unicode.utf8ToUtf16LeAllocZ(alloc, path);
        defer alloc.free(path_w);
        if (link.vtbl.SetWorkingDirectory(link.asRaw(), path_w.ptr) < 0) {
            return error.SetLinkWorkingDirectoryFailed;
        }
    }

    var raw_store: ?*anyopaque = null;
    if (link.vtbl.QueryInterface(link.asRaw(), &IID_IPropertyStore, &raw_store) < 0 or raw_store == null) {
        return error.PropertyStoreUnavailable;
    }
    const store = IPropertyStore.fromRaw(raw_store.?);
    defer store.release();

    const aumid_w = std.unicode.utf8ToUtf16LeStringLiteral(win32_aumid.aumid_utf8);
    const aumid_value = PROPVARIANT.fromString(aumid_w);
    if (store.setValue(&PKEY_AppUserModel_ID, &aumid_value) < 0) return error.SetLinkAumidFailed;
    const title_value = PROPVARIANT.fromString(title_w);
    if (store.setValue(&PKEY_Title, &title_value) < 0) return error.SetLinkTitleFailed;
    if (store.vtbl.Commit(store.asRaw()) < 0) return error.CommitLinkPropertiesFailed;

    return link;
}

fn profileItemsEqual(lhs: []const ProfileItem, rhs: []const ProfileItem) bool {
    if (lhs.len != rhs.len) return false;
    for (lhs, rhs) |left, right| {
        if (!std.mem.eql(u8, left.key, right.key) or
            !std.mem.eql(u8, left.title, right.title) or
            !std.mem.eql(u8, left.arguments, right.arguments)) return false;
    }
    return true;
}

fn createObjectCollection() !*IObjectCollection {
    var raw_collection: ?*anyopaque = null;
    const create_hr = CoCreateInstance(
        &CLSID_EnumerableObjectCollection,
        null,
        CLSCTX_INPROC_SERVER,
        &IID_IObjectCollection,
        &raw_collection,
    );
    if (create_hr == CO_E_NOTINITIALIZED) return error.ComNotInitialized;
    if (create_hr < 0 or raw_collection == null) return error.ObjectCollectionUnavailable;
    return IObjectCollection.fromRaw(raw_collection.?);
}

test "jump_list recent insert dedupes case insensitively and keeps newest first" {
    var recent: RecentList = .{};
    defer recent.deinit(std.testing.allocator);

    try std.testing.expect(try recent.insert(std.testing.allocator, "C:\\one"));
    try std.testing.expect(try recent.insert(std.testing.allocator, "D:\\two"));
    try std.testing.expect(try recent.insert(std.testing.allocator, "E:\\three"));
    try std.testing.expect(try recent.insert(std.testing.allocator, "c:\\ONE"));
    try std.testing.expect(!try recent.insert(std.testing.allocator, "C:\\one"));

    try std.testing.expectEqual(@as(usize, 3), recent.items.items.len);
    try std.testing.expectEqualStrings("C:\\one", recent.items.items[0]);
    try std.testing.expectEqualStrings("E:\\three", recent.items.items[1]);
    try std.testing.expectEqualStrings("D:\\two", recent.items.items[2]);

    var unicode: RecentList = .{};
    defer unicode.deinit(std.testing.allocator);
    try std.testing.expect(try unicode.insert(std.testing.allocator, "C:\\Üser\\Source"));
    try std.testing.expect(!try unicode.insert(std.testing.allocator, "c:\\üSER\\source"));
    try std.testing.expectEqual(@as(usize, 1), unicode.items.items.len);
}

test "jump_list recent insert caps at ten and rejects nonlocal paths" {
    var recent: RecentList = .{};
    defer recent.deinit(std.testing.allocator);

    try std.testing.expect(!try recent.insert(std.testing.allocator, "relative\\path"));
    try std.testing.expect(!try recent.insert(std.testing.allocator, "\\\\server\\share"));
    try std.testing.expect(!try recent.insert(std.testing.allocator, "/mnt/c/project"));
    try std.testing.expect(!try recent.insert(std.testing.allocator, "C:relative"));
    try std.testing.expect(!try recent.insert(std.testing.allocator, "C:\\bad*name"));
    try std.testing.expect(!try recent.insert(std.testing.allocator, "C:\\bad\tname"));
    const invalid_utf8 = [_]u8{ 'C', ':', '\\', 0xFF };
    try std.testing.expect(!try recent.insert(std.testing.allocator, &invalid_utf8));

    var buffer: [32]u8 = undefined;
    for (0..12) |index| {
        const path = try std.fmt.bufPrint(&buffer, "C:\\project-{d}", .{index});
        try std.testing.expect(try recent.insert(std.testing.allocator, path));
    }
    try std.testing.expectEqual(max_recents, recent.items.items.len);
    try std.testing.expectEqualStrings("C:\\project-11", recent.items.items[0]);
    try std.testing.expectEqualStrings("C:\\project-2", recent.items.items[9]);
}

test "jump_list JSON round trips and corrupt or oversized state starts empty" {
    const values = [_][]const u8{ "C:\\src\\noctty", "D:\\work" };
    const hidden_profiles = [_][]const u8{"wsl:Ubuntu"};
    const removed_values = [_][]const u8{"E:\\removed"};
    const recent_events = [_]RecentEvent{.{
        .path = "E:\\removed",
        .kind = .removed,
        .changed_ns = 42,
        .order_seq = 7,
    }};
    const profile_events = [_]ProfileEvent{.{
        .key = "wsl:Ubuntu",
        .kind = .hidden,
        .changed_ns = 43,
        .order_seq = 8,
    }};
    const encoded = try encodeRecentStateAlloc(
        std.testing.allocator,
        &values,
        &removed_values,
        &hidden_profiles,
        &recent_events,
        &profile_events,
    );
    defer std.testing.allocator.free(encoded);
    var parsed = try parseRecentStateAlloc(std.testing.allocator, encoded);
    defer parsed.deinit();
    try std.testing.expectEqualStrings(values[0], parsed.value.directories[0]);
    try std.testing.expectEqualStrings(values[1], parsed.value.directories[1]);
    try std.testing.expectEqualStrings(removed_values[0], parsed.value.removed_directories[0]);
    try std.testing.expectEqualStrings(hidden_profiles[0], parsed.value.hidden_profiles[0]);
    try std.testing.expectEqualStrings(recent_events[0].path, parsed.value.recent_events[0].path);
    try std.testing.expectEqual(recent_events[0].kind, parsed.value.recent_events[0].kind);
    try std.testing.expectEqual(recent_events[0].changed_ns, parsed.value.recent_events[0].changed_ns);
    try std.testing.expectEqual(recent_events[0].order_seq, parsed.value.recent_events[0].order_seq);
    try std.testing.expectEqualStrings(profile_events[0].key, parsed.value.profile_events[0].key);
    try std.testing.expectEqual(profile_events[0].kind, parsed.value.profile_events[0].kind);
    try std.testing.expectEqual(profile_events[0].changed_ns, parsed.value.profile_events[0].changed_ns);
    try std.testing.expectEqual(profile_events[0].order_seq, parsed.value.profile_events[0].order_seq);
    try std.testing.expectError(
        error.SyntaxError,
        parseRecentStateAlloc(std.testing.allocator, "{not json"),
    );

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var file = try tmp.dir.createFile(std.testing.io, "corrupt.json", .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, "{not json");
    }
    const corrupt_path = try tmp.dir.realPathFileAlloc(std.testing.io, "corrupt.json", std.testing.allocator);
    defer std.testing.allocator.free(corrupt_path);
    var corrupt = loadStateAlloc(std.testing.allocator, corrupt_path);
    defer corrupt.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), corrupt.recents.items.items.len);
    try std.testing.expectEqual(@as(usize, 0), corrupt.hidden_profiles.items.items.len);
    {
        var jump = try JumpList.init(std.testing.allocator, corrupt_path);
        defer {
            jump.persist_dirty = false;
            jump.deinit();
        }
        jump.noteRecent("C:\\after-damage");
        try std.testing.expect(jump.persist());
    }
    var repaired = try loadStateForMergeAlloc(std.testing.allocator, corrupt_path);
    defer repaired.deinit(std.testing.allocator);
    try std.testing.expect(try repaired.recents.contains(std.testing.allocator, "C:\\after-damage"));

    // A newer build's file is left alone, and its extra fields within this
    // schema version are skipped.
    {
        var file = try tmp.dir.createFile(std.testing.io, "newer.json", .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, "{\"schema_version\":2}");
    }
    const newer_path = try tmp.dir.realPathFileAlloc(std.testing.io, "newer.json", std.testing.allocator);
    defer std.testing.allocator.free(newer_path);
    try std.testing.expectError(
        error.UnsupportedVersion,
        JumpList.init(std.testing.allocator, newer_path),
    );
    var extended = try parseRecentStateAlloc(
        std.testing.allocator,
        "{\"schema_version\":1,\"directories\":[\"C:\\\\kept\"],\"added_later\":{\"generation\":7}}",
    );
    defer extended.deinit();
    try std.testing.expectEqualStrings("C:\\kept", extended.value.directories[0]);

    {
        var file = try tmp.dir.createFile(std.testing.io, "oversized.json", .{});
        defer file.close(std.testing.io);
        var remaining = max_state_bytes + 1;
        const chunk = @as([1024]u8, @splat('x'));
        while (remaining > 0) {
            const count = @min(remaining, chunk.len);
            try file.writeStreamingAll(std.testing.io, chunk[0..count]);
            remaining -= count;
        }
    }
    const oversized_path = try tmp.dir.realPathFileAlloc(std.testing.io, "oversized.json", std.testing.allocator);
    defer std.testing.allocator.free(oversized_path);
    var oversized = loadStateAlloc(std.testing.allocator, oversized_path);
    defer oversized.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), oversized.recents.items.items.len);
    try std.testing.expectEqual(@as(usize, 0), oversized.hidden_profiles.items.items.len);
    try std.testing.expectError(
        error.FileTooBig,
        JumpList.init(std.testing.allocator, oversized_path),
    );

    const oversized_key = try std.testing.allocator.alloc(u8, max_state_bytes);
    defer std.testing.allocator.free(oversized_key);
    @memset(oversized_key, 'x');
    try std.testing.expectError(
        error.StateTooLarge,
        encodeRecentStateAlloc(std.testing.allocator, &.{}, &.{}, &.{oversized_key}, &.{}, &.{}),
    );
}

test "jump_list bounded state encoding prunes oldest records" {
    const alloc = std.testing.allocator;
    var state: LoadedState = .{};
    defer state.deinit(alloc);

    var oldest_key: ?[]u8 = null;
    defer if (oldest_key) |key| alloc.free(key);
    var newest_key: ?[]u8 = null;
    defer if (newest_key) |key| alloc.free(key);
    for (0..max_profile_tombstones) |index| {
        var key: [windows_ssh_hosts.max_alias_len + 4]u8 = undefined;
        @memset(&key, 'x');
        _ = try std.fmt.bufPrint(key[0..12], "ssh:{d:0>3}:", .{index});
        if (index == 0) oldest_key = try alloc.dupe(u8, &key);
        if (index == max_profile_tombstones - 1) newest_key = try alloc.dupe(u8, &key);
        try std.testing.expect(try state.hidden_profiles.insert(alloc, &key));
        try state.profile_events.upsert(alloc, &key, .hidden, @intCast(index + 1));
    }

    const bounded = try encodeRecentStateBoundedAlloc(alloc, &state);
    defer alloc.free(bounded.bytes);
    try std.testing.expect(bounded.pruned_records > 0);
    try std.testing.expect(bounded.bytes.len <= max_state_bytes);
    try std.testing.expect(!state.hidden_profiles.contains(oldest_key.?));
    try std.testing.expect(state.hidden_profiles.contains(newest_key.?));

    var decoded = try decodeStateAlloc(alloc, bounded.bytes);
    defer decoded.deinit(alloc);
    try std.testing.expect(!decoded.hidden_profiles.contains(oldest_key.?));
    try std.testing.expect(decoded.hidden_profiles.contains(newest_key.?));

    var oversized: LoadedState = .{};
    defer oversized.deinit(alloc);
    const key = try alloc.alloc(u8, max_state_bytes + 1);
    defer alloc.free(key);
    @memset(key, 'x');
    try std.testing.expect(try oversized.hidden_profiles.insert(alloc, key));
    const empty = try encodeRecentStateBoundedAlloc(alloc, &oversized);
    defer alloc.free(empty.bytes);
    try std.testing.expectEqual(@as(usize, 1), empty.pruned_records);
    try std.testing.expect(empty.bytes.len <= max_state_bytes);
    try std.testing.expectEqual(@as(usize, 0), oversized.hidden_profiles.items.items.len);
}

test "jump_list persistence recovers from an oversized valid model" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(directory);
    const state_path = try std.fs.path.join(alloc, &.{ directory, state_filename });
    defer alloc.free(state_path);

    var jump = try JumpList.init(alloc, state_path);
    defer {
        jump.persist_dirty = false;
        jump.deinit();
    }
    jump.rebuild_dirty = false;

    var oldest_key: ?[]u8 = null;
    defer if (oldest_key) |key| alloc.free(key);
    var newest_key: ?[]u8 = null;
    defer if (newest_key) |key| alloc.free(key);
    for (0..max_profile_tombstones) |index| {
        var key: [windows_ssh_hosts.max_alias_len + 4]u8 = undefined;
        @memset(&key, 'x');
        _ = try std.fmt.bufPrint(key[0..12], "ssh:{d:0>3}:", .{index});
        if (index == 0) oldest_key = try alloc.dupe(u8, &key);
        if (index == max_profile_tombstones - 1) newest_key = try alloc.dupe(u8, &key);
        try jump.pending_profile_events.upsert(alloc, &key, .hidden, @intCast(index + 1));
    }
    jump.persist_dirty = true;

    try std.testing.expect(jump.persist());
    try std.testing.expect(!jump.persist_dirty);
    try std.testing.expectEqual(@as(usize, 0), jump.pending_profile_events.items.items.len);
    try std.testing.expect(jump.rebuild_dirty);
    try std.testing.expect(!jump.hidden_profiles.contains(oldest_key.?));
    try std.testing.expect(jump.hidden_profiles.contains(newest_key.?));

    const raw = try persistence.readFileBoundedAlloc(alloc, state_path, max_state_bytes);
    defer alloc.free(raw);
    try std.testing.expect(raw.len <= max_state_bytes);

    jump.noteRecent("C:\\after-prune");
    try std.testing.expect(jump.persist());
    var reloaded = try loadStateForMergeAlloc(alloc, state_path);
    defer reloaded.deinit(alloc);
    try std.testing.expect(try reloaded.recents.contains(alloc, "C:\\after-prune"));
    try std.testing.expect(reloaded.hidden_profiles.contains(newest_key.?));
}

test "jump_list titles drop bidi controls and keep everything else" {
    const testing = std.testing;

    // U+202E RIGHT-TO-LEFT OVERRIDE around a segment is what lets a seeded
    // entry render as a path it does not point at.
    const spoofed = try buildTitleAlloc(
        testing.allocator,
        "C:\\Users\\a\\\u{202E}gpj.exe\u{202C}",
    );
    defer testing.allocator.free(spoofed);
    try testing.expectEqualStrings("C:\\Users\\a\\gpj.exe", spoofed);

    // Ordinary non-ASCII is untouched.
    const unicode_path = try buildTitleAlloc(testing.allocator, "D:\\\u{9805}\u{76EE}\\\u{1F680}");
    defer testing.allocator.free(unicode_path);
    try testing.expectEqualStrings("D:\\\u{9805}\u{76EE}\\\u{1F680}", unicode_path);

    // Invalid UTF-8 is copied through rather than silently emptied.
    const invalid = try buildTitleAlloc(testing.allocator, "C:\\bad\xff");
    defer testing.allocator.free(invalid);
    try testing.expectEqualStrings("C:\\bad\xff", invalid);
}

test "jump_list argument builders preserve Windows argv boundaries" {
    const recent = try buildWorkingDirectoryArgumentsAlloc(
        std.testing.allocator,
        "C:\\Users\\Aman Thanvi\\src",
    );
    defer std.testing.allocator.free(recent);
    try std.testing.expectEqualStrings(
        "\"--working-directory=C:\\Users\\Aman Thanvi\\src\"",
        recent,
    );

    const profile = try buildProfileArgumentsAlloc(std.testing.allocator, .{
        .direct = &.{ "C:\\Program Files\\PowerShell\\7\\pwsh.exe", "-NoLogo", "a b" },
    });
    defer std.testing.allocator.free(profile);
    try std.testing.expectEqualStrings(
        "--single-instance=false --working-directory=home \"--command=direct:\\\"C:\\Program Files\\PowerShell\\7\\pwsh.exe\\\" -NoLogo \\\"a b\\\"\" \"--initial-command=direct:\\\"C:\\Program Files\\PowerShell\\7\\pwsh.exe\\\" -NoLogo \\\"a b\\\"\"",
        profile,
    );

    var argv = try std.process.Args.IteratorGeneral(.{}).init(std.testing.allocator, profile);
    defer argv.deinit();
    try std.testing.expectEqualStrings("--single-instance=false", argv.next().?);
    try std.testing.expectEqualStrings("--working-directory=home", argv.next().?);
    const command_option = argv.next().?;
    const initial_command_option = argv.next().?;
    try std.testing.expect(argv.next() == null);
    try std.testing.expect(std.mem.startsWith(u8, command_option, "--command="));
    try std.testing.expect(std.mem.startsWith(u8, initial_command_option, "--initial-command="));

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parsed_command: Command = undefined;
    try parsed_command.parseCLI(arena.allocator(), command_option["--command=".len..]);
    try std.testing.expect(parsed_command == .direct);
    try std.testing.expectEqual(@as(usize, 3), parsed_command.direct.len);
    try std.testing.expectEqualStrings("C:\\Program Files\\PowerShell\\7\\pwsh.exe", parsed_command.direct[0]);
    try std.testing.expectEqualStrings("-NoLogo", parsed_command.direct[1]);
    try std.testing.expectEqualStrings("a b", parsed_command.direct[2]);
    var parsed_initial_command: Command = undefined;
    try parsed_initial_command.parseCLI(
        arena.allocator(),
        initial_command_option["--initial-command=".len..],
    );
    try std.testing.expectEqualDeep(parsed_command, parsed_initial_command);

    const ssh_profile = try buildProfileArgumentsWithLaunchConfigAlloc(
        std.testing.allocator,
        .{ .direct = &.{ "C:\\Windows\\System32\\OpenSSH\\ssh.exe", "production" } },
        "C:\\Users\\Aman Thanvi",
        true,
    );
    defer std.testing.allocator.free(ssh_profile);
    var ssh_argv = try std.process.Args.IteratorGeneral(.{}).init(std.testing.allocator, ssh_profile);
    defer ssh_argv.deinit();
    try std.testing.expectEqualStrings("--single-instance=false", ssh_argv.next().?);
    try std.testing.expectEqualStrings("--working-directory=C:\\Users\\Aman Thanvi", ssh_argv.next().?);
    try std.testing.expectEqualStrings("--shell-integration=none", ssh_argv.next().?);
    try std.testing.expect(std.mem.startsWith(u8, ssh_argv.next().?, "--command="));
    try std.testing.expect(std.mem.startsWith(u8, ssh_argv.next().?, "--initial-command="));
    try std.testing.expect(ssh_argv.next() == null);

    try std.testing.expectError(
        error.UnsupportedProfileCommand,
        buildProfileArgumentsAlloc(std.testing.allocator, .{ .shell = "pwsh.exe" }),
    );
}

test "jump_list removed recent arguments clear tracked entries" {
    var recent: RecentList = .{};
    defer recent.deinit(std.testing.allocator);
    var protected: RecentList = .{};
    defer protected.deinit(std.testing.allocator);
    var pending_removals: RecentList = .{};
    defer pending_removals.deinit(std.testing.allocator);
    try std.testing.expect(try recent.insert(std.testing.allocator, "C:\\one"));
    try std.testing.expect(try recent.insert(std.testing.allocator, "D:\\two"));
    const removed = try buildWorkingDirectoryArgumentsAlloc(std.testing.allocator, "C:\\one");
    defer std.testing.allocator.free(removed);

    try std.testing.expect(try recent.removeArguments(
        std.testing.allocator,
        &.{removed},
        &protected,
        &pending_removals,
    ));
    try std.testing.expectEqual(@as(usize, 1), recent.items.items.len);
    try std.testing.expectEqualStrings("D:\\two", recent.items.items[0]);
    try std.testing.expect(try pending_removals.contains(std.testing.allocator, "C:\\one"));
    try std.testing.expect(!try recent.removeArguments(
        std.testing.allocator,
        &.{removed},
        &protected,
        &pending_removals,
    ));
}

test "jump_list persistence merge applies local events to the latest snapshot" {
    const alloc = std.testing.allocator;
    var jump: JumpList = .{
        .alloc = alloc,
        .state_path = try alloc.dupe(u8, "unused"),
        .exe_path = null,
        .recents = .{},
        .removed_recents = .{},
        .hidden_profiles = .{},
    };
    defer jump.deinit();

    try std.testing.expect(try jump.pending_recent_additions.insert(alloc, "D:\\local"));
    try jump.pending_recent_events.upsert(alloc, "D:\\local", .used, 20);
    try jump.pending_recent_events.upsert(alloc, "C:\\removed", .removed, 21);
    try std.testing.expect(try jump.pending_profile_hides.insert(alloc, "wsl:new-hidden"));
    try std.testing.expect(try jump.pending_profile_uses.insert(alloc, "wsl:used"));
    try jump.pending_profile_events.upsert(alloc, "wsl:new-hidden", .hidden, 22);
    try jump.pending_profile_events.upsert(alloc, "wsl:used", .used, 23);

    var merged: LoadedState = .{};
    defer merged.deinit(alloc);
    try merged.recents.appendLoaded(alloc, "C:\\removed");
    try merged.recents.appendLoaded(alloc, "E:\\other-process");
    try std.testing.expect(try merged.hidden_profiles.insert(alloc, "wsl:used"));

    try jump.applyPendingState(&merged, std.math.maxInt(i64));
    try std.testing.expectEqual(@as(usize, 2), merged.recents.items.items.len);
    try std.testing.expectEqualStrings("D:\\local", merged.recents.items.items[0]);
    try std.testing.expectEqualStrings("E:\\other-process", merged.recents.items.items[1]);
    try std.testing.expect(try merged.removed_recents.contains(alloc, "C:\\removed"));
    try std.testing.expect(merged.hidden_profiles.contains("wsl:new-hidden"));
    try std.testing.expect(!merged.hidden_profiles.contains("wsl:used"));
}

test "jump_list persistence keeps the newer cross-process recent event" {
    const alloc = std.testing.allocator;
    var jump: JumpList = .{
        .alloc = alloc,
        .state_path = try alloc.dupe(u8, "unused"),
        .exe_path = null,
        .recents = .{},
        .removed_recents = .{},
        .hidden_profiles = .{},
    };
    defer jump.deinit();

    // Process A observed the directory first, then process B removed it and
    // persisted that newer event before A acquired the state-file lock.
    try jump.pending_recent_events.upsertOrdered(alloc, "C:\\stale", .used, 11, counter_tag | 1024, .replace);
    var merged: LoadedState = .{};
    defer merged.deinit(alloc);
    try merged.removed_recents.appendLoaded(alloc, "C:\\stale");
    try merged.recent_events.upsertOrdered(alloc, "C:\\stale", .removed, 21, counter_tag | 2048, .decode);

    try jump.applyPendingState(&merged, std.math.maxInt(i64));
    try std.testing.expectEqual(@as(usize, 0), merged.recents.items.items.len);
    try std.testing.expect(try merged.removed_recents.contains(alloc, "C:\\stale"));
    const latest = (try merged.recent_events.latest(alloc, "C:\\stale")).?;
    try std.testing.expectEqual(RecentEventKind.removed, latest.kind);
    try std.testing.expectEqual(@as(i64, 20), eventUtc(latest.changed_ns, latest.order_seq));
}

test "jump_list later cross-process use outranks an observed removal" {
    const alloc = std.testing.allocator;
    var jump: JumpList = .{
        .alloc = alloc,
        .state_path = try alloc.dupe(u8, "unused"),
        .exe_path = null,
        .recents = .{},
        .removed_recents = .{},
        .hidden_profiles = .{},
    };
    defer jump.deinit();

    const first = counter_tag | 1024;
    const next = counter_tag | 2048;
    try jump.pending_recent_events.upsertOrdered(alloc, "C:\\reused", .removed, 101, first, .replace);

    var merged: LoadedState = .{};
    defer merged.deinit(alloc);
    try merged.recents.appendLoaded(alloc, "C:\\reused");
    try merged.recent_events.upsertOrdered(alloc, "C:\\reused", .used, 201, next, .decode);

    try jump.applyPendingState(&merged, std.math.maxInt(i64));
    try std.testing.expect(try merged.recents.contains(alloc, "C:\\reused"));
    try std.testing.expect(!try merged.removed_recents.contains(alloc, "C:\\reused"));
    const latest = (try merged.recent_events.latest(alloc, "C:\\reused")).?;
    try std.testing.expectEqual(RecentEventKind.used, latest.kind);
    try std.testing.expectEqual(@as(i64, 200), eventUtc(latest.changed_ns, latest.order_seq));

    try std.testing.expect(try jump.pending_profile_hides.insert(alloc, "wsl:Ubuntu"));
    try jump.pending_profile_events.upsertOrdered(alloc, "wsl:Ubuntu", .hidden, 301, first, .replace);
    try merged.profile_events.upsertOrdered(alloc, "wsl:Ubuntu", .used, 401, next, .decode);
    try jump.applyPendingState(&merged, std.math.maxInt(i64));
    try std.testing.expect(!merged.hidden_profiles.contains("wsl:Ubuntu"));
    const latest_profile = merged.profile_events.latest("wsl:Ubuntu").?;
    try std.testing.expectEqual(ProfileEventKind.used, latest_profile.kind);
    try std.testing.expectEqual(@as(i64, 400), eventUtc(latest_profile.changed_ns, latest_profile.order_seq));

    // At 50 the clock has gone back since all of these, and the later uses
    // still win.
    try jump.assignPendingEventSequences(&merged);
    try jump.applyPendingState(&merged, 50);
    try std.testing.expect(try merged.recents.contains(alloc, "C:\\reused"));
    try std.testing.expect(!merged.hidden_profiles.contains("wsl:Ubuntu"));

    // Once the clock catches up to either delayed removal, neither
    // newer use loses its ordering information.
    try jump.applyPendingState(&merged, 350);
    try std.testing.expect(try merged.recents.contains(alloc, "C:\\reused"));
    try std.testing.expect(!merged.hidden_profiles.contains("wsl:Ubuntu"));
}

test "jump_list rollback orders both writers after UTC catches up" {
    const alloc = std.testing.allocator;
    const first = counter_tag | 1024;
    const second = counter_tag | 2048;
    for ([_]bool{ false, true }) |saved_first| {
        var writer = try testJumpListWithExe(alloc);
        defer writer.deinit();
        var delayed = try testJumpListWithExe(alloc);
        defer delayed.deinit();
        var state: LoadedState = .{};
        defer state.deinit(alloc);
        try writer.pending_recent_events.upsertOrdered(alloc, "C:\\saved", .used, if (saved_first) 201 else 101, if (saved_first) first else second, .replace);
        try delayed.pending_recent_events.upsertOrdered(alloc, "C:\\pending", .used, if (saved_first) 101 else 201, if (saved_first) second else first, .replace);
        try writer.applyPendingState(&state, 250);
        const json = try encodeRecentStateBoundedAlloc(alloc, &state);
        defer alloc.free(json.bytes);
        var disk = try decodeStateAlloc(alloc, json.bytes);
        defer disk.deinit(alloc);
        try delayed.applyPendingState(&disk, 300);
        try std.testing.expectEqualStrings(if (saved_first) "C:\\pending" else "C:\\saved", disk.recents.items.items[0]);
        for (disk.recent_events.items.items) |event| {
            try std.testing.expect(hasActionCounter(event));
            try std.testing.expectEqual(@as(i64, 100), eventUtc(event.changed_ns, event.order_seq));
        }
    }
}

test "jump_list rollback keeps the loaded history behind adjusted visits" {
    const alloc = std.testing.allocator;
    var jump = try testJumpListWithExe(alloc);
    defer jump.deinit();
    var state: LoadedState = .{};
    defer state.deinit(alloc);
    // The older of the two loaded visits has the larger counter from a
    // previous boot. Both must stay behind our visits in their saved order.
    for ([_]*RecentEventList{ &jump.recent_events, &state.recent_events }) |list| {
        try list.upsertOrdered(alloc, "C:\\old", .used, 141, counter_tag | 5120, .decode);
        try list.upsertOrdered(alloc, "C:\\loaded", .used, 151, counter_tag | 1024, .decode);
    }
    try jump.pending_recent_events.upsertOrdered(alloc, "C:\\before", .used, 201, counter_tag | 2048, .replace);
    try state.recent_events.upsertOrdered(alloc, "C:\\after", .used, 161, counter_tag | 3072, .decode);
    try jump.pending_recent_events.upsertOrdered(alloc, "C:\\after", .used, 51, counter_tag | 4096, .replace);
    const json = try encodeRecentStateBoundedAlloc(alloc, &state);
    defer alloc.free(json.bytes);
    for ([_]i64{ 160, 300 }) |flush| {
        var disk = try decodeStateAlloc(alloc, json.bytes);
        defer disk.deinit(alloc);
        try jump.applyPendingState(&disk, flush);
        try std.testing.expectEqualStrings("C:\\after", disk.recents.items.items[0]);
        try std.testing.expectEqualStrings("C:\\before", disk.recents.items.items[1]);
        try std.testing.expectEqualStrings("C:\\loaded", disk.recents.items.items[2]);
        try std.testing.expectEqualStrings("C:\\old", disk.recents.items.items[3]);
    }
}

test "jump_list rollback trims observed profiles after UTC catches up" {
    const alloc = std.testing.allocator;
    var jump = try testJumpListWithExe(alloc);
    defer jump.deinit();
    var state: LoadedState = .{};
    defer state.deinit(alloc);
    try jump.profile_events.upsertOrdered(alloc, "observed", .used, 201, counter_tag | 4096, .decode);
    try state.profile_events.upsertOrdered(alloc, "observed", .used, 201, counter_tag | 4096, .decode);
    try jump.pending_profile_events.upsertOrdered(alloc, "pending", .used, 101, counter_tag | 1024, .replace);
    var buf: [32]u8 = undefined;
    for (1..max_profile_events) |i| {
        const name = try std.fmt.bufPrint(&buf, "later-{d}", .{i});
        try state.profile_events.upsertOrdered(alloc, name, .used, 151, counter_tag | 2048, .decode);
    }
    try jump.applyPendingState(&state, 300);
    const json = try encodeRecentStateBoundedAlloc(alloc, &state);
    defer alloc.free(json.bytes);
    var disk = try decodeStateAlloc(alloc, json.bytes);
    defer disk.deinit(alloc);
    try std.testing.expect(disk.profile_events.latest("pending") != null);
    try std.testing.expect(disk.profile_events.latest("observed") == null);
    try std.testing.expectEqual(max_profile_events, disk.profile_events.items.items.len);
}

test "jump_list rollback keeps a newer saved folder ahead of a delayed use" {
    const alloc = std.testing.allocator;
    const first = counter_tag | 1024;
    const second = counter_tag | 2048;
    for ([_]bool{ false, true }) |fresh| {
        var jump = try testJumpListWithExe(alloc);
        defer jump.deinit();
        var disk: LoadedState = .{};
        defer disk.deinit(alloc);
        try jump.pending_recent_events.upsertOrdered(alloc, "C:\\pending", .used, 101, if (fresh) second else first, .replace);
        try disk.recent_events.upsertOrdered(alloc, "D:\\saved", .used, 301, if (fresh) first else second, .decode);
        try jump.applyPendingState(&disk, 200);
        const encoded = try encodeRecentStateBoundedAlloc(alloc, &disk);
        defer alloc.free(encoded.bytes);
        var restored = try decodeStateAlloc(alloc, encoded.bytes);
        defer restored.deinit(alloc);
        var reader = try testJumpListWithExe(alloc);
        defer reader.deinit();
        try reader.applyPendingState(&restored, 400);
        try std.testing.expectEqualStrings(if (fresh) "C:\\pending" else "D:\\saved", restored.recents.items.items[0]);
        const saved = (try restored.recent_events.latest(alloc, "D:\\saved")).?;
        try std.testing.expect(hasActionCounter(saved) and eventUtc(saved.changed_ns, saved.order_seq) <= 200);
    }
}

test "jump_list rollback evicts the older profile across writers" {
    const alloc = std.testing.allocator;
    const first = counter_tag | 1024;
    const second = counter_tag | 2048;
    for ([_]bool{ false, true }) |fresh| {
        var jump = try testJumpListWithExe(alloc);
        defer jump.deinit();
        var disk: LoadedState = .{};
        defer disk.deinit(alloc);
        try jump.pending_profile_events.upsertOrdered(alloc, "pending", .used, 101, if (fresh) second else first, .replace);
        try disk.profile_events.upsertOrdered(alloc, "saved", .used, 301, if (fresh) first else second, .decode);
        var buf: [32]u8 = undefined;
        for (1..max_profile_events) |i| {
            const name = try std.fmt.bufPrint(&buf, "other-{d}", .{i});
            try disk.profile_events.upsertOrdered(alloc, name, .used, 151, counter_tag | 3072, .decode);
        }
        try jump.applyPendingState(&disk, 200);
        const encoded = try encodeRecentStateBoundedAlloc(alloc, &disk);
        defer alloc.free(encoded.bytes);
        var restored = try decodeStateAlloc(alloc, encoded.bytes);
        defer restored.deinit(alloc);
        try std.testing.expectEqual(max_profile_events, restored.profile_events.items.items.len);
        try std.testing.expectEqual(fresh, restored.profile_events.latest("pending") != null);
        try std.testing.expectEqual(!fresh, restored.profile_events.latest("saved") != null);
    }
}

test "jump_list rollback orders a saved folder between two pending actions" {
    const alloc = std.testing.allocator;
    var jump = try testJumpListWithExe(alloc);
    defer jump.deinit();
    var disk: LoadedState = .{};
    defer disk.deinit(alloc);
    try jump.pending_recent_events.upsertOrdered(alloc, "C:\\before", .used, 101, counter_tag | 1024, .replace);
    try disk.recent_events.upsertOrdered(alloc, "C:\\between", .used, 301, counter_tag | 2048, .decode);
    try jump.pending_recent_events.upsertOrdered(alloc, "C:\\after", .used, 51, counter_tag | 3072, .replace);
    // This action was already in our snapshot. Its counter can be from a prior boot.
    try jump.recent_events.upsertOrdered(alloc, "C:\\known", .used, 401, counter_tag | 4096, .decode);
    try disk.recent_events.upsertOrdered(alloc, "C:\\known", .used, 301, counter_tag | 4096, .decode);
    try jump.applyPendingState(&disk, 200);
    try std.testing.expectEqualStrings("C:\\after", disk.recents.items.items[0]);
    try std.testing.expectEqualStrings("C:\\between", disk.recents.items.items[1]);
    try std.testing.expectEqualStrings("C:\\before", disk.recents.items.items[2]);
    try std.testing.expectEqualStrings("C:\\known", disk.recents.items.items[3]);
}

test "jump_list a full event history keeps new actions after a clock rollback" {
    const alloc = std.testing.allocator;
    const path = "D:\\new";
    const key = "wsl:New";
    var jump = try testJumpListWithExe(alloc);
    defer jump.deinit();
    var disk: LoadedState = .{};
    defer disk.deinit(alloc);
    // The previous boot can have larger counters than the current one.
    const old = counter_tag | (counter_tag - 1024);
    var buf: [32]u8 = undefined;
    for (0..max_recents * 2) |i| {
        const name = try std.fmt.bufPrint(&buf, "C:\\old-{d}", .{i});
        try disk.recent_events.upsertOrdered(alloc, name, .used, 201, old, .decode);
        try disk.recents.appendLoaded(alloc, name);
    }
    for (0..max_profile_events) |i| {
        const name = try std.fmt.bufPrint(&buf, "wsl:Old-{d}", .{i});
        try disk.profile_events.upsertOrdered(alloc, name, .used, 201, old, .decode);
    }
    try jump.pending_recent_events.upsert(alloc, path, .used, 50);
    try jump.pending_profile_events.upsert(alloc, key, .hidden, 50);
    try jump.assignPendingEventSequences(&disk);
    // The flush runs later than the new actions but before the old UTC.
    try jump.applyPendingState(&disk, 60);
    const encoded = try encodeRecentStateBoundedAlloc(alloc, &disk);
    defer alloc.free(encoded.bytes);
    var restored = try decodeStateAlloc(alloc, encoded.bytes);
    defer restored.deinit(alloc);
    try std.testing.expectEqual(max_recents * 2, restored.recent_events.items.items.len);
    try std.testing.expectEqual(max_profile_events, restored.profile_events.items.items.len);
    try std.testing.expectEqualStrings(path, restored.recents.items.items[0]);
    try std.testing.expect(try restored.recent_events.latest(alloc, path) != null);
    try std.testing.expect(restored.profile_events.latest(key) != null);
    try std.testing.expect(restored.hidden_profiles.contains(key));
}

test "jump_list pending recent actions evict in local order across a clock rollback" {
    const alloc = std.testing.allocator;
    var pending: RecentEventList = .{};
    defer pending.deinit(alloc);
    var buf: [32]u8 = undefined;
    for (0..max_recents * 2) |i| {
        const path = try std.fmt.bufPrint(&buf, "C:\\old-{d}", .{i});
        try pending.upsert(alloc, path, .used, 200);
    }
    try pending.upsert(alloc, "D:\\new", .removed, 50);
    try std.testing.expectEqual(max_recents * 2, pending.items.items.len);
    try std.testing.expect(try pending.latest(alloc, "C:\\old-0") == null);
    try std.testing.expectEqual(RecentEventKind.removed, (try pending.latest(alloc, "D:\\new")).?.kind);
}

test "jump_list a full history retains removals across a third writer and delayed retry" {
    const alloc = std.testing.allocator;
    const path = "C:\\old-0";
    const key = "wsl:Old-0";
    // The second case starts with timestamps already clamped by a save
    // after the removal was observed but before it reached disk.
    for ([_]bool{ false, true }) |clamped| {
        var disk: LoadedState = .{};
        defer disk.deinit(alloc);
        var buf: [32]u8 = undefined;
        for (0..max_profile_events) |i| {
            const stamp: i64 = if (clamped) 61 else @intCast(81 + i * 2);
            const name = try std.fmt.bufPrint(&buf, "wsl:Old-{d}", .{i});
            try disk.profile_events.upsertOrdered(alloc, name, .used, stamp, counter_tag | 1024, .decode);
            if (i < max_recents * 2) {
                const dir = try std.fmt.bufPrint(&buf, "C:\\old-{d}", .{i});
                try disk.recent_events.upsertOrdered(alloc, dir, .used, stamp, counter_tag | 1024, .decode);
            }
        }
        var delayed = try testJumpListWithExe(alloc);
        defer delayed.deinit();
        try delayed.pending_recent_events.upsertOrdered(alloc, path, .used, 101, counter_tag | 2048, .replace);
        try delayed.pending_profile_events.upsertOrdered(alloc, key, .used, 101, counter_tag | 2048, .replace);

        var remover = try testJumpListWithExe(alloc);
        defer remover.deinit();
        try remover.pending_recent_events.upsertOrdered(alloc, path, .removed, 55, counter_tag | 3072, .replace);
        try remover.pending_profile_events.upsertOrdered(alloc, key, .hidden, 55, counter_tag | 3072, .replace);
        try remover.applyPendingState(&disk, 60);
        const before = try encodeRecentStateBoundedAlloc(alloc, &disk);
        defer alloc.free(before.bytes);
        var saved = try decodeStateAlloc(alloc, before.bytes);
        defer saved.deinit(alloc);

        var third = try testJumpListWithExe(alloc);
        defer third.deinit();
        try third.pending_recent_events.upsertOrdered(alloc, "D:\\other", .used, 71, counter_tag | 4096, .replace);
        try third.pending_profile_events.upsertOrdered(alloc, "wsl:Other", .used, 71, counter_tag | 4096, .replace);
        try third.applyPendingState(&saved, 70);
        const after = try encodeRecentStateBoundedAlloc(alloc, &saved);
        defer alloc.free(after.bytes);
        var retry = try decodeStateAlloc(alloc, after.bytes);
        defer retry.deinit(alloc);
        try delayed.applyPendingState(&retry, 150);
        try std.testing.expect(try retry.removed_recents.contains(alloc, path));
        try std.testing.expect(!try retry.recents.contains(alloc, path));
        try std.testing.expect(retry.hidden_profiles.contains(key));
        try std.testing.expectEqualStrings("D:\\other", retry.recents.items.items[0]);
        try std.testing.expectEqual(RecentEventKind.removed, (try retry.recent_events.latest(alloc, path)).?.kind);
        try std.testing.expectEqual(ProfileEventKind.hidden, retry.profile_events.latest(key).?.kind);
    }
}

test "jump_list rollback preserves both event orders through an unrelated writer's JSON" {
    try testPendingAcrossRollback(false);
}

test "jump_list a fresh post-rollback action can predate an unrelated save" {
    try testPendingAcrossRollback(true);
}

fn testPendingAcrossRollback(fresh: bool) !void {
    const alloc = std.testing.allocator;
    const path = "C:\\reused";
    const other = "D:\\unrelated";
    const key = "wsl:Ubuntu";
    for ([_]bool{ false, true }) |removed| {
        // A genuine action after rollback can predate an unrelated save.
        const delayed_time: i64 = if (fresh) 55 else 100;
        var delayed = try testJumpListWithExe(alloc);
        defer delayed.deinit();
        var second = try testJumpListWithExe(alloc);
        defer second.deinit();
        var writer = try testJumpListWithExe(alloc);
        defer writer.deinit();
        var saved: LoadedState = .{};
        defer saved.deinit(alloc);

        try delayed.pending_recent_events.upsert(alloc, path, if (removed) .used else .removed, delayed_time);
        try delayed.pending_profile_events.upsert(alloc, key, if (removed) .used else .hidden, delayed_time);
        // Give each actor a deterministic counter. Never depend on how
        // many clock ticks elapse between calls on a fast machine.
        const first: u64 = (1 << 62) | (1 << 10);
        const next: u64 = (1 << 62) | (2 << 10);
        delayed.pending_recent_events.items.items[0].order_seq = if (fresh) next else first;
        delayed.pending_profile_events.items.items[0].order_seq = if (fresh) next else first;
        try second.pending_recent_events.upsert(alloc, path, if (removed) .removed else .used, 200);
        try second.pending_profile_events.upsert(alloc, key, if (removed) .hidden else .used, 200);
        second.pending_recent_events.items.items[0].order_seq = if (fresh) first else next;
        second.pending_profile_events.items.items[0].order_seq = if (fresh) first else next;
        try second.assignPendingEventSequences(&saved);
        try second.applyPendingState(&saved, 200);
        const before = try encodeRecentStateBoundedAlloc(alloc, &saved);
        defer alloc.free(before.bytes);
        var disk = try decodeStateAlloc(alloc, before.bytes);
        defer disk.deinit(alloc);
        const unrelated_time: i64 = if (fresh) 60 else 50;
        try writer.pending_recent_events.upsert(alloc, other, .used, unrelated_time);
        writer.pending_recent_events.items.items[0].order_seq = (1 << 62) | (3 << 10);
        try writer.assignPendingEventSequences(&disk);
        try writer.applyPendingState(&disk, unrelated_time);
        const after = try encodeRecentStateBoundedAlloc(alloc, &disk);
        defer alloc.free(after.bytes);
        for ([_]i64{ 70, 100, 150, 250 }) |flush| {
            var reloaded = try decodeStateAlloc(alloc, after.bytes);
            defer reloaded.deinit(alloc);
            try delayed.assignPendingEventSequences(&reloaded);
            try delayed.applyPendingState(&reloaded, flush);
            const hidden = removed != fresh;
            try std.testing.expectEqual(hidden, try reloaded.removed_recents.contains(alloc, path));
            try std.testing.expectEqual(!hidden, try reloaded.recents.contains(alloc, path));
            try std.testing.expectEqual(hidden, reloaded.hidden_profiles.contains(key));
            try std.testing.expectEqualStrings(other, reloaded.recents.items.items[0]);
            try std.testing.expectEqual(hidden, (try reloaded.recent_events.latest(alloc, path)).?.kind == .removed);
            try std.testing.expectEqual(hidden, reloaded.profile_events.latest(key).?.kind == .hidden);
        }
    }
}

test "jump_list rollback stays readable and writable by a strict v1 process" {
    const alloc = std.testing.allocator;
    const path = "C:\\before";
    const key = "wsl:Ubuntu";
    var state: LoadedState = .{};
    defer state.deinit(alloc);
    try state.recent_events.upsert(alloc, path, .removed, 200);
    try state.profile_events.upsert(alloc, key, .hidden, 200);
    try state.removed_recents.appendLoaded(alloc, path);
    _ = try state.hidden_profiles.insert(alloc, key);
    var writer = try testJumpListWithExe(alloc);
    defer writer.deinit();
    try writer.applyPendingState(&state, 50);
    const after = try encodeRecentStateBoundedAlloc(alloc, &state);
    defer alloc.free(after.bytes);

    const Legacy = struct {
        schema_version: u32,
        directories: []const []const u8,
        removed_directories: []const []const u8,
        hidden_profiles: []const []const u8,
        recent_events: []struct { path: []const u8, kind: RecentEventKind, changed_ns: i64, order_seq: u64 },
        profile_events: []struct { key: []const u8, kind: ProfileEventKind, changed_ns: i64, order_seq: u64 },
    };
    var old = try std.json.parseFromSlice(Legacy, alloc, after.bytes, .{});
    defer old.deinit();
    try std.testing.expectEqual(@as(u32, 1), old.value.schema_version);
    try std.testing.expectEqual(@as(i64, 51), old.value.recent_events[0].changed_ns);
    const seq = @max(old.value.recent_events[0].order_seq, old.value.profile_events[0].order_seq);
    old.value.recent_events[0] = .{ .path = path, .kind = .used, .changed_ns = 60, .order_seq = seq + 1 };
    old.value.profile_events[0] = .{ .key = key, .kind = .used, .changed_ns = 60, .order_seq = seq + 2 };
    old.value.directories = &.{path};
    old.value.removed_directories = &.{};
    old.value.hidden_profiles = &.{};
    const bytes = try std.json.Stringify.valueAlloc(alloc, old.value, .{});
    defer alloc.free(bytes);
    var merged = try decodeStateAlloc(alloc, bytes);
    defer merged.deinit(alloc);
    try writer.pending_recent_events.upsert(alloc, path, .removed, 55);
    try writer.pending_profile_events.upsert(alloc, key, .hidden, 55);
    try writer.assignPendingEventSequences(&merged);
    try writer.applyPendingState(&merged, 70);
    try std.testing.expect(try merged.recents.contains(alloc, path));
    try std.testing.expect(!merged.hidden_profiles.contains(key));
}

test "jump_list a legacy writer crossing 1024 saves does not acquire an action counter" {
    const alloc = std.testing.allocator;
    const path = "C:\\reused";
    const key = "wsl:Ubuntu";
    const start: u64 = counter_tag | (10 << 10);
    // Same sequence from two writers. The old writer incremented the last
    // saved number 1024 times. A new writer took its counter before us.
    const saved = start + 1024;
    const pending = start + 2048;
    for ([_]bool{ false, true }) |counter| {
        var delayed = try testJumpListWithExe(alloc);
        defer delayed.deinit();
        try delayed.pending_recent_events.upsertOrdered(alloc, path, .removed, 101, pending, .replace);
        try delayed.pending_profile_events.upsertOrdered(alloc, key, .hidden, 101, pending, .replace);
        const stamp: i64 = if (counter) 301 else 300;
        var state: LoadedState = .{};
        defer state.deinit(alloc);
        try state.recent_events.upsertOrdered(alloc, path, .used, stamp, saved, .decode);
        try state.profile_events.upsertOrdered(alloc, key, .used, stamp, saved, .decode);
        var other = try testJumpListWithExe(alloc);
        defer other.deinit();
        try other.applyPendingState(&state, 200);
        const json = try encodeRecentStateBoundedAlloc(alloc, &state);
        defer alloc.free(json.bytes);
        var disk = try decodeStateAlloc(alloc, json.bytes);
        defer disk.deinit(alloc);
        try delayed.assignPendingEventSequences(&disk);
        try delayed.applyPendingState(&disk, 400);
        try std.testing.expectEqual(counter, try disk.removed_recents.contains(alloc, path));
        try std.testing.expectEqual(!counter, try disk.recents.contains(alloc, path));
        try std.testing.expectEqual(counter, disk.hidden_profiles.contains(key));
    }
}

test "jump_list actions after restart outrank a prior boot and local rollback" {
    const alloc = std.testing.allocator;
    const path = "C:\\before";
    const key = "wsl:Ubuntu";
    var jump = try testJumpListWithExe(alloc);
    defer jump.deinit();
    var state: LoadedState = .{};
    defer state.deinit(alloc);
    const previous = counter_tag | (counter_tag - 1024);
    try jump.recent_events.upsertOrdered(alloc, path, .removed, 201, previous, .decode);
    try jump.profile_events.upsertOrdered(alloc, key, .hidden, 201, previous, .decode);
    try state.recent_events.upsertOrdered(alloc, path, .removed, 51, previous, .decode);
    try state.profile_events.upsertOrdered(alloc, key, .hidden, 51, previous, .decode);
    try state.removed_recents.appendLoaded(alloc, path);
    _ = try state.hidden_profiles.insert(alloc, key);
    try jump.pending_recent_events.upsert(alloc, path, .removed, 100);
    try jump.pending_profile_events.upsert(alloc, key, .hidden, 100);
    try jump.pending_recent_events.upsert(alloc, path, .used, 45);
    try jump.pending_profile_events.upsert(alloc, key, .used, 45);
    const seq = jump.pending_recent_events.items.items[0].order_seq;
    try std.testing.expect(hasActionCounter(jump.pending_recent_events.items.items[0]) and seq < previous);
    try jump.assignPendingEventSequences(&state);
    try jump.applyPendingState(&state, 60);
    try std.testing.expectEqual(seq, (try state.recent_events.latest(alloc, path)).?.order_seq);
    try std.testing.expect(try state.recents.contains(alloc, path));
    try std.testing.expect(!state.hidden_profiles.contains(key));
}

test "jump_list equal timestamps use locked persistence sequence" {
    const alloc = std.testing.allocator;
    var jump: JumpList = .{
        .alloc = alloc,
        .state_path = try alloc.dupe(u8, "unused"),
        .exe_path = null,
        .recents = .{},
        .removed_recents = .{},
        .hidden_profiles = .{},
    };
    defer jump.deinit();

    try jump.pending_recent_events.upsertOrdered(alloc, "C:\\equal", .used, 100, 0, .replace);
    try jump.pending_profile_events.upsertOrdered(alloc, "wsl:Equal", .used, 200, 0, .replace);

    var merged: LoadedState = .{};
    defer merged.deinit(alloc);
    try merged.removed_recents.appendLoaded(alloc, "C:\\equal");
    try merged.recent_events.upsertOrdered(alloc, "C:\\equal", .removed, 100, 5, .decode);
    try std.testing.expect(try merged.hidden_profiles.insert(alloc, "wsl:Equal"));
    try merged.profile_events.upsertOrdered(alloc, "wsl:Equal", .hidden, 200, 6, .decode);

    try jump.assignPendingEventSequences(&merged);
    try jump.applyPendingState(&merged, std.math.maxInt(i64));
    try std.testing.expect(try merged.recents.contains(alloc, "C:\\equal"));
    try std.testing.expect(!try merged.removed_recents.contains(alloc, "C:\\equal"));
    try std.testing.expect(!merged.hidden_profiles.contains("wsl:Equal"));
    try std.testing.expectEqual(
        @as(u64, 7),
        (try merged.recent_events.latest(alloc, "C:\\equal")).?.order_seq,
    );
    try std.testing.expectEqual(
        @as(u64, 8),
        merged.profile_events.latest("wsl:Equal").?.order_seq,
    );
}

test "jump_list persistence orders recent destinations across paths" {
    const alloc = std.testing.allocator;
    var jump: JumpList = .{
        .alloc = alloc,
        .state_path = try alloc.dupe(u8, "unused"),
        .exe_path = null,
        .recents = .{},
        .removed_recents = .{},
        .hidden_profiles = .{},
    };
    defer jump.deinit();
    try jump.pending_recent_events.upsert(alloc, "D:\\older", .used, 10);

    var merged: LoadedState = .{};
    defer merged.deinit(alloc);
    var buffer: [32]u8 = undefined;
    for (0..max_recents) |index| {
        const path = try std.fmt.bufPrint(&buffer, "C:\\newer-{d}", .{index});
        try merged.recents.appendLoaded(alloc, path);
        try merged.recent_events.upsert(alloc, path, .used, @intCast(20 + index));
    }

    try jump.applyPendingState(&merged, std.math.maxInt(i64));
    try std.testing.expectEqual(max_recents, merged.recents.items.items.len);
    try std.testing.expectEqualStrings("C:\\newer-9", merged.recents.items.items[0]);
    try std.testing.expect(!try merged.recents.contains(alloc, "D:\\older"));
}

test "jump_list persistence keeps the newer cross-process profile event" {
    const alloc = std.testing.allocator;
    var jump: JumpList = .{
        .alloc = alloc,
        .state_path = try alloc.dupe(u8, "unused"),
        .exe_path = null,
        .recents = .{},
        .removed_recents = .{},
        .hidden_profiles = .{},
    };
    defer jump.deinit();
    try jump.pending_profile_events.upsertOrdered(alloc, "wsl:Ubuntu", .hidden, 11, counter_tag | 1024, .replace);

    var merged: LoadedState = .{};
    defer merged.deinit(alloc);
    try merged.profile_events.upsertOrdered(alloc, "wsl:Ubuntu", .used, 21, counter_tag | 2048, .decode);

    try jump.applyPendingState(&merged, std.math.maxInt(i64));
    try std.testing.expect(!merged.hidden_profiles.contains("wsl:Ubuntu"));
    const latest = merged.profile_events.latest("wsl:Ubuntu").?;
    try std.testing.expectEqual(ProfileEventKind.used, latest.kind);
    try std.testing.expectEqual(@as(i64, 20), eventUtc(latest.changed_ns, latest.order_seq));

    // The inverse ordering must also hold: an older delayed use cannot
    // unhide a profile removed later by another process.
    try jump.pending_profile_events.upsertOrdered(alloc, "wsl:Ubuntu", .used, 31, counter_tag | 3072, .replace);
    try merged.profile_events.upsertOrdered(alloc, "wsl:Ubuntu", .hidden, 41, counter_tag | 4096, .decode);
    try std.testing.expect(try merged.hidden_profiles.insert(alloc, "wsl:Ubuntu"));
    try jump.applyPendingState(&merged, std.math.maxInt(i64));
    try std.testing.expect(merged.hidden_profiles.contains("wsl:Ubuntu"));
    try std.testing.expectEqual(ProfileEventKind.hidden, merged.profile_events.latest("wsl:Ubuntu").?.kind);
}

test "jump_list unchanged recent directory still records a use event" {
    const alloc = std.testing.allocator;
    var jump: JumpList = .{
        .alloc = alloc,
        .state_path = try alloc.dupe(u8, "unused"),
        .exe_path = null,
        .recents = .{},
        .removed_recents = .{},
        .hidden_profiles = .{},
    };
    defer {
        // This test exercises the in-memory event seam only.
        jump.persist_dirty = false;
        jump.deinit();
    }

    try std.testing.expect(try jump.recents.insert(alloc, "D:\\same-head"));
    jump.noteRecent("D:\\same-head");
    try std.testing.expect(jump.persist_dirty);
    try std.testing.expect(try jump.pending_recent_additions.contains(alloc, "D:\\same-head"));
    try std.testing.expect(try jump.pending_recent_uses.contains(alloc, "D:\\same-head"));

    // A repeated use refreshes its event timestamp and must restart bounded
    // persistence even when the visible MRU model is unchanged.
    jump.persist_dirty = false;
    jump.persist_retry_count = max_rebuild_retries;
    jump.rebuild_dirty = false;
    jump.noteRecent("D:\\same-head");
    try std.testing.expect(jump.persist_dirty);
    try std.testing.expectEqual(@as(u8, 0), jump.persist_retry_count);
    try std.testing.expect(!jump.rebuild_dirty);
    try std.testing.expect(jump.timer_id != null);
}

test "jump_list rejects invalid recent use before queuing events" {
    const alloc = std.testing.allocator;
    var jump: JumpList = .{
        .alloc = alloc,
        .state_path = try alloc.dupe(u8, "unused"),
        .exe_path = null,
        .recents = .{},
        .removed_recents = .{},
        .hidden_profiles = .{},
    };
    defer jump.deinit();

    jump.noteRecent("/home/user");
    try std.testing.expectEqual(@as(usize, 0), jump.pending_recent_events.items.items.len);
    try std.testing.expectEqual(@as(usize, 0), jump.pending_recent_uses.items.items.len);
    try std.testing.expect(!jump.persist_dirty);
}

test "jump_list normalizes separators and trailing directory syntax" {
    const alloc = std.testing.allocator;
    var recents: RecentList = .{};
    defer recents.deinit(alloc);

    try std.testing.expect(try recents.insert(alloc, "C:/work/"));
    try std.testing.expectEqualStrings("C:\\work", recents.items.items[0]);
    try std.testing.expect(!try recents.insert(alloc, "c:\\WORK\\"));
    try std.testing.expectEqual(@as(usize, 1), recents.items.items.len);
}

test "jump_list rebuild skips an invalid persisted recent event" {
    const alloc = std.testing.allocator;
    var jump: JumpList = .{
        .alloc = alloc,
        .state_path = try alloc.dupe(u8, "unused"),
        .exe_path = null,
        .recents = .{},
        .removed_recents = .{},
        .hidden_profiles = .{},
    };
    defer jump.deinit();
    var merged: LoadedState = .{};
    defer merged.deinit(alloc);

    try merged.recent_events.items.append(alloc, .{
        .path = try alloc.dupe(u8, "/home/user"),
        .kind = .used,
        .changed_ns = 2,
    });
    try merged.recent_events.upsert(alloc, "C:\\valid", .used, 1);
    try jump.rebuildMergedRecents(&merged);
    try std.testing.expectEqual(@as(usize, 1), merged.recents.items.items.len);
    try std.testing.expectEqualStrings("C:\\valid", merged.recents.items.items[0]);
}

test "jump_list clears use guards after a committed rebuild is persisted later" {
    const alloc = std.testing.allocator;
    var jump: JumpList = .{
        .alloc = alloc,
        .state_path = try alloc.dupe(u8, "unused"),
        .exe_path = null,
        .recents = .{},
        .removed_recents = .{},
        .hidden_profiles = .{},
    };
    defer jump.deinit();

    try std.testing.expect(try jump.pending_recent_uses.insert(alloc, "C:\\used"));
    try std.testing.expect(try jump.pending_profile_uses.insert(alloc, "wsl:used"));
    jump.use_guards_rebuild_committed = true;
    jump.finishUseGuards(false);
    try std.testing.expectEqual(@as(usize, 1), jump.pending_recent_uses.items.items.len);
    jump.finishUseGuards(true);
    try std.testing.expectEqual(@as(usize, 0), jump.pending_recent_uses.items.items.len);
    try std.testing.expectEqual(@as(usize, 0), jump.pending_profile_uses.items.items.len);
    try std.testing.expect(!jump.use_guards_rebuild_committed);
}

fn testJumpListWithExe(alloc: Allocator) !JumpList {
    return .{
        .alloc = alloc,
        .state_path = try alloc.dupe(u8, "unused"),
        .exe_path = try alloc.dupe(u8, "C:\\noctty\\noctty.exe"),
        .recents = .{},
        .removed_recents = .{},
        .hidden_profiles = .{},
    };
}

fn testAddProfile(jump: *JumpList, key: []const u8) !void {
    try jump.profiles.append(jump.alloc, .{
        .key = try jump.alloc.dupe(u8, key),
        .title = try jump.alloc.dupe(u8, key),
        .arguments = try std.fmt.allocPrint(jump.alloc, "--profile-{s}", .{key}),
    });
}

test "jump_list a rebuild copy does not change with the model" {
    const alloc = std.testing.allocator;
    var jump = try testJumpListWithExe(alloc);
    defer {
        jump.persist_dirty = false;
        jump.deinit();
    }
    try std.testing.expect(try jump.recents.insert(alloc, "C:\\one"));
    try testAddProfile(&jump, "cmd");
    try std.testing.expect(try jump.pending_recent_uses.insert(alloc, "C:\\one"));

    const job = try jump.snapshotRebuild();
    defer job.deinit();
    try std.testing.expectEqual(jump.rebuild_seq, job.seq);

    jump.noteRecent("D:\\two");
    jump.clearProfiles();
    try std.testing.expectEqual(@as(usize, 1), job.recents.items.items.len);
    try std.testing.expectEqualStrings("C:\\one", job.recents.items.items[0]);
    try std.testing.expectEqual(@as(usize, 1), job.profiles.len);
    try std.testing.expectEqualStrings("cmd", job.profiles[0].key);
    try std.testing.expect(try job.recent_uses.contains(job.arena.allocator(), "C:\\one"));
    try std.testing.expect(job.seq != jump.rebuild_seq);
}

test "jump_list a rebuild copy leaves out what the user removed unless it was used" {
    const alloc = std.testing.allocator;
    var jump = try testJumpListWithExe(alloc);
    defer jump.deinit();
    try std.testing.expect(try jump.recents.insert(alloc, "C:\\removed"));
    try std.testing.expect(try jump.recents.insert(alloc, "C:\\used-again"));
    try std.testing.expect(try jump.pending_recent_uses.insert(alloc, "C:\\used-again"));
    try testAddProfile(&jump, "cmd");
    try testAddProfile(&jump, "pwsh");

    const job = try jump.snapshotRebuild();
    defer job.deinit();
    const job_alloc = job.arena.allocator();
    try job.removed.items.append(job_alloc, try buildWorkingDirectoryArgumentsAlloc(job_alloc, "C:\\removed"));
    try job.removed.items.append(job_alloc, try buildWorkingDirectoryArgumentsAlloc(job_alloc, "C:\\used-again"));
    _ = try job.removed.profile_keys.insert(job_alloc, "pwsh");
    try job.dropRemoved();

    try std.testing.expectEqual(@as(usize, 1), job.recents.items.items.len);
    try std.testing.expectEqualStrings("C:\\used-again", job.recents.items.items[0]);
    try std.testing.expect(job.hidden_profiles.contains("pwsh"));
    try std.testing.expect(!job.hidden_profiles.contains("cmd"));
}

test "jump_list a finished rebuild marks the list clean only for the current copy" {
    const alloc = std.testing.allocator;
    var jump = try testJumpListWithExe(alloc);
    defer {
        jump.persist_dirty = false;
        jump.deinit();
    }
    jump.rebuild_dirty = true;

    // A change after the copy was taken keeps the list dirty and re-arms.
    const stale = try jump.snapshotRebuild();
    defer stale.deinit();
    stale.id = 1;
    jump.rebuild_in_flight = .{ .id = 1, .started_ms = 0 };
    jump.markRebuildDirty();
    stale.result = {};
    jump.completeRebuild(stale);
    try std.testing.expect(jump.rebuild_in_flight == null);
    try std.testing.expect(jump.rebuild_dirty);
    try std.testing.expect(jump.timer_id != null);

    const current = try jump.snapshotRebuild();
    defer current.deinit();
    current.id = 2;
    jump.rebuild_in_flight = .{ .id = 2, .started_ms = 0 };
    try std.testing.expect(try jump.pending_recent_uses.insert(alloc, "C:\\used"));
    current.result = {};
    jump.completeRebuild(current);
    try std.testing.expect(!jump.rebuild_dirty);
    // Nothing waits to be persisted, so the use guards clear with it.
    try std.testing.expectEqual(@as(usize, 0), jump.pending_recent_uses.items.items.len);

    // An abandoned commit landing after a newer one dirties the list again.
    jump.rebuild_dirty = false;
    current.id = 3;
    jump.completeRebuild(current);
    try std.testing.expect(jump.rebuild_dirty);
}

test "jump_list waits longer before replacing each commit it gave up on" {
    try std.testing.expectEqual(@as(u64, 10_000), rebuildAbandonMs(0));
    try std.testing.expectEqual(@as(u64, 20_000), rebuildAbandonMs(1));
    try std.testing.expectEqual(@as(u64, 640_000), rebuildAbandonMs(6));
    try std.testing.expectEqual(@as(u64, 640_000), rebuildAbandonMs(255));
}

test "jump_list keeps use guards while a rebuild built with them is in flight" {
    const alloc = std.testing.allocator;
    var jump = try testJumpListWithExe(alloc);
    defer jump.deinit();
    try std.testing.expect(try jump.pending_recent_uses.insert(alloc, "C:\\used"));
    jump.use_guards_rebuild_committed = true;
    jump.rebuild_outstanding = 1;
    jump.finishUseGuards(true);
    try std.testing.expectEqual(@as(usize, 1), jump.pending_recent_uses.items.items.len);
    jump.rebuild_outstanding = 0;
    jump.finishUseGuards(true);
    try std.testing.expectEqual(@as(usize, 0), jump.pending_recent_uses.items.items.len);
}

test "jump_list a commit given up on cannot remove an item used since" {
    const alloc = std.testing.allocator;
    var jump = try testJumpListWithExe(alloc);
    defer {
        jump.persist_dirty = false;
        jump.deinit();
    }
    try std.testing.expect(try jump.recents.insert(alloc, "C:\\reopened"));

    // Job A read the user's removal and stalled; B replaced it.
    const stalled = try jump.snapshotRebuild();
    defer stalled.deinit();
    stalled.id = 1;
    stalled.handed_off = true;
    const stalled_alloc = stalled.arena.allocator();
    try stalled.removed.items.append(stalled_alloc, try buildWorkingDirectoryArgumentsAlloc(stalled_alloc, "C:\\reopened"));
    stalled.result = {};
    const replacement = try jump.snapshotRebuild();
    defer replacement.deinit();
    replacement.id = 2;
    replacement.handed_off = true;
    replacement.result = {};
    jump.rebuild_outstanding = 2;
    jump.rebuild_in_flight = .{ .id = 2, .started_ms = 0 };

    // The user opens the directory again; B lands first and is persisted.
    jump.noteRecent("C:\\reopened");
    replacement.seq = jump.rebuild_seq;
    jump.completeRebuild(replacement);
    jump.finishUseGuards(true);
    try std.testing.expect(try jump.pending_recent_uses.contains(alloc, "C:\\reopened"));

    // A lands late: the use still protects the directory.
    jump.completeRebuild(stalled);
    try std.testing.expect(try jump.recents.contains(alloc, "C:\\reopened"));
    try std.testing.expect(!try jump.removed_recents.contains(alloc, "C:\\reopened"));
    try std.testing.expectEqual(@as(u32, 0), jump.rebuild_outstanding);
}

test "jump_list a finished rebuild records the user's removals in the model" {
    const alloc = std.testing.allocator;
    var jump = try testJumpListWithExe(alloc);
    defer {
        jump.persist_dirty = false;
        jump.deinit();
    }
    try std.testing.expect(try jump.recents.insert(alloc, "C:\\removed"));
    try std.testing.expect(try jump.recents.insert(alloc, "C:\\kept"));
    try testAddProfile(&jump, "pwsh");

    // An earlier removal that has not been saved yet keeps its own time.
    try std.testing.expect(try jump.recents.insert(alloc, "C:\\earlier"));
    var earlier: RemovedArguments = .{};
    defer earlier.deinit(alloc);
    try earlier.items.append(alloc, try buildWorkingDirectoryArgumentsAlloc(alloc, "C:\\earlier"));
    try jump.applyRemoved(&earlier);
    jump.pending_recent_events.items.items[0].changed_ns = 10;
    jump.persist_dirty = false;

    const job = try jump.snapshotRebuild();
    defer job.deinit();
    job.id = 7;
    jump.rebuild_in_flight = .{ .id = 7, .started_ms = 0 };
    const job_alloc = job.arena.allocator();
    try job.removed.items.append(job_alloc, try buildWorkingDirectoryArgumentsAlloc(job_alloc, "C:\\removed"));
    _ = try job.removed.profile_keys.insert(job_alloc, "pwsh");
    // A failed commit still records what BeginList reported.
    job.result = error.CommitListFailed;
    jump.completeRebuild(job);

    try std.testing.expectEqual(@as(usize, 1), jump.recents.items.items.len);
    try std.testing.expectEqualStrings("C:\\kept", jump.recents.items.items[0]);
    try std.testing.expect(try jump.removed_recents.contains(alloc, "C:\\removed"));
    try std.testing.expectEqual(
        @as(i64, 10),
        (try jump.pending_recent_events.latest(alloc, "C:\\earlier")).?.changed_ns,
    );
    try std.testing.expect(jump.hidden_profiles.contains("pwsh"));
    try std.testing.expect(jump.persist_dirty);
    try std.testing.expectEqual(@as(u8, 1), jump.rebuild_retry_count);
    try std.testing.expect(jump.timer_id != null);
}

test "jump_list slot budget reserves profiles before recents" {
    try std.testing.expectEqual(@as(usize, 5), recentSlotCount(10, 10, 5));
    try std.testing.expectEqual(@as(usize, 1), recentSlotCount(3, 10, 5));
    try std.testing.expectEqual(@as(usize, 3), recentSlotCount(3, 10, 0));
    try std.testing.expectEqual(@as(usize, 0), recentSlotCount(0, 10, 2));
    try std.testing.expectEqual(@as(usize, 1), recentSlotCount(1, 10, 2));
    try std.testing.expectEqual(@as(usize, 2), recentSlotCount(10, 2, 2));
    try std.testing.expectEqual(@as(usize, 2), profileSlotCount(3, 1, 5));
    try std.testing.expectEqual(@as(usize, 0), profileSlotCount(3, 3, 5));
}

test "jump_list removed profile tombstone persists until profile use" {
    var hidden: ProfileTombstones = .{};
    defer hidden.deinit(std.testing.allocator);
    try std.testing.expect(try hidden.insert(std.testing.allocator, "wsl:Ubuntu"));
    try std.testing.expect(!try hidden.insert(std.testing.allocator, "wsl:Ubuntu"));
    try std.testing.expect(hidden.contains("wsl:Ubuntu"));
    try std.testing.expect(hidden.remove(std.testing.allocator, "wsl:Ubuntu"));
    try std.testing.expect(!hidden.contains("wsl:Ubuntu"));
    try std.testing.expect(!hidden.remove(std.testing.allocator, "wsl:Ubuntu"));

    var key_buffer: [32]u8 = undefined;
    for (0..max_profile_tombstones + 1) |index| {
        const key = try std.fmt.bufPrint(&key_buffer, "wsl:distro-{d}", .{index});
        try std.testing.expect(try hidden.insert(std.testing.allocator, key));
    }
    try std.testing.expectEqual(max_profile_tombstones, hidden.items.items.len);
    try std.testing.expect(!hidden.contains("wsl:distro-0"));
    try std.testing.expect(hidden.contains("wsl:distro-128"));
}

test "jump_list rebuild retry budget is bounded" {
    var retry_count: u8 = 0;
    var expected: u8 = 1;
    while (expected <= max_rebuild_retries) : (expected += 1) {
        retry_count = nextRebuildRetryCount(retry_count).?;
        try std.testing.expectEqual(expected, retry_count);
    }
    try std.testing.expect(nextRebuildRetryCount(retry_count) == null);
}

test "jump_list links a user profile by name, never by its environment" {
    const alloc = std.testing.allocator;
    var jump: JumpList = .{
        .alloc = alloc,
        .state_path = try alloc.dupe(u8, "unused"),
        .exe_path = null,
        .recents = .{},
        .removed_recents = .{},
        .hidden_profiles = .{},
    };
    defer {
        jump.persist_dirty = false;
        jump.deinit();
    }
    const profiles = [_]windows_shell.Profile{
        .{ .kind = .cmd, .key = "cmd.exe", .label = "Command Prompt", .command = .{ .direct = &.{"C:\\Windows\\System32\\cmd.exe"} } },
        .{
            .kind = .user,
            .key = "user:py",
            .label = "Python",
            .command = .{ .direct = &.{"cmd.exe"} },
            .user = .{ .command_line = "cmd.exe", .env = &.{.{ .key = "SECRET_TOKEN", .value = "do-not-persist" }} },
        },
    };
    try jump.updateProfilesAlloc(&profiles, null);
    try std.testing.expectEqual(@as(usize, 2), jump.profiles.items.len);
    try std.testing.expectEqualStrings("cmd.exe", jump.profiles.items[0].key);
    try std.testing.expectEqualStrings("user:py", jump.profiles.items[1].key);
    try std.testing.expectEqualStrings("Python", jump.profiles.items[1].title);
    // Exactly the selector, and no directory of its own: home, as from the picker.
    try std.testing.expectEqualStrings(
        "--single-instance=false --command= --initial-command= --default-profile=user:py --working-directory=home",
        jump.profiles.items[1].arguments,
    );
    for (jump.profiles.items) |item| {
        try std.testing.expect(std.mem.indexOf(u8, item.arguments, "do-not-persist") == null);
        try std.testing.expect(std.mem.indexOf(u8, item.arguments, "SECRET_TOKEN") == null);
    }

    // A pinned directory is the profile's to apply, so the link names none.
    var pinned = profiles[1];
    pinned.working_directory = .{ .path = "D:\\work dir" };
    const pinned_args = try buildProfileArgumentsForProfileAlloc(alloc, &pinned, null);
    defer alloc.free(pinned_args);
    try std.testing.expectEqualStrings(
        "--single-instance=false --command= --initial-command= --default-profile=user:py",
        pinned_args,
    );
    pinned.working_directory = .inherit;
    const inherit_args = try buildProfileArgumentsForProfileAlloc(alloc, &pinned, null);
    defer alloc.free(inherit_args);
    try std.testing.expectEqualStrings(pinned_args, inherit_args);

    // The new process reads those arguments back as the selector they are.
    var argv = try std.process.Args.IteratorGeneral(.{}).init(alloc, jump.profiles.items[1].arguments);
    defer argv.deinit();
    for ([_][]const u8{
        "--single-instance=false",
        "--command=",
        "--initial-command=",
        "--default-profile=user:py",
        "--working-directory=home",
    }) |want| try std.testing.expectEqualStrings(want, argv.next().?);
    try std.testing.expect(argv.next() == null);
}

test "jump_list names a Visual Studio shell by its key" {
    const alloc = std.testing.allocator;
    const profile: windows_shell.Profile = .{
        .kind = .vs_dev_shell,
        .key = "vs:6bb7cfd9:pwsh",
        .label = "Developer PowerShell for VS 18",
        .command = .{ .direct = &.{ "C:\\Program Files\\PowerShell\\7\\pwsh.exe", "-NoExit", "-Command", "&{Import-Module 'C:\\VS\\m.dll'; Enter-VsDevShell 6bb7cfd9}" } },
    };
    // noctty started with no `--visual-studio-profiles=`: the link names
    // none, so the files decide it for the new process too, and a later edit
    // of the setting still reaches it (a link that wrote the running mode
    // would hold `newest` on the command line over a file's `all` forever).
    const args = try buildProfileArgumentsForProfileAlloc(alloc, &profile, null);
    defer alloc.free(args);
    try std.testing.expectEqualStrings(
        "--single-instance=false --command= --initial-command= --default-profile=vs:6bb7cfd9:pwsh --working-directory=home",
        args,
    );
    {
        var cfg = try testLoadJumpListLink(alloc, "visual-studio-profiles = all\n", args);
        defer cfg.deinit();
        try std.testing.expect(cfg.@"visual-studio-profiles" == .all);
        try std.testing.expectEqualStrings("vs:6bb7cfd9:pwsh", cfg.@"default-profile".?);
    }

    // Started with `--visual-studio-profiles=all` over a file's `none`: the
    // link passes that argument on, and the new process, reading the same
    // file, still has the mode that lists the shell.
    const all_args = try buildProfileArgumentsForProfileAlloc(alloc, &profile, "--visual-studio-profiles=all");
    defer alloc.free(all_args);
    try std.testing.expectEqualStrings(
        "--single-instance=false --command= --initial-command= --visual-studio-profiles=all --default-profile=vs:6bb7cfd9:pwsh --working-directory=home",
        all_args,
    );
    {
        var cfg = try testLoadJumpListLink(alloc, "visual-studio-profiles = none\n", all_args);
        defer cfg.deinit();
        try std.testing.expect(cfg.@"visual-studio-profiles" == .all);
        try std.testing.expectEqualStrings("vs:6bb7cfd9:pwsh", cfg.@"default-profile".?);
    }

    // A user profile's link has no reason to name it.
    var user = profile;
    user.kind = .user;
    user.key = "user:py";
    const user_args = try buildProfileArgumentsForProfileAlloc(alloc, &user, "--visual-studio-profiles=all");
    defer alloc.free(user_args);
    try std.testing.expect(std.mem.indexOf(u8, user_args, "visual-studio-profiles") == null);
}

/// A config as the process a jump-list link starts reads it: the file
/// `file_text`, then the link's arguments `link_args`.
fn testLoadJumpListLink(alloc: Allocator, file_text: []const u8, link_args: []const u8) !@import("../config/Config.zig") {
    const Config = @import("../config/Config.zig");
    const cli_args = @import("../cli/args.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "config.ghostty", .data = file_text });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "config.ghostty", alloc);
    defer alloc.free(path);
    var argv = try std.process.Args.IteratorGeneral(.{}).init(alloc, link_args);
    defer argv.deinit();
    var child_args: std.ArrayList([]const u8) = .empty;
    defer child_args.deinit(alloc);
    while (argv.next()) |arg| try child_args.append(alloc, arg);
    var cfg = try Config.default(alloc);
    errdefer cfg.deinit();
    try cfg.loadFile(alloc, path);
    var iter: cli_args.ArgsIterator(cli_args.SliceIterator) = .{ .iterator = cli_args.sliceIterator(child_args.items) };
    try cfg.loadIter(alloc, &iter);
    return cfg;
}

test "jump_list gives a hidden profile no link" {
    const alloc = std.testing.allocator;
    var jump: JumpList = .{
        .alloc = alloc,
        .state_path = try alloc.dupe(u8, "unused"),
        .exe_path = null,
        .recents = .{},
        .removed_recents = .{},
        .hidden_profiles = .{},
    };
    defer {
        jump.persist_dirty = false;
        jump.deinit();
    }
    const profiles = [_]windows_shell.Profile{
        .{ .kind = .cmd, .key = "cmd.exe", .label = "Command Prompt", .command = .{ .direct = &.{"C:\\Windows\\System32\\cmd.exe"} } },
        .{ .kind = .wsl_distro, .key = "wsl:docker-desktop", .label = "WSL: docker-desktop", .command = .{ .direct = &.{ "wsl.exe", "-d", "docker-desktop" } }, .hidden = true },
        .{ .kind = .user, .key = "user:gone", .label = "Gone", .command = .{ .direct = &.{"cmd.exe"} }, .user = .{ .command_line = "cmd.exe" }, .hidden = true },
    };
    try jump.updateProfilesAlloc(&profiles, null);
    try std.testing.expectEqual(@as(usize, 1), jump.profiles.items.len);
    try std.testing.expectEqualStrings("cmd.exe", jump.profiles.items[0].key);
}

test "jump_list startup profile discovery stays pending until completion" {
    const alloc = std.testing.allocator;
    var jump: JumpList = .{
        .alloc = alloc,
        .state_path = try alloc.dupe(u8, "unused"),
        .exe_path = null,
        .recents = .{},
        .removed_recents = .{},
        .hidden_profiles = .{},
        .startup_profile_discovery_pending = true,
    };
    defer {
        jump.persist_dirty = false;
        jump.deinit();
    }

    try std.testing.expect(jump.startupProfileDiscoveryPending());
    jump.startup_profile_discovery_retry_count = max_rebuild_retries;
    jump.retryStartupProfileDiscovery();
    try std.testing.expect(jump.timer_id == null);
    try std.testing.expectEqual(max_rebuild_retries, jump.startup_profile_discovery_retry_count);
    jump.noteRecent("C:\\recovery-trigger");
    try std.testing.expectEqual(@as(u8, 0), jump.startup_profile_discovery_retry_count);
    try std.testing.expect(jump.timer_id != null);
    // A failed discovery leaves the request untouched; only the caller's
    // explicit success transition consumes it.
    try std.testing.expect(jump.startupProfileDiscoveryPending());
    jump.completeStartupProfileDiscovery();
    try std.testing.expect(!jump.startupProfileDiscoveryPending());
}

test "jump_list raw COM interfaces preserve pointer layout and PROPVARIANT ABI" {
    const pointer_size = @sizeOf(*anyopaque);

    try std.testing.expectEqual(@as(usize, 0), @offsetOf(ICustomDestinationList, "vtbl"));
    try std.testing.expectEqual(3 * pointer_size, @offsetOf(ICustomDestinationListVtbl, "SetAppID"));
    try std.testing.expectEqual(4 * pointer_size, @offsetOf(ICustomDestinationListVtbl, "BeginList"));
    try std.testing.expectEqual(5 * pointer_size, @offsetOf(ICustomDestinationListVtbl, "AppendCategory"));
    try std.testing.expectEqual(8 * pointer_size, @offsetOf(ICustomDestinationListVtbl, "CommitList"));
    try std.testing.expectEqual(9 * pointer_size, @offsetOf(ICustomDestinationListVtbl, "GetRemovedDestinations"));
    try std.testing.expectEqual(11 * pointer_size, @offsetOf(ICustomDestinationListVtbl, "AbortList"));
    try std.testing.expectEqual(5 * pointer_size, @offsetOf(IObjectCollectionVtbl, "AddObject"));
    try std.testing.expectEqual(10 * pointer_size, @offsetOf(IShellLinkWVtbl, "GetArguments"));
    try std.testing.expectEqual(11 * pointer_size, @offsetOf(IShellLinkWVtbl, "SetArguments"));
    try std.testing.expectEqual(17 * pointer_size, @offsetOf(IShellLinkWVtbl, "SetIconLocation"));
    try std.testing.expectEqual(20 * pointer_size, @offsetOf(IShellLinkWVtbl, "SetPath"));
    try std.testing.expectEqual(6 * pointer_size, @offsetOf(IPropertyStoreVtbl, "SetValue"));
    try std.testing.expectEqual(7 * pointer_size, @offsetOf(IPropertyStoreVtbl, "Commit"));

    try std.testing.expectEqual(@as(usize, 0), @offsetOf(PROPERTYKEY, "fmtid"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(PROPERTYKEY, "pid"));
    try std.testing.expectEqual(@as(usize, 20), @sizeOf(PROPERTYKEY));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(PROPVARIANT, "vt"));
    try std.testing.expectEqual(@as(usize, 2), @offsetOf(PROPVARIANT, "reserved1"));
    try std.testing.expectEqual(@as(usize, 4), @offsetOf(PROPVARIANT, "reserved2"));
    try std.testing.expectEqual(@as(usize, 6), @offsetOf(PROPVARIANT, "reserved3"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(PROPVARIANT, "value"));
    try std.testing.expectEqual(if (@sizeOf(usize) == 8) @as(usize, 24) else 16, @sizeOf(PROPVARIANT));
}

test "jump_list property keys and AUMID match Windows shell contracts" {
    try std.testing.expectEqualDeep(
        GUID.parse("{9F4C2855-9F79-4B39-A8D0-E1D42DE1D5F3}"),
        PKEY_AppUserModel_ID.fmtid,
    );
    try std.testing.expectEqual(@as(DWORD, 5), PKEY_AppUserModel_ID.pid);
    try std.testing.expectEqualDeep(
        GUID.parse("{F29F85E0-4FF9-1068-AB91-08002B27B3D9}"),
        PKEY_Title.fmtid,
    );
    try std.testing.expectEqualStrings("io.github.amanthanvi.noctty", win32_aumid.aumid_utf8);
}
