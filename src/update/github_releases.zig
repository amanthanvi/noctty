const std = @import("std");
const win32_sys = @import("../apprt/win32/sys.zig");
const win32_types = @import("../apprt/win32_types.zig");
const builtin = @import("builtin");
const wuffs = @import("wuffs");
const build_config = @import("../build_config.zig");
const internal_os = @import("../os/main.zig");
const conpty_redist = @import("conpty_redist.zig");
pub const portable_apply = @import("portable_apply.zig");
const http_windows = @import("http_windows.zig");
const update_util = @import("util.zig");
const win32_prefixed_path = @import("../apprt/win32_prefixed_path.zig");
const portableRelativePathAlloc = update_util.portableRelativePathAlloc;
const parseSha256Hex = update_util.parseSha256Hex;
const sha256File = update_util.sha256File;
const sha256OpenFile = update_util.sha256OpenFile;
const updateIo = update_util.updateIo;

const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;
const log = std.log.scoped(.update_github_releases);

pub const Feed = @import("feed.zig");
pub const latest_stable_api_url = Feed.github;
const isValidFeedUrl = Feed.isValidFeedUrl;
const validateHttpsUrl = Feed.validateHttpsUrl;
pub const windows_checksums_asset_name_legacy = "SHA256SUMS.txt";
// Microsoft PE/COFF Machine values, mirrored by
// scripts/windows-architecture.ps1.
const pe_machine_amd64: u16 = 0x8664;
const pe_machine_arm64: u16 = 0xaa64;
// Microsoft PE/COFF places the PE-header file pointer at DOS offset 0x3c.
const pe_header_pointer_offset: u64 = 0x3c;
const windows_asset_metadata = switch (builtin.cpu.arch) {
    .aarch64 => .{
        .arch = "arm64",
        .checksums_asset_name = "SHA256SUMS-windows-arm64.txt",
        .pe_machine = pe_machine_arm64,
    },
    .x86_64 => .{
        .arch = "x64",
        .checksums_asset_name = "SHA256SUMS-windows-x64.txt",
        .pe_machine = pe_machine_amd64,
    },
    else => @compileError("unsupported Windows architecture for installer assets"),
};

pub const throttle_seconds: i64 = 24 * 60 * 60;
const pinned_publisher_spki_sha256 = [_][Sha256.digest_length]u8{
    // SHA-256(SubjectPublicKeyInfo DER) for the pre-rename
    // "CN=winghostty Local Dev Signing" certificate (that is the actual
    // Subject on the existing key; the project is now Noctty),
    // valid 2026-04-30..2029-04-30. Extracted from v1.3.117 Windows setup asset.
    .{
        0x67, 0x1e, 0xc8, 0x22, 0xc4, 0x1f, 0x39, 0xb1,
        0xd7, 0x9c, 0x31, 0xd2, 0x71, 0x69, 0xb3, 0x74,
        0x86, 0x33, 0x3c, 0x00, 0x8c, 0x7a, 0x03, 0x82,
        0x61, 0xb4, 0xfa, 0xe5, 0x38, 0x18, 0xce, 0x2a,
    },
};

// ADR 0006. Release verification reads these literal allowlists too. The
// subscriber EKU survives daily leaf rotation. The PCA pin covers the full
// TBSCertificate DER (including its tag and length), not the wrapper.
const pinned_publisher_artifact_signing_ekus = [_][]const u8{
    "1.3.6.1.4.1.311.97.628917589.770699602.341301057.223061844",
};
const pinned_publisher_artifact_signing_pca_tbs_sha256 = [_][]const u8{
    "33100df4cadaab7a1d369e1fef6c97d865bfb5039387c6bc886e7245bafc5bb8",
};

pub const State = struct {
    last_checked_at: i64 = 0,
    last_seen_version: ?[]u8 = null,
    release_feed_url: ?[]u8 = null,
    release_url: ?[]u8 = null,
    downloads: DownloadAvailability = .{},
    dismissed_version: ?[]u8 = null,
    staged_version: ?[]u8 = null,
    staged_kind: ?portable_apply.StagedKind = null,
    staged_installer_path: ?[]u8 = null,
    staged_portable_path: ?[]u8 = null,
    staged_payload_path: ?[]u8 = null,
    staged_sha256: ?[]u8 = null,
    /// Feed URL the staged installer came from. State written before this
    /// field existed has no value; that state can only have come from the
    /// compiled-in default, so `stagedFeedUrl` reports the default for it.
    staged_feed_url: ?[]u8 = null,
    staged_at: i64 = 0,
    apply_requested_at: i64 = 0,
    portable_apply_phase: ?portable_apply.Phase = null,
    portable_backup_path: ?[]u8 = null,
    portable_confirmation_token: ?[]u8 = null,

    pub fn stagedFeedUrl(self: *const State) []const u8 {
        return self.staged_feed_url orelse latest_stable_api_url;
    }

    fn releaseFeedMatches(self: *const State, url: []const u8) bool {
        // As with stagedFeedUrl, releases remembered before feed selection
        // existed can only belong to the built-in feed.
        return std.mem.eql(u8, self.release_feed_url orelse latest_stable_api_url, url);
    }

    fn installerApplyPending(self: *const State) bool {
        return self.staged_kind == .installer and self.apply_requested_at != 0;
    }

    fn requireIdleStage(self: *const State) !void {
        if (self.portable_apply_phase != null) return error.PortableUpdateTransactionActive;
        if (self.installerApplyPending()) return error.InstallerApplyPending;
    }

    /// Drop every staged-install field. Returns true when something was
    /// cleared, so the caller knows the on-disk state must be rewritten and
    /// any live update notice for that staged install is now stale.
    pub fn clearStagedInstall(self: *State, alloc: Allocator) bool {
        var cleared = false;
        inline for (.{
            "staged_version",
            "staged_installer_path",
            "staged_portable_path",
            "staged_payload_path",
            "staged_sha256",
            "staged_feed_url",
        }) |field| {
            if (@field(self, field)) |value| {
                alloc.free(value);
                @field(self, field) = null;
                cleared = true;
            }
        }
        if (self.staged_kind != null) {
            self.staged_kind = null;
            cleared = true;
        }
        if (self.staged_at != 0) {
            self.staged_at = 0;
            cleared = true;
        }
        if (self.apply_requested_at != 0) {
            self.apply_requested_at = 0;
            cleared = true;
        }
        return cleared;
    }

    pub fn deinit(self: *State, alloc: Allocator) void {
        if (self.last_seen_version) |value| alloc.free(value);
        if (self.release_feed_url) |value| alloc.free(value);
        if (self.release_url) |value| alloc.free(value);
        if (self.dismissed_version) |value| alloc.free(value);
        if (self.staged_version) |value| alloc.free(value);
        if (self.staged_installer_path) |value| alloc.free(value);
        if (self.staged_portable_path) |value| alloc.free(value);
        if (self.staged_payload_path) |value| alloc.free(value);
        if (self.staged_sha256) |value| alloc.free(value);
        if (self.staged_feed_url) |value| alloc.free(value);
        if (self.portable_backup_path) |value| alloc.free(value);
        if (self.portable_confirmation_token) |value| alloc.free(value);
        self.* = undefined;
    }
};

/// Only remember which packages were offered for this architecture. Asset
/// links can contain temporary signatures and are fetched anew on Download.
const DownloadAvailability = struct {
    installer: bool = false,
    portable: bool = false,
};

pub const Release = struct {
    version_text: []u8,
    release_url: []u8,
    windows_install: ?WindowsInstallCandidate = null,
    cached_downloads: DownloadAvailability = .{},

    pub fn offersDownload(self: Release, kind: portable_apply.StagedKind) bool {
        const assets = self.windows_install orelse return switch (kind) {
            .installer => self.cached_downloads.installer,
            .portable => self.cached_downloads.portable,
        };
        return switch (kind) {
            .installer => assets.installer_url != null,
            .portable => assets.portable_url != null and assets.portable_manifest_url != null,
        };
    }

    pub fn deinit(self: *Release, alloc: Allocator) void {
        if (self.windows_install) |*candidate| candidate.deinit(alloc);
        alloc.free(self.version_text);
        alloc.free(self.release_url);
        self.* = undefined;
    }
};

pub const WindowsInstallCandidate = struct {
    installer_name: []u8,
    installer_url: ?[]u8,
    portable_name: ?[]u8 = null,
    portable_url: ?[]u8 = null,
    portable_manifest_name: ?[]u8 = null,
    portable_manifest_url: ?[]u8 = null,
    checksums_url: []u8,

    pub fn deinit(self: *WindowsInstallCandidate, alloc: Allocator) void {
        alloc.free(self.installer_name);
        if (self.installer_url) |value| alloc.free(value);
        if (self.portable_name) |value| alloc.free(value);
        if (self.portable_url) |value| alloc.free(value);
        if (self.portable_manifest_name) |value| alloc.free(value);
        if (self.portable_manifest_url) |value| alloc.free(value);
        alloc.free(self.checksums_url);
        self.* = undefined;
    }
};

pub const StagedWindowsInstall = struct {
    kind: portable_apply.StagedKind,
    version_text: []u8,
    artifact_path: []u8,
    payload_path: ?[]u8 = null,
    sha256_hex: []u8,
    locked_stage_dir: ?std.Io.File = null,
    locked_file: ?std.Io.File = null,

    pub fn deinit(self: *StagedWindowsInstall, alloc: Allocator) void {
        if (self.locked_file) |file| file.close(updateIo());
        if (self.locked_stage_dir) |file| file.close(updateIo());
        alloc.free(self.version_text);
        alloc.free(self.artifact_path);
        if (self.payload_path) |value| alloc.free(value);
        alloc.free(self.sha256_hex);
        self.* = undefined;
    }
};

pub const CheckResult = union(enum) {
    up_to_date,
    throttled,
    update_available: Release,

    pub fn deinit(self: *CheckResult, alloc: Allocator) void {
        switch (self.*) {
            .update_available => |*release| release.deinit(alloc),
            else => {},
        }
        self.* = undefined;
    }
};

/// Outcome of one check, plus whatever the caller has to react to beyond the
/// result itself.
pub const CheckOutcome = struct {
    result: CheckResult,
    /// State belonging to a previously configured feed (a cached release, a
    /// dismissal, or a staged installer) was discarded during this check.
    /// Any live update notice came from that same feed, so the caller must
    /// drop it.
    feed_state_invalidated: bool = false,

    pub fn deinit(self: *CheckOutcome, alloc: Allocator) void {
        self.result.deinit(alloc);
        self.* = undefined;
    }
};

pub const CheckOptions = struct {
    current_version: std.SemanticVersion,
    release_feed_url: []const u8,
    force: bool = false,
    respect_dismissal: bool = true,
    now: i64 = 0,
    cancelled: ?*const std.atomic.Value(bool) = null,
};

/// A nonempty override is an explicit network boundary. An invalid mirror
/// must never fall through to a different host, even for a manual check.
pub fn resolveReleaseFeedUrl(alloc: Allocator, configured: ?[]const u8) ![]u8 {
    const explicit = std.mem.trim(u8, configured orelse "", &std.ascii.whitespace);
    if (explicit.len != 0) {
        if (!isValidFeedUrl(explicit)) return error.InvalidConfiguredUpdateFeed;
        return alloc.dupe(u8, explicit);
    }
    const raw = internal_os.getEnvVarOwned(alloc, "NOCTTY_UPDATE_FEED_URL") catch |err| switch (err) {
        error.EnvironmentVariableNotFound => return alloc.dupe(u8, latest_stable_api_url),
        else => return err,
    };
    defer alloc.free(raw);
    const env = std.mem.trim(u8, raw, &std.ascii.whitespace);
    if (env.len != 0) {
        if (!isValidFeedUrl(env)) return error.InvalidEnvironmentUpdateFeed;
        return alloc.dupe(u8, env);
    }
    return alloc.dupe(u8, latest_stable_api_url);
}

pub fn defaultStatePath(alloc: Allocator) ![]u8 {
    var environ_map = try update_util.processEnviron().createMap(alloc);
    defer environ_map.deinit();
    return internal_os.xdg.state(updateIo(), alloc, &environ_map, .{
        .subdir = build_config.data_dir_name ++ "/update-state.json",
    });
}

/// Make directory `path` and its parents as 0.15's `makePath` did: a `path`
/// that is already a directory, through a link or junction too, is left as it
/// is. Zig 0.17's `createDirPath` reads an existing last component without
/// following it and refuses a link with `error.NotDir`, before the identity
/// check a stage directory gets next (`lockedHandleMatchesPath`, then
/// `InvalidUpdateStageRoot`), which is the check that refuses a link there,
/// one planted before the create or after it. The state folder itself may be
/// a link (a moved folder linked back): its state is read and saved through
/// it, and only staging refuses it (ZIG017-CREATEDIRPATH-LINK-01).
fn makeDirPath(path: []const u8) !void {
    const io = updateIo();
    if (std.Io.Dir.cwd().openDir(io, path, .{ .follow_symlinks = true })) |existing| {
        existing.close(io);
    } else |err| switch (err) {
        error.FileNotFound => try std.Io.Dir.cwd().createDirPath(io, path),
        else => |e| return e,
    }
}

fn openStateLock(path: []const u8) !std.Io.File {
    if (std.fs.path.dirname(path)) |dir_path| try makeDirPath(dir_path);
    var lock_path_buf: [std.fs.max_path_bytes + ".lock".len]u8 = undefined;
    const lock_path = try std.fmt.bufPrint(&lock_path_buf, "{s}.lock", .{path});
    return std.Io.Dir.createFileAbsolute(updateIo(), lock_path, .{
        .read = true,
        .truncate = false,
        .lock = .exclusive,
    });
}

const StagingWorkLock = struct {
    state_root: std.Io.File,
    updates_root: std.Io.File,
    work: std.Io.File,

    pub fn close(self: *@This()) void {
        self.work.close(updateIo());
        self.updates_root.close(updateIo());
        self.state_root.close(updateIo());
    }
};

/// Staging can span a network transfer or the elevation prompt in another
/// process. Neither a worker nor the UI should wait for that process.
pub fn tryLockStaging(alloc: Allocator, state_path: []const u8) !StagingWorkLock {
    const state_dir = std.fs.path.dirname(state_path) orelse return error.InvalidStatePath;
    var state_root = try openLockedStageDirectory(state_dir);
    errdefer state_root.close(updateIo());
    if (!try lockedHandleMatchesPath(alloc, state_dir, state_root.handle)) {
        return error.InvalidUpdateStageRoot;
    }
    const updates_dir = try std.fs.path.join(alloc, &.{ state_dir, "updates" });
    defer alloc.free(updates_dir);
    try makeDirPath(updates_dir);
    var updates_root = try openLockedStageDirectory(updates_dir);
    errdefer updates_root.close(updateIo());
    if (!try lockedHandleMatchesPath(alloc, updates_dir, updates_root.handle)) {
        return error.InvalidUpdateStageRoot;
    }
    const lock_path = try std.fs.path.join(alloc, &.{ updates_dir, "staging-work.lock" });
    defer alloc.free(lock_path);
    const work = std.Io.Dir.createFileAbsolute(updateIo(), lock_path, .{
        .lock_nonblocking = true,
        .read = true,
        .truncate = false,
        .lock = .exclusive,
    }) catch |err| switch (err) {
        error.WouldBlock => return error.UpdateStagingBusy,
        else => return err,
    };
    return .{ .state_root = state_root, .updates_root = updates_root, .work = work };
}

fn pruneObsoleteStageDirectories(
    alloc: Allocator,
    state_path: []const u8,
    keep_version: ?[]const u8,
) !void {
    const state_dir = std.fs.path.dirname(state_path) orelse return error.InvalidStatePath;
    const updates_dir = try std.fs.path.join(alloc, &.{ state_dir, "updates" });
    defer alloc.free(updates_dir);
    var locked_updates = try openLockedStageDirectory(updates_dir);
    defer locked_updates.close(updateIo());
    if (!try lockedHandleMatchesPath(alloc, updates_dir, locked_updates.handle)) {
        return error.InvalidUpdateStageRoot;
    }
    var updates = std.Io.Dir.openDirAbsolute(updateIo(), updates_dir, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer updates.close(updateIo());

    var iterator = updates.iterate();
    while (try iterator.next(updateIo())) |entry| {
        if (entry.kind != .directory) continue;
        if (keep_version) |keep| {
            if (windowsPathEqual(entry.name, keep)) continue;
        }
        _ = std.SemanticVersion.parse(entry.name) catch continue;
        {
            const stage_path = try std.fs.path.join(alloc, &.{ updates_dir, entry.name });
            defer alloc.free(stage_path);
            try portable_apply.cleanupUpdatePath(stage_path);
        }
    }
}

// Two copies of the feed URL, a release page, and the escaped Windows
// paths must fit together. Never publish a file our own reader will refuse.
const max_state_bytes = 512 * 1024;

pub fn loadState(alloc: Allocator, path: []const u8) !State {
    // 0.15's `openFileAbsolute` refused a directory (`error.IsDir`); 0.17's
    // opens one unless told not to.
    const file = std.Io.Dir.openFileAbsolute(updateIo(), path, .{ .allow_directory = false }) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return err,
    };
    defer file.close(updateIo());

    const contents = try update_util.readToEndAlloc(file, alloc, max_state_bytes);
    defer alloc.free(contents);
    if (contents.len == 0) return .{};

    const parsed = std.json.parseFromSlice(std.json.Value, alloc, contents, .{}) catch {
        return .{};
    };
    defer parsed.deinit();

    const root = switch (parsed.value) {
        .object => |value| value,
        else => return .{},
    };

    var state: State = .{};
    errdefer state.deinit(alloc);
    if (root.get("last_checked_at")) |value| {
        switch (value) {
            .integer => |integer| state.last_checked_at = @intCast(integer),
            else => {},
        }
    }
    if (root.get("last_seen_version")) |value| {
        switch (value) {
            .string => |text| state.last_seen_version = try alloc.dupe(u8, text),
            else => {},
        }
    }
    if (root.get("release_feed_url")) |value| {
        switch (value) {
            .string => |text| state.release_feed_url = try alloc.dupe(u8, text),
            else => {},
        }
    }
    if (root.get("release_url")) |value| {
        switch (value) {
            .string => |text| state.release_url = try alloc.dupe(u8, text),
            else => {},
        }
    }
    if (root.get("download_arch")) |arch| {
        if (arch == .string and std.mem.eql(u8, arch.string, windowsInstallerArch())) {
            inline for (.{ "installer", "portable" }) |kind| {
                if (root.get(kind ++ "_available")) |value| {
                    @field(state.downloads, kind) = value == .bool and value.bool;
                }
            }
        }
    }
    if (root.get("dismissed_version")) |value| {
        switch (value) {
            .string => |text| state.dismissed_version = try alloc.dupe(u8, text),
            else => {},
        }
    }
    if (root.get("staged_version")) |value| {
        switch (value) {
            .string => |text| state.staged_version = try alloc.dupe(u8, text),
            else => {},
        }
    }
    if (root.get("staged_kind")) |value| {
        switch (value) {
            .string => |text| state.staged_kind = std.meta.stringToEnum(portable_apply.StagedKind, text),
            else => {},
        }
    }
    if (root.get("staged_installer_path")) |value| {
        switch (value) {
            .string => |text| state.staged_installer_path = try alloc.dupe(u8, text),
            else => {},
        }
    }
    if (root.get("staged_portable_path")) |value| {
        switch (value) {
            .string => |text| state.staged_portable_path = try alloc.dupe(u8, text),
            else => {},
        }
    }
    if (root.get("staged_payload_path")) |value| {
        switch (value) {
            .string => |text| state.staged_payload_path = try alloc.dupe(u8, text),
            else => {},
        }
    }
    if (root.get("staged_sha256")) |value| {
        switch (value) {
            .string => |text| state.staged_sha256 = try alloc.dupe(u8, text),
            else => {},
        }
    }
    if (root.get("staged_feed_url")) |value| {
        switch (value) {
            .string => |text| state.staged_feed_url = try alloc.dupe(u8, text),
            else => {},
        }
    }
    if (root.get("staged_at")) |value| {
        switch (value) {
            .integer => |integer| state.staged_at = @intCast(integer),
            else => {},
        }
    }
    if (root.get("apply_requested_at")) |value| {
        switch (value) {
            .integer => |integer| state.apply_requested_at = @intCast(integer),
            else => {},
        }
    }
    if (root.get("portable_apply_phase")) |value| {
        switch (value) {
            .string => |text| state.portable_apply_phase = std.meta.stringToEnum(portable_apply.Phase, text),
            else => {},
        }
    }
    if (root.get("portable_backup_path")) |value| {
        switch (value) {
            .string => |text| state.portable_backup_path = try alloc.dupe(u8, text),
            else => {},
        }
    }
    if (root.get("portable_confirmation_token")) |value| {
        switch (value) {
            .string => |text| state.portable_confirmation_token = try alloc.dupe(u8, text),
            else => {},
        }
    }
    return state;
}

pub fn saveState(path: []const u8, state: *const State) !void {
    if (std.fs.path.dirname(path)) |dir_path| {
        try makeDirPath(dir_path);
    }

    var temp_path_buf: [std.fs.max_path_bytes + ".tmp".len]u8 = undefined;
    const temp_path = try std.fmt.bufPrint(&temp_path_buf, "{s}.tmp", .{path});
    errdefer std.Io.Dir.deleteFileAbsolute(updateIo(), temp_path) catch {};

    {
        const file = try std.Io.Dir.createFileAbsolute(updateIo(), temp_path, .{ .truncate = true });
        defer file.close(updateIo());

        var buf: [1024]u8 = undefined;
        var file_writer = file.writer(updateIo(), &buf);
        const writer = &file_writer.interface;

        try writer.writeAll("{\"last_checked_at\":");
        try writer.print("{d}", .{state.last_checked_at});
        try writer.writeAll(",\"last_seen_version\":");
        try writeOptionalJsonString(writer, state.last_seen_version);
        try writer.writeAll(",\"release_feed_url\":");
        try writeOptionalJsonString(writer, state.release_feed_url);
        try writer.writeAll(",\"release_url\":");
        try writeOptionalJsonString(writer, state.release_url);
        try writer.print(",\"download_arch\":\"{s}\",\"installer_available\":{},\"portable_available\":{}", .{
            windowsInstallerArch(), state.downloads.installer, state.downloads.portable,
        });
        try writer.writeAll(",\"dismissed_version\":");
        try writeOptionalJsonString(writer, state.dismissed_version);
        try writer.writeAll(",\"staged_version\":");
        try writeOptionalJsonString(writer, state.staged_version);
        try writer.writeAll(",\"staged_kind\":");
        try writeOptionalEnum(writer, state.staged_kind);
        try writer.writeAll(",\"staged_installer_path\":");
        try writeOptionalJsonString(writer, state.staged_installer_path);
        try writer.writeAll(",\"staged_portable_path\":");
        try writeOptionalJsonString(writer, state.staged_portable_path);
        try writer.writeAll(",\"staged_payload_path\":");
        try writeOptionalJsonString(writer, state.staged_payload_path);
        try writer.writeAll(",\"staged_sha256\":");
        try writeOptionalJsonString(writer, state.staged_sha256);
        try writer.writeAll(",\"staged_feed_url\":");
        try writeOptionalJsonString(writer, state.staged_feed_url);
        try writer.writeAll(",\"staged_at\":");
        try writer.print("{d}", .{state.staged_at});
        try writer.writeAll(",\"apply_requested_at\":");
        try writer.print("{d}", .{state.apply_requested_at});
        try writer.writeAll(",\"portable_apply_phase\":");
        try writeOptionalEnum(writer, state.portable_apply_phase);
        try writer.writeAll(",\"portable_backup_path\":");
        try writeOptionalJsonString(writer, state.portable_backup_path);
        try writer.writeAll(",\"portable_confirmation_token\":");
        try writeOptionalJsonString(writer, state.portable_confirmation_token);
        try writer.writeAll("}");
        try writer.flush();
        if (try file.length(updateIo()) > max_state_bytes) return error.FileTooBig;
        try file.sync(updateIo());
    }
    // Dir.rename selects Windows' POSIX rename semantics at our 1809 floor
    // (0.17's `std.Io.Threaded` tries `FileRenameInformationEx` with
    // POSIX_SEMANTICS first).
    try std.Io.Dir.cwd().rename(temp_path, std.Io.Dir.cwd(), path, updateIo());
}

pub fn recordDismissal(
    alloc: Allocator,
    path: []const u8,
    version_text: []const u8,
    release_feed_url: []const u8,
) !void {
    const state_lock = try openStateLock(path);
    defer state_lock.close(updateIo());
    var state = try loadState(alloc, path);
    defer state.deinit(alloc);
    // Another instance can replace the offer while this banner is open.
    if (!optionalStringEqual(state.release_feed_url, release_feed_url) or
        !optionalStringEqual(state.last_seen_version, version_text)) return;
    replaceOptionalOwned(alloc, &state.dismissed_version, try alloc.dupe(u8, version_text));
    try saveState(path, &state);
}

pub fn clearDismissal(alloc: Allocator, path: []const u8) !void {
    const state_lock = try openStateLock(path);
    defer state_lock.close(updateIo());
    var state = try loadState(alloc, path);
    defer state.deinit(alloc);
    if (state.dismissed_version) |value| {
        alloc.free(value);
        state.dismissed_version = null;
        try saveState(path, &state);
    }
}

pub fn checkLatestStableRelease(
    alloc: Allocator,
    state_path: []const u8,
    options: CheckOptions,
) !CheckOutcome {
    return checkLatestStableReleaseWithFetch(alloc, state_path, options, fetchLatestStableRelease);
}

fn checkLatestStableReleaseWithFetch(
    alloc: Allocator,
    state_path: []const u8,
    options: CheckOptions,
    comptime fetch: anytype,
) !CheckOutcome {
    const feed: Feed = .{ .url = options.release_feed_url, .cancelled = options.cancelled };
    try feed.checkCancelled();
    if (!isValidFeedUrl(feed.url)) return error.InvalidUpdateUrl;
    var state = try loadState(alloc, state_path);
    defer state.deinit(alloc);
    const now = if (options.now > 0) options.now else std.Io.Timestamp.now(updateIo(), .real).toSeconds();

    // Invalidate the old offer before checking the cache. Recovery can
    // outlive an offer, so reuse and apply check the staged feed separately.
    const feed_state_invalidated = invalidated: {
        if (state.releaseFeedMatches(feed.url)) break :invalidated false;
        const lock = try openStateLock(state_path);
        defer lock.close(updateIo());
        const current = try loadState(alloc, state_path);
        state.deinit(alloc);
        state = current;
        try feed.checkCancelled();
        break :invalidated try invalidateForeignFeedState(alloc, state_path, &state, feed.url);
    };

    if (!options.force and !shouldCheckNetwork(&state, options.release_feed_url, now)) {
        if (try cachedAvailableRelease(alloc, &state, options.current_version, options.respect_dismissal)) |release| {
            return .{ .result = .{ .update_available = release }, .feed_state_invalidated = feed_state_invalidated };
        }
        return .{ .result = .throttled, .feed_state_invalidated = feed_state_invalidated };
    }

    var release = try fetch(alloc, feed);
    errdefer release.deinit(alloc);

    {
        const state_lock = try openStateLock(state_path);
        defer state_lock.close(updateIo());
        var fresh = try loadState(alloc, state_path);
        errdefer fresh.deinit(alloc);
        try feed.checkCancelled();
        if (!optionalStringEqual(state.release_feed_url, fresh.release_feed_url) and
            !optionalStringEqual(fresh.release_feed_url, feed.url)) return error.UpdateStateChangedDuringCheck;
        fresh.last_checked_at = now;
        replaceOptionalOwned(alloc, &fresh.last_seen_version, try alloc.dupe(u8, release.version_text));
        replaceOptionalOwned(alloc, &fresh.release_feed_url, try alloc.dupe(u8, options.release_feed_url));
        replaceOptionalOwned(alloc, &fresh.release_url, try alloc.dupe(u8, release.release_url));
        fresh.downloads = .{
            .installer = release.offersDownload(.installer),
            .portable = release.offersDownload(.portable),
        };
        try saveState(state_path, &fresh);
        state.deinit(alloc);
        state = fresh;
    }

    const latest_version = try parseVersionText(release.version_text);
    if (options.current_version.order(latest_version) != .lt) {
        release.deinit(alloc);
        return .{ .result = .up_to_date, .feed_state_invalidated = feed_state_invalidated };
    }

    if (options.respect_dismissal) {
        if (state.dismissed_version) |dismissed| {
            if (std.mem.eql(u8, dismissed, release.version_text)) {
                release.deinit(alloc);
                return .{ .result = .up_to_date, .feed_state_invalidated = feed_state_invalidated };
            }
        }
    }

    return .{ .result = .{ .update_available = release }, .feed_state_invalidated = feed_state_invalidated };
}

/// Drop state that belongs to a feed other than `release_feed_url` and
/// persist the result. Returns true when an offer or install was discarded.
fn invalidateForeignFeedState(
    alloc: Allocator,
    state_path: []const u8,
    state: *State,
    release_feed_url: []const u8,
) !bool {
    if (state.releaseFeedMatches(release_feed_url)) return false;

    if (state.portable_apply_phase != null) return error.PortableUpdateTransactionActive;
    // The work lock protects Setup until its launch is recorded. After
    // that only startup recovery may consume the record. Never wait
    // while holding the state lock. If the staging path is unusable,
    // leave the stage untouched and refresh only the release metadata.
    const foreign_stage = !std.mem.eql(u8, state.stagedFeedUrl(), release_feed_url);
    var staging_lock = if (foreign_stage and state.staged_kind != null and !state.installerApplyPending())
        tryLockStaging(alloc, state_path) catch |err| switch (err) {
            error.UpdateStagingBusy, error.OutOfMemory, error.Canceled => return err,
            else => null,
        }
    else
        null;
    defer if (staging_lock) |*lock| lock.close();

    // A state file is not authority to delete a path. Staging prunes old
    // versions under the locked updates directory on the next download.
    var dirty = state.downloads.installer or state.downloads.portable;
    state.downloads = .{};
    if (foreign_stage and (state.staged_kind == null or staging_lock != null) and state.clearStagedInstall(alloc)) dirty = true;
    if (state.dismissed_version) |value| {
        alloc.free(value);
        state.dismissed_version = null;
        dirty = true;
    }
    if (state.last_seen_version) |value| {
        alloc.free(value);
        state.last_seen_version = null;
        dirty = true;
    }
    if (state.release_url) |value| {
        alloc.free(value);
        state.release_url = null;
        dirty = true;
    }
    if (dirty) try saveState(state_path, state);
    return dirty;
}

pub fn stageWindowsInstall(
    alloc: Allocator,
    state_path: []const u8,
    feed: Feed,
    release: *const Release,
    kind: portable_apply.StagedKind,
) !StagedWindowsInstall {
    return stageWindowsInstallReusing(
        alloc,
        state_path,
        feed,
        release,
        kind,
        verifyStagedWindowsInstall,
        downloadUrlToFile,
    );
}

/// A version that is already staged and still verifies is the answer, and
/// nothing is downloaded. That has to come before anything that needs the
/// release's asset list: the throttle cache keeps a release's version and URL
/// but not its assets, so a cached `release` has no `windows_install`, and a
/// restart inside the throttle window used to find nothing to stage, while a
/// forced check staged the same ~30 MB again.
///
/// A cached release with nothing to reuse still cannot be staged
/// (`WindowsInstallNotEligible`): fetching its assets here would make a stage
/// that keeps failing (a signature the pin rejects, a bad checksum) cost a
/// download at every launch and timer tick instead of one per throttle window.
fn stageWindowsInstallReusing(
    alloc: Allocator,
    state_path: []const u8,
    feed: Feed,
    release: *const Release,
    kind: portable_apply.StagedKind,
    comptime verify: anytype,
    comptime download: anytype,
) !StagedWindowsInstall {
    if (!std.fs.path.isAbsolute(state_path)) return error.InvalidStatePath;

    try feed.checkCancelled();
    if (try reuseStagedWindowsInstall(alloc, state_path, feed.url, release.version_text, kind, verify)) |staged| {
        return staged;
    }
    return stageWindowsInstallWithDownloader(alloc, state_path, feed, release, kind, download);
}

/// Only consult disk in check mode. A cache miss never authorizes a download.
pub fn verifiedExistingInstall(
    alloc: Allocator,
    state_path: []const u8,
    feed: Feed,
    version_text: []const u8,
    kind: portable_apply.StagedKind,
) !?StagedWindowsInstall {
    try feed.checkCancelled();
    return reuseStagedWindowsInstall(alloc, state_path, feed.url, version_text, kind, verifyStagedWindowsInstall);
}

/// The staged install for `version_text`, if one is recorded for this feed
/// and kind and `verify` still accepts it (hash, signature, portable manifest
/// and the kind and feed checks live in `verifyStagedWindowsInstall`); null
/// when staging has to start over. State is only read until a candidate is
/// found, so a release with nothing staged leaves no files behind.
fn reuseStagedWindowsInstall(
    alloc: Allocator,
    state_path: []const u8,
    release_feed_url: []const u8,
    version_text: []const u8,
    kind: portable_apply.StagedKind,
    comptime verify: anytype,
) !?StagedWindowsInstall {
    {
        var peek = try loadState(alloc, state_path);
        defer peek.deinit(alloc);
        if (!stagedInstallMatches(&peek, release_feed_url, version_text, kind)) return null;
    }

    // Staging holds this lock for its whole run, so what is read below cannot
    // be replaced by another process half way through.
    var staging_lock = try tryLockStaging(alloc, state_path);
    defer staging_lock.close();
    var baseline = try loadState(alloc, state_path);
    defer baseline.deinit(alloc);
    try baseline.requireIdleStage();
    if (!stagedInstallMatches(&baseline, release_feed_url, version_text, kind)) return null;

    return verify(alloc, state_path, release_feed_url, kind) catch |err| {
        log.warn("staged update for {s} no longer verifies, staging it again err={}", .{ version_text, err });
        return null;
    };
}

fn stagedInstallMatches(
    state: *const State,
    release_feed_url: []const u8,
    version_text: []const u8,
    kind: portable_apply.StagedKind,
) bool {
    const staged_version = state.staged_version orelse return false;
    return std.mem.eql(u8, staged_version, version_text) and
        state.staged_kind == kind and
        std.mem.eql(u8, state.stagedFeedUrl(), release_feed_url);
}

fn stageWindowsInstallWithDownloader(
    alloc: Allocator,
    state_path: []const u8,
    feed: Feed,
    release: *const Release,
    kind: portable_apply.StagedKind,
    comptime download: anytype,
) !StagedWindowsInstall {
    try feed.checkCancelled();
    const candidate = release.windows_install orelse return error.WindowsInstallNotEligible;
    if (!std.fs.path.isAbsolute(state_path)) return error.InvalidStatePath;

    const asset_name, const asset_url = switch (kind) {
        .installer => .{
            candidate.installer_name,
            candidate.installer_url orelse return error.WindowsInstallNotEligible,
        },
        .portable => .{
            candidate.portable_name orelse return error.PortableInstallNotEligible,
            candidate.portable_url orelse return error.PortableInstallNotEligible,
        },
    };
    if (kind == .portable and
        (candidate.portable_manifest_name == null or candidate.portable_manifest_url == null))
    {
        return error.PortablePayloadManifestUnavailable;
    }

    var staging_lock = try tryLockStaging(alloc, state_path);
    defer staging_lock.close();
    var baseline = try loadState(alloc, state_path);
    defer baseline.deinit(alloc);
    try baseline.requireIdleStage();
    try pruneObsoleteStageDirectories(alloc, state_path, baseline.staged_version);

    const state_dir = std.fs.path.dirname(state_path) orelse return error.InvalidStatePath;
    const stage_dir = try std.fs.path.join(alloc, &.{ state_dir, "updates", release.version_text });
    defer alloc.free(stage_dir);
    try makeDirPath(stage_dir);
    var cleanup_stage_on_error = if (baseline.staged_version) |version|
        !windowsPathEqual(version, release.version_text)
    else
        true;
    errdefer if (cleanup_stage_on_error) {
        portable_apply.cleanupUpdatePath(stage_dir) catch |err| {
            log.warn("failed to clean up update stage err={}", .{err});
        };
    };
    var locked_stage_dir = try openLockedStageDirectory(stage_dir);
    defer locked_stage_dir.close(updateIo());
    if (!try lockedHandleMatchesPath(alloc, stage_dir, locked_stage_dir.handle)) {
        return error.InvalidUpdateStageRoot;
    }

    const artifact_path = try std.fs.path.join(alloc, &.{ stage_dir, asset_name });
    errdefer alloc.free(artifact_path);
    const checksums_path = try std.fs.path.join(alloc, &.{ stage_dir, windowsChecksumsAssetName() });
    defer alloc.free(checksums_path);
    const manifest_path = if (kind == .portable) manifest: {
        const manifest_name = candidate.portable_manifest_name.?;
        break :manifest try std.fs.path.join(alloc, &.{ stage_dir, manifest_name });
    } else null;
    defer if (manifest_path) |value| alloc.free(value);

    try download(alloc, feed, candidate.checksums_url, checksums_path);
    // Refuse a missing, duplicate or malformed digest before transferring
    // the much larger installer or portable payload.
    const checksums = blk: {
        const file = try std.Io.Dir.openFileAbsolute(updateIo(), checksums_path, .{ .allow_directory = false });
        defer file.close(updateIo());
        break :blk try update_util.readToEndAlloc(file, alloc, max_checksum_bytes);
    };
    defer alloc.free(checksums);
    const expected_digest = try parseExpectedSha256(checksums, asset_name);
    if (manifest_path) |path| {
        try download(alloc, feed, candidate.portable_manifest_url.?, path);
        try verifyPortablePayloadManifest(path);
    }
    try download(alloc, feed, asset_url, artifact_path);

    try feed.checkCancelled();
    const actual_digest = try sha256File(artifact_path);
    if (!std.mem.eql(u8, &expected_digest, &actual_digest)) return error.InstallerChecksumMismatch;

    const payload_path = switch (kind) {
        .installer => installer: {
            if (builtin.os.tag == .windows) {
                try verifyAuthenticodeSignature(artifact_path, null);
            } else {
                return error.AuthenticodeRequiresWindows;
            }
            try verifyStagedBinaryVersion(alloc, artifact_path, release.version_text);
            break :installer null;
        },
        .portable => try extractAndVerifyPortableZip(
            alloc,
            artifact_path,
            stage_dir,
            manifest_path.?,
            release.version_text,
            verifyPortablePayload,
        ),
    };
    errdefer if (payload_path) |value| alloc.free(value);

    const sha256_hex = try alloc.dupe(u8, &std.fmt.bytesToHex(actual_digest, .lower));
    errdefer alloc.free(sha256_hex);

    {
        const state_lock = try openStateLock(state_path);
        defer state_lock.close(updateIo());
        var fresh = try loadState(alloc, state_path);
        defer fresh.deinit(alloc);
        if (fresh.portable_apply_phase != null) return error.PortableUpdateTransactionActive;
        try feed.checkCancelled();
        if (!stagedTransactionEqual(&baseline, &fresh) or
            (fresh.release_feed_url != null and !optionalStringEqual(fresh.release_feed_url, feed.url)))
        {
            return error.UpdateStateChangedDuringStaging;
        }

        replaceOptionalOwned(alloc, &fresh.staged_version, try alloc.dupe(u8, release.version_text));
        fresh.staged_kind = kind;
        clearOptionalOwned(alloc, &fresh.staged_installer_path);
        clearOptionalOwned(alloc, &fresh.staged_portable_path);
        clearOptionalOwned(alloc, &fresh.staged_payload_path);
        switch (kind) {
            .installer => replaceOptionalOwned(alloc, &fresh.staged_installer_path, try alloc.dupe(u8, artifact_path)),
            .portable => {
                replaceOptionalOwned(alloc, &fresh.staged_portable_path, try alloc.dupe(u8, artifact_path));
                replaceOptionalOwned(alloc, &fresh.staged_payload_path, try alloc.dupe(u8, payload_path.?));
            },
        }
        replaceOptionalOwned(alloc, &fresh.staged_sha256, try alloc.dupe(u8, sha256_hex));
        replaceOptionalOwned(alloc, &fresh.staged_feed_url, try alloc.dupe(u8, feed.url));
        fresh.staged_at = std.Io.Timestamp.now(updateIo(), .real).toSeconds();
        fresh.apply_requested_at = 0;
        fresh.portable_apply_phase = null;
        clearOptionalOwned(alloc, &fresh.portable_backup_path);
        clearOptionalOwned(alloc, &fresh.portable_confirmation_token);
        try saveState(state_path, &fresh);
    }
    cleanup_stage_on_error = false;

    return .{
        .kind = kind,
        .version_text = try alloc.dupe(u8, release.version_text),
        .artifact_path = artifact_path,
        .payload_path = payload_path,
        .sha256_hex = sha256_hex,
    };
}

fn stagedTransactionEqual(a: *const State, b: *const State) bool {
    return optionalStringEqual(a.staged_version, b.staged_version) and
        a.staged_kind == b.staged_kind and
        optionalStringEqual(a.staged_installer_path, b.staged_installer_path) and
        optionalStringEqual(a.staged_portable_path, b.staged_portable_path) and
        optionalStringEqual(a.staged_payload_path, b.staged_payload_path) and
        optionalStringEqual(a.staged_sha256, b.staged_sha256) and
        optionalStringEqual(a.staged_feed_url, b.staged_feed_url) and
        a.staged_at == b.staged_at and
        a.apply_requested_at == b.apply_requested_at and
        a.portable_apply_phase == b.portable_apply_phase and
        optionalStringEqual(a.portable_backup_path, b.portable_backup_path) and
        optionalStringEqual(a.portable_confirmation_token, b.portable_confirmation_token);
}

fn optionalStringEqual(a: ?[]const u8, b: ?[]const u8) bool {
    if (a) |a_value| {
        const b_value = b orelse return false;
        return std.mem.eql(u8, a_value, b_value);
    }
    return b == null;
}

/// `release_feed_url` is the feed in effect right now. A staged installer
/// that came from a different feed is refused rather than applied: the user
/// re-pointed the updater, so nothing the old feed vouched for is still
/// authoritative.
pub fn verifyStagedWindowsInstall(
    alloc: Allocator,
    state_path: []const u8,
    release_feed_url: []const u8,
    expected_kind: portable_apply.StagedKind,
) !StagedWindowsInstall {
    var state = try loadState(alloc, state_path);
    defer state.deinit(alloc);

    if (!std.mem.eql(u8, state.stagedFeedUrl(), release_feed_url)) {
        return error.StagedInstallFeedMismatch;
    }

    const version_text = state.staged_version orelse return error.NoStagedWindowsInstall;
    _ = stableVersion(version_text) catch return error.InvalidStagedVersion;
    const kind = state.staged_kind orelse return error.StagedKindMismatch;
    if (kind != expected_kind) return error.StagedKindMismatch;
    // A second instance can still have an Install notice for this version.
    if (kind == .installer) try state.requireIdleStage();
    var portable_layout: ?PortableStageLayout = null;
    defer if (portable_layout) |*layout| layout.deinit(alloc);
    if (kind == .portable) {
        portable_layout = try portableStageLayout(alloc, state_path, &state);
    }
    const artifact_path = switch (kind) {
        .installer => state.staged_installer_path orelse return error.NoStagedWindowsInstall,
        .portable => portable_layout.?.artifact_path,
    };
    const sha256_hex = state.staged_sha256 orelse return error.NoStagedWindowsInstall;
    if (!std.fs.path.isAbsolute(artifact_path)) return error.InvalidStagedInstallerPath;
    if (kind == .installer) {
        const name = try windowsInstallerNameAlloc(alloc, version_text);
        defer alloc.free(name);
        const root = std.fs.path.dirname(state_path) orelse return error.InvalidStatePath;
        const expected = try std.fs.path.join(alloc, &.{ root, "updates", version_text, name });
        defer alloc.free(expected);
        if (!windowsPathEqual(artifact_path, expected)) return error.InvalidStagedInstallerPath;
    }

    const stage_dir = switch (kind) {
        .installer => std.fs.path.dirname(artifact_path) orelse return error.InvalidStagedInstallerPath,
        .portable => portable_layout.?.stage_dir,
    };
    var locked_stage_dir = try openLockedStageDirectory(stage_dir);
    errdefer locked_stage_dir.close(updateIo());
    if (!try lockedHandleMatchesPath(alloc, stage_dir, locked_stage_dir.handle)) {
        return error.InvalidStagedInstallerPath;
    }

    var locked_file = try openLockedInstaller(artifact_path);
    errdefer locked_file.close(updateIo());
    if (!try lockedHandleMatchesPath(alloc, artifact_path, locked_file.handle)) {
        return error.InvalidStagedInstallerPath;
    }

    const expected_digest = try parseSha256Hex(sha256_hex);
    const actual_digest = try sha256OpenFile(&locked_file);
    if (!std.mem.eql(u8, &expected_digest, &actual_digest)) return error.InstallerChecksumMismatch;

    const payload_path = switch (kind) {
        .installer => installer: {
            if (builtin.os.tag == .windows) {
                try verifyAuthenticodeSignature(artifact_path, locked_file.handle);
            } else {
                return error.AuthenticodeRequiresWindows;
            }
            try verifyStagedBinaryVersion(alloc, artifact_path, version_text);
            break :installer null;
        },
        .portable => try extractAndVerifyPortableZip(
            alloc,
            artifact_path,
            stage_dir,
            portable_layout.?.manifest_path,
            version_text,
            verifyPortablePayload,
        ),
    };
    errdefer if (payload_path) |value| alloc.free(value);

    const version = try alloc.dupe(u8, version_text);
    errdefer alloc.free(version);
    const artifact = try alloc.dupe(u8, artifact_path);
    errdefer alloc.free(artifact);
    return .{
        .kind = kind,
        .version_text = version,
        .artifact_path = artifact,
        .payload_path = payload_path,
        .sha256_hex = try alloc.dupe(u8, sha256_hex),
        .locked_stage_dir = locked_stage_dir,
        .locked_file = locked_file,
    };
}

pub fn recordStagedApplyRequested(alloc: Allocator, state_path: []const u8, now: i64) !void {
    const state_lock = try openStateLock(state_path);
    defer state_lock.close(updateIo());
    var state = try loadState(alloc, state_path);
    defer state.deinit(alloc);

    if (state.staged_kind != .installer or
        state.staged_version == null or
        state.staged_installer_path == null or
        state.staged_sha256 == null)
    {
        return error.NoStagedWindowsInstall;
    }

    state.apply_requested_at = if (now > 0) now else std.Io.Timestamp.now(updateIo(), .real).toSeconds();
    try saveState(state_path, &state);
}

/// Where Setup writes its log for the staged installer at `artifact_path`:
/// beside it, in `logs\apply.log`. The apply action creates the directory and
/// passes this path as `/LOG=`; the next start names it when the install did
/// not finish.
pub fn applyLogPathAlloc(alloc: Allocator, artifact_path: []const u8) ![]u8 {
    const stage_dir = std.fs.path.dirname(artifact_path) orelse return error.InvalidStagedInstallerPath;
    return std.fs.path.join(alloc, &.{ stage_dir, "logs", "apply.log" });
}

/// Whether a process is running from the file at `path`. Windows refuses
/// write access to an image that is mapped, so a Setup that is still running
/// shows up as a sharing violation on its own file, with no process id or
/// clock to record at launch (and none to go stale). A real permission
/// failure on a file in the user's own profile reads the same way, and only
/// delays the report to a later start.
///
/// The open is one attempt, `win32_sys.openFileOnce`, on the UI thread at
/// start: a sharing violation is `FileBusy` at once. Zig 0.17's `openFile`
/// retries one for about four seconds and then reports `FileBusy`, which
/// would stall a start while Setup runs. A file left pending delete is busy
/// too, and reads as in use, so the request waits for a later start, which
/// finds it gone; 0.15's `OpenFile` waited on it for as long as another
/// handle kept it, and std 0.17's open for about four seconds. A denying ACL
/// (`AccessDenied`) reads as in use on purpose, as above (re-check item 34).
fn installerImageInUse(path: []const u8) bool {
    const path_w = win32_prefixed_path.sliceToPrefixedFileW(path) catch |err| {
        return err == error.AccessDenied;
    };
    const handle = win32_sys.openFileOnce(path_w.span(), .{
        .access_mask = win32_types.SYNCHRONIZE | win32_types.GENERIC_READ | win32_types.GENERIC_WRITE,
        .creation = win32_types.FILE_OPEN,
    }) catch |err| {
        return err == error.AccessDenied or err == error.FileBusy;
    };
    std.os.windows.CloseHandle(handle);
    return false;
}

/// Whether an installer staged by the updater is running now, which is how
/// the in-app Install runs Setup. The stage directory is the user's, so this
/// sees an Install that any noctty process started. It asks for a running
/// process whose image is a `.exe` directly inside a version directory under
/// `updates`, and reads neither the state record nor the file: another
/// process may clear or replace that record while Setup runs (an update check
/// with another feed, a new release staged), and the file cannot tell. A
/// write open is refused alike for a running image, a read-only file and the
/// updater's own verification handle, which shares reads only and is held
/// across the hash and signature checks of any noctty's update check. A
/// staged installer the user started by hand counts, as does the portable
/// update helper (which also relaunches noctty). False when nothing can be
/// read.
pub fn stagedInstallerRunning(alloc: Allocator, state_path: []const u8) bool {
    if (builtin.os.tag != .windows) return false;
    const state_dir = std.fs.path.dirname(state_path) orelse return false;
    const updates_dir = std.fs.path.join(alloc, &.{ state_dir, "updates" }) catch return false;
    defer alloc.free(updates_dir);
    return processRunsFromStage(alloc, updates_dir);
}

/// Whether any process this user can query runs an image directly inside a
/// version directory of `updates_dir` (`isStagedImage`). It compares two
/// inputs: the stage's final path (`getFinalPathNameByHandle` with
/// FILE_NAME_OPENED, on the stage's handle) and the image path each process
/// reports (`QueryFullProcessImageNameW`). A Setup started by an 8.3 spelling
/// of the stage matches against that spelling (council P1, measured: a
/// normalized name expands the alias and missed). That a junction to the
/// stage matches too, both inputs naming it in one form, is inferred, not
/// measured (council Z5). It asks each
/// process for `PROCESS_QUERY_LIMITED_INFORMATION` only, which an elevated
/// process of the same user grants (not measured with an elevated Setup); a
/// process that refuses even that is skipped.
///
/// When the string compare misses (another spelling of the stage, such as
/// its 8.3 alias against the long one), an image with the stage's shape whose
/// reported path lies on the stage's own drive or `\\server\share\`
/// (`onStageRoot`) has its `updates` folder opened, for its attributes only,
/// and that folder's identity (volume serial and FILE_ID_INFO file ID)
/// compared with the stage's (`stagedImageByIdentity`; council T3, U2, U6).
/// The root check reads the path the process reports
/// (`QueryFullProcessImageNameW`). That this is the path after any link, so
/// that a process started through a local link to a share reports the share,
/// is inferred from the call naming the image's file object, not measured
/// (council V1, X2). The open then goes through that path again, so it still
/// follows a link put in place after the process started: a folder holding a
/// running image, swapped for a directory link to a share, is reached through
/// the link (inferred, not measured; council X2).
fn processRunsFromStage(alloc: Allocator, updates_dir: []const u8) bool {
    const windows = std.os.windows;
    var dir = std.Io.Dir.openDirAbsolute(updateIo(), updates_dir, .{}) catch return false;
    defer dir.close(updateIo());
    const final_buf = alloc.alloc(u16, windows.PATH_MAX_WIDE) catch return false;
    defer alloc.free(final_buf);
    const final = win32_sys.getFinalPathNameByHandle(dir.handle, final_buf) catch return false;
    const stage_identity = directoryIdentity(dir.handle);

    var pids: []u32 = alloc.alloc(u32, 1024) catch return false;
    defer alloc.free(pids);
    var count: usize = 0;
    while (true) {
        const size: u32 = @intCast(pids.len * @sizeOf(u32));
        var needed: u32 = 0;
        if (K32EnumProcesses(pids.ptr, size, &needed) == 0) return false;
        // A full buffer may have cut the list short.
        if (needed < size) {
            count = needed / @sizeOf(u32);
            break;
        }
        if (pids.len >= 1 << 20) return false;
        pids = alloc.realloc(pids, pids.len * 2) catch return false;
    }

    const image = alloc.alloc(u16, windows.PATH_MAX_WIDE) catch return false;
    defer alloc.free(image);
    for (pids[0..count]) |pid| {
        if (pid == 0) continue;
        const process = OpenProcess(process_query_limited_information, 0, pid) orelse continue;
        defer windows.CloseHandle(process);
        var len: u32 = @intCast(image.len);
        if (QueryFullProcessImageNameW(process, 0, image.ptr, &len) == 0) continue;
        if (len == 0 or len > image.len) continue;
        if (isStagedImage(final, image[0..len])) return true;
        if (stage_identity) |identity| {
            if (stagedImageByIdentity(alloc, final, image[0..len], identity)) return true;
        }
    }
    return false;
}

/// A directory's identity: its volume and its 128-bit file ID, which every
/// spelling of the folder shares (an 8.3 alias, another case, a junction).
const DirectoryIdentity = struct { volume: u64, file_id: [16]u8 };

/// fileapi.h `FILE_ID_INFO`, natural packing.
const FILE_ID_INFO = extern struct {
    VolumeSerialNumber: u64,
    FileId: [16]u8,
};
/// `FILE_INFO_BY_HANDLE_CLASS`'s `FileIdInfo`.
const file_id_info_class: c_int = 18;

extern "kernel32" fn GetFileInformationByHandleEx(
    file: std.os.windows.HANDLE,
    class: c_int,
    info: *anyopaque,
    size: u32,
) callconv(.winapi) win32_types.BOOL;

fn directoryIdentity(handle: std.os.windows.HANDLE) ?DirectoryIdentity {
    var info: FILE_ID_INFO = undefined;
    if (GetFileInformationByHandleEx(handle, file_id_info_class, &info, @sizeOf(FILE_ID_INFO)) == 0) return null;
    return identityFrom(info);
}

/// The identity `info` gives, or null when its file ID is all zero or all
/// 0xFF bytes: no ID a file system names one file by (council U6), so a file
/// system that gives either would make every staged-shape image on the
/// volume match the stage.
fn identityFrom(info: FILE_ID_INFO) ?DirectoryIdentity {
    const none: [16]u8 = @splat(0);
    const invalid: [16]u8 = @splat(0xff);
    if (std.mem.eql(u8, &info.FileId, &none) or std.mem.eql(u8, &info.FileId, &invalid)) return null;
    return .{ .volume = info.VolumeSerialNumber, .file_id = info.FileId };
}

test "the identity fallback's root check refuses an image's device form under the stage and accepts its plain form (council V1, X3)" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "updates");
    var dir = try tmp.dir.openDir(io, "updates", .{});
    defer dir.close(io);
    const final_buf = try alloc.alloc(u16, std.os.windows.PATH_MAX_WIDE);
    defer alloc.free(final_buf);
    const final = try win32_sys.getFinalPathNameByHandle(dir.handle, final_buf);
    const identity = directoryIdentity(dir.handle) orelse return error.SkipZigTest;
    const w = std.unicode.utf8ToUtf16LeStringLiteral;
    // The positive control: an image in a version folder of this stage
    // matches by identity (nothing needs to exist below `updates`).
    const image = try std.mem.concat(alloc, u16, &.{ final, w("\\1\\x.exe") });
    defer alloc.free(image);
    try std.testing.expect(stagedImageByIdentity(alloc, final, image, identity));
    // The same image as a device path: the root check refuses it before the
    // open, which would otherwise reach the same folder and match.
    const device = try std.mem.concat(alloc, u16, &.{ w("\\\\?\\"), final, w("\\1\\x.exe") });
    defer alloc.free(device);
    try std.testing.expect(!stagedImageByIdentity(alloc, final, device, identity));
}

test "a zero or all-0xFF file ID is no directory identity (council U6)" {
    var info: FILE_ID_INFO = .{ .VolumeSerialNumber = 7, .FileId = @splat(0) };
    try std.testing.expect(identityFrom(info) == null);
    info.FileId = @splat(0xff);
    try std.testing.expect(identityFrom(info) == null);
    info.FileId[3] = 0x12;
    const found = identityFrom(info) orelse return error.TestExpectedIdentity;
    try std.testing.expectEqual(@as(u64, 7), found.volume);
    try std.testing.expectEqual(@as(u8, 0x12), found.file_id[3]);
}

/// The fallback when the spellings miss (council T3): a Setup started by the
/// stage's long spelling while this instance opened it by its 8.3 alias, or
/// the reverse. `image` has `isStagedImage`'s shape, `<dir>\<version>\<name>.exe`,
/// and its `<dir>` is the stage itself by identity. Only an image whose
/// `<dir>` is named `updates`, as every stage is (`stagedInstallerRunning`),
/// and whose reported path lies on the stage's own root (`onStageRoot`), has
/// its `updates` folder opened, for its attributes only; the image itself is
/// never opened (council Z2). A link put in place after the process started
/// can still lead that open elsewhere (`processRunsFromStage`; inferred,
/// council X2).
fn stagedImageByIdentity(alloc: Allocator, stage_final: []const u16, image: []const u16, stage: DirectoryIdentity) bool {
    // For an image reported off the stage's root nothing is opened (council
    // U2): the open is synchronous, and this runs while noctty answers
    // WM_QUERYENDSESSION, so a folder on a slow or gone share would hold the
    // reply.
    if (!onStageRoot(stage_final, image)) return false;
    const sep: u16 = '\\';
    const name_start = (std.mem.lastIndexOfScalar(u16, image, sep) orelse return false) + 1;
    const name = image[name_start..];
    const exe = std.unicode.utf8ToUtf16LeStringLiteral(".exe");
    if (name.len <= exe.len or !win32_sys.eqlIgnoreCaseWtf16(name[name.len - exe.len ..], exe)) return false;
    const version_end = name_start - 1;
    const dir_end = std.mem.lastIndexOfScalar(u16, image[0..version_end], sep) orelse return false;
    if (dir_end + 1 == version_end) return false;
    const dir = image[0..dir_end];
    const dir_name_start = (std.mem.lastIndexOfScalar(u16, dir, sep) orelse return false) + 1;
    if (!win32_sys.eqlIgnoreCaseWtf16(dir[dir_name_start..], std.unicode.utf8ToUtf16LeStringLiteral("updates"))) return false;
    const dir_z = alloc.allocSentinel(u16, dir.len, 0) catch return false;
    defer alloc.free(dir_z);
    @memcpy(dir_z, dir);
    const handle = win32_sys.CreateFileW(
        dir_z.ptr,
        win32_types.FILE_READ_ATTRIBUTES,
        win32_types.FILE_SHARE_READ | win32_types.FILE_SHARE_WRITE | win32_types.FILE_SHARE_DELETE,
        null,
        win32_types.OPEN_EXISTING,
        win32_types.FILE_FLAG_BACKUP_SEMANTICS,
        null,
    );
    if (handle == std.os.windows.INVALID_HANDLE_VALUE) return false;
    defer std.os.windows.CloseHandle(handle);
    const found = directoryIdentity(handle) orelse return false;
    return found.volume == stage.volume and std.mem.eql(u8, &found.file_id, &stage.file_id);
}

/// Whether `image` lies on the same root as the stage's final path `stage`:
/// the same drive (`X:\`), or for a UNC stage the same `\\server\share\`,
/// compared without case. Anything else, a device path included, is not.
fn onStageRoot(stage: []const u16, image: []const u16) bool {
    const len = rootLen(stage) orelse return false;
    if (image.len <= len) return false;
    return (rootLen(image) orelse return false) == len and win32_sys.eqlIgnoreCaseWtf16(stage[0..len], image[0..len]);
}

/// The length of a final path's root with its separator: 3 for `X:\`, and
/// up to the separator after the share for `\\server\share\`; null for
/// any other form.
fn rootLen(path: []const u16) ?usize {
    const sep: u16 = '\\';
    if (path.len >= 3 and path[1] == ':' and path[2] == sep and std.ascii.isAlphabetic(std.math.cast(u8, path[0]) orelse return null))
        return 3;
    if (path.len < 2 or path[0] != sep or path[1] != sep) return null;
    const server_end = std.mem.indexOfScalarPos(u16, path, 2, sep) orelse return null;
    if (server_end == 2) return null;
    // `\\?\` and `\\.\` are device forms, not a server.
    if (server_end == 3 and (path[2] == '?' or path[2] == '.')) return null;
    const share_end = std.mem.indexOfScalarPos(u16, path, server_end + 1, sep) orelse return null;
    if (share_end == server_end + 1) return null;
    return share_end + 1;
}

test "the identity fallback looks only on the stage's own root (council U2)" {
    // Each literal below is converted at comptime.
    @setEvalBranchQuota(20_000);
    const w = std.unicode.utf8ToUtf16LeStringLiteral;
    // The same drive, any case.
    try std.testing.expect(onStageRoot(w("C:\\Users\\a\\updates"), w("c:\\Users\\A\\UPDATES\\1.2.3\\s.exe")));
    // Another drive.
    try std.testing.expect(!onStageRoot(w("C:\\Users\\a\\updates"), w("D:\\Users\\a\\updates\\1.2.3\\s.exe")));
    // A UNC image with a local stage is refused before any open.
    try std.testing.expect(!onStageRoot(w("C:\\Users\\a\\updates"), w("\\\\server\\share\\updates\\1.2.3\\tool.exe")));
    // A local image with a UNC stage.
    try std.testing.expect(!onStageRoot(w("\\\\server\\share\\a\\updates"), w("C:\\a\\updates\\1.2.3\\tool.exe")));
    // The same share, any case; another share or server.
    try std.testing.expect(onStageRoot(w("\\\\server\\share\\a\\updates"), w("\\\\SERVER\\Share\\a\\updates\\1\\t.exe")));
    try std.testing.expect(!onStageRoot(w("\\\\server\\share\\a\\updates"), w("\\\\server\\other\\a\\updates\\1\\t.exe")));
    try std.testing.expect(!onStageRoot(w("\\\\server\\share\\a\\updates"), w("\\\\elsewhere\\share\\a\\updates\\1\\t.exe")));
    // Device forms and a bare root are no root.
    try std.testing.expect(!onStageRoot(w("C:\\a\\updates"), w("\\\\?\\C:\\a\\updates\\1\\t.exe")));
    try std.testing.expect(!onStageRoot(w("\\\\.\\pipe\\x"), w("\\\\.\\pipe\\x\\1\\t.exe")));
    try std.testing.expect(!onStageRoot(w("C:\\a\\updates"), w("C:\\")));
}

test "FILE_ID_INFO layout" {
    try std.testing.expectEqual(@as(usize, 24), @sizeOf(FILE_ID_INFO));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(FILE_ID_INFO, "VolumeSerialNumber"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(FILE_ID_INFO, "FileId"));
}

/// Whether `image` is `<updates>\<version>\<name>.exe`, where staging puts
/// Setup, compared without case. A portable payload or backup, a level
/// deeper, is not.
fn isStagedImage(updates: []const u16, image: []const u16) bool {
    const sep: u16 = '\\';
    if (image.len <= updates.len + 1 or image[updates.len] != sep) return false;
    if (!win32_sys.eqlIgnoreCaseWtf16(image[0..updates.len], updates)) return false;
    const rest = image[updates.len + 1 ..];
    const split = std.mem.indexOfScalar(u16, rest, sep) orelse return false;
    if (split == 0) return false;
    const name = rest[split + 1 ..];
    if (std.mem.indexOfScalar(u16, name, sep) != null) return false;
    const exe = std.unicode.utf8ToUtf16LeStringLiteral(".exe");
    if (name.len <= exe.len) return false;
    return win32_sys.eqlIgnoreCaseWtf16(name[name.len - exe.len ..], exe);
}

const process_query_limited_information: u32 = 0x1000;

extern "kernel32" fn K32EnumProcesses(
    process_ids: [*]u32,
    size: u32,
    needed: *u32,
) callconv(.winapi) i32;

extern "kernel32" fn QueryFullProcessImageNameW(
    process: std.os.windows.HANDLE,
    flags: u32,
    exe_name: [*]u16,
    size: *u32,
) callconv(.winapi) i32;

/// Called at start-up. Install quits the app right after launching Setup and
/// nothing watches Setup's result, so this is the first chance to find out
/// whether it worked: a recorded apply request while this build is still
/// older than the staged version means Setup did not replace it (a file lock,
/// an antivirus block, a failed run).
///
/// Returns the banner text for that case, and in every case clears the request
/// so it is said once. The staged installer stays, so Install is offered
/// again. While that Setup is still running the request is left alone: a
/// start during the install must not read the old build as a failure, and the
/// next start will. Portable applies keep their own recovery and are not
/// touched.
pub fn takeFailedInstallerApply(
    alloc: Allocator,
    state_path: []const u8,
    running_version: std.SemanticVersion,
) !?[]u8 {
    {
        var peek = try loadState(alloc, state_path);
        defer peek.deinit(alloc);
        if (peek.apply_requested_at == 0) return null;
    }

    const state_lock = try openStateLock(state_path);
    defer state_lock.close(updateIo());
    var state = try loadState(alloc, state_path);
    defer state.deinit(alloc);
    if (state.apply_requested_at == 0) return null;
    if (state.staged_kind != .installer or state.portable_apply_phase != null) return null;
    if (state.staged_installer_path) |path| {
        if (installerImageInUse(path)) return null;
    }

    state.apply_requested_at = 0;
    try saveState(state_path, &state);

    const staged_version = state.staged_version orelse return null;
    const staged = parseVersionText(staged_version) catch return null;
    if (running_version.order(staged) != .lt) return null;

    // Install is only recorded once the elevation prompt was accepted, so no
    // log means Setup started but could not open one, or was killed first.
    const log_path: ?[]u8 = if (state.staged_installer_path) |path| applyLogPathAlloc(alloc, path) catch null else null;
    defer if (log_path) |value| alloc.free(value);
    if (log_path) |path| {
        if (std.Io.Dir.cwd().access(updateIo(), path, .{})) |_| {
            return try std.fmt.allocPrint(
                alloc,
                "The update to noctty {s} did not finish installing. Setup's log: {s}",
                .{ staged_version, path },
            );
        } else |_| {}
    }
    return try std.fmt.allocPrint(
        alloc,
        "The update to noctty {s} did not finish installing, and Setup left no log.",
        .{staged_version},
    );
}

pub fn hasStagedWindowsInstall(
    alloc: Allocator,
    state_path: []const u8,
    expected_kind: portable_apply.StagedKind,
) bool {
    var state = loadState(alloc, state_path) catch return false;
    defer state.deinit(alloc);
    if (state.staged_kind != expected_kind or
        state.staged_version == null or
        state.staged_sha256 == null) return false;
    return switch (expected_kind) {
        .installer => state.staged_installer_path != null,
        .portable => portable: {
            if (state.staged_portable_path == null or state.staged_payload_path == null) break :portable false;
            var layout = portableStageLayout(alloc, state_path, &state) catch break :portable false;
            defer layout.deinit(alloc);
            const stat = std.Io.Dir.cwd().statFile(updateIo(), layout.manifest_path, .{}) catch break :portable false;
            break :portable stat.kind == .file;
        },
    };
}

const PortableStageLayout = struct {
    stage_dir: []u8,
    artifact_path: []u8,
    payload_path: []u8,
    manifest_path: []u8,
    backup_path: []u8,
    displaced_path: []u8,
    helper_path: []u8,
    launch_lock_path: []u8,

    fn deinit(self: *PortableStageLayout, alloc: Allocator) void {
        alloc.free(self.stage_dir);
        alloc.free(self.artifact_path);
        alloc.free(self.payload_path);
        alloc.free(self.manifest_path);
        alloc.free(self.backup_path);
        alloc.free(self.displaced_path);
        alloc.free(self.helper_path);
        alloc.free(self.launch_lock_path);
        self.* = undefined;
    }
};

fn portableStageLayout(
    alloc: Allocator,
    state_path: []const u8,
    state: *const State,
) !PortableStageLayout {
    if (!std.fs.path.isAbsolute(state_path)) return error.InvalidStatePath;
    const state_dir = std.fs.path.dirname(state_path) orelse return error.InvalidStatePath;
    const version_text = state.staged_version orelse return error.NoStagedPortableInstall;
    if (std.mem.indexOfScalar(u8, version_text, '/') != null or
        std.mem.indexOfScalar(u8, version_text, '\\') != null or
        std.mem.indexOfScalar(u8, version_text, ':') != null or
        !std.mem.eql(u8, std.fs.path.basename(version_text), version_text))
    {
        return error.InvalidStagedVersion;
    }
    _ = parseVersionText(version_text) catch return error.InvalidStagedVersion;

    const stage_dir = try std.fs.path.join(alloc, &.{ state_dir, "updates", version_text });
    errdefer alloc.free(stage_dir);
    const artifact_name = try std.fmt.allocPrint(
        alloc,
        "noctty-{s}-windows-{s}-portable.zip",
        .{ version_text, windowsInstallerArch() },
    );
    defer alloc.free(artifact_name);
    const artifact_path = try std.fs.path.join(alloc, &.{ stage_dir, artifact_name });
    errdefer alloc.free(artifact_path);
    const payload_path = try std.fs.path.join(alloc, &.{ stage_dir, "payload", "noctty" });
    errdefer alloc.free(payload_path);
    const manifest_name = try portableManifestNameAlloc(alloc, version_text);
    defer alloc.free(manifest_name);
    const manifest_path = try std.fs.path.join(alloc, &.{ stage_dir, manifest_name });
    errdefer alloc.free(manifest_path);
    const backup_path = try std.fs.path.join(alloc, &.{ stage_dir, "backup" });
    errdefer alloc.free(backup_path);
    const displaced_path = try std.fs.path.join(alloc, &.{ stage_dir, "displaced" });
    errdefer alloc.free(displaced_path);
    const helper_path = try std.fs.path.join(alloc, &.{ stage_dir, "portable-update-helper.exe" });
    errdefer alloc.free(helper_path);
    const launch_lock_path = try std.fs.path.join(alloc, &.{ stage_dir, "portable-update-launch.lock" });
    errdefer alloc.free(launch_lock_path);

    if (!windowsPathEqual(state.staged_portable_path orelse return error.NoStagedPortableInstall, artifact_path) or
        !windowsPathEqual(state.staged_payload_path orelse return error.NoStagedPortableInstall, payload_path) or
        (state.portable_backup_path != null and
            !windowsPathEqual(state.portable_backup_path.?, backup_path)))
    {
        return error.InvalidPortableUpdatePath;
    }

    return .{
        .stage_dir = stage_dir,
        .artifact_path = artifact_path,
        .payload_path = payload_path,
        .manifest_path = manifest_path,
        .backup_path = backup_path,
        .displaced_path = displaced_path,
        .helper_path = helper_path,
        .launch_lock_path = launch_lock_path,
    };
}

fn windowsPathEqual(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

fn validatePortableStageDirectory(alloc: Allocator, stage_dir: []const u8) !void {
    var locked = try openLockedStageDirectory(stage_dir);
    defer locked.close(updateIo());
    if (!try lockedHandleMatchesPath(alloc, stage_dir, locked.handle)) {
        return error.InvalidPortableUpdatePath;
    }
}

fn validatePortableInstallAndStateRoots(
    alloc: Allocator,
    state_path: []const u8,
    install_root: []const u8,
) !void {
    if (!std.fs.path.isAbsolute(state_path) or !std.fs.path.isAbsolute(install_root)) {
        return error.InvalidPortableUpdatePath;
    }
    const expected_state_path = try std.fs.path.join(alloc, &.{ install_root, "update-state.json" });
    defer alloc.free(expected_state_path);
    if (!windowsPathEqual(state_path, expected_state_path)) {
        return error.InvalidPortableUpdatePath;
    }
}

pub fn recordPortableApplyPending(alloc: Allocator, state_path: []const u8, feed_url: []const u8, verified: *const StagedWindowsInstall) !void {
    const state_lock = try openStateLock(state_path);
    defer state_lock.close(updateIo());
    var state = try loadState(alloc, state_path);
    defer state.deinit(alloc);
    if (state.staged_kind != .portable or
        state.staged_version == null or
        state.staged_portable_path == null or
        state.staged_payload_path == null or
        state.staged_sha256 == null)
    {
        return error.NoStagedPortableInstall;
    }
    if (state.portable_apply_phase != null) return error.InvalidPortableApplyTransition;
    if (!stagedInstallMatches(&state, feed_url, verified.version_text, .portable) or
        !optionalStringEqual(state.staged_sha256, verified.sha256_hex))
        return error.UpdateStateChangedDuringStaging;

    var layout = try portableStageLayout(alloc, state_path, &state);
    defer layout.deinit(alloc);
    try validatePortableStageDirectory(alloc, layout.stage_dir);
    try portable_apply.cleanupBackup(layout.backup_path);
    try portable_apply.cleanupUpdatePath(layout.displaced_path);
    var token_bytes: [16]u8 = undefined;
    updateIo().random(&token_bytes);
    const token = try alloc.dupe(u8, &std.fmt.bytesToHex(token_bytes, .lower));
    var token_owned = true;
    errdefer if (token_owned) alloc.free(token);

    replaceOptionalOwned(alloc, &state.portable_backup_path, try alloc.dupe(u8, layout.backup_path));
    replaceOptionalOwned(alloc, &state.portable_confirmation_token, token);
    token_owned = false;
    state.portable_apply_phase = .pending;
    state.apply_requested_at = std.Io.Timestamp.now(updateIo(), .real).toSeconds();
    try saveState(state_path, &state);
}

const portable_helper_arg = "--noctty-portable-update-helper";
const portable_confirmation_env = "NOCTTY_PORTABLE_UPDATE_CONFIRM";
const portable_failure_env = "NOCTTY_PORTABLE_UPDATE_FAILURE";
const portable_bypass_env = "NOCTTY_PORTABLE_UPDATE_BYPASS";

pub fn maybeRunPortableUpdateHelper(alloc: Allocator) !?u8 {
    var args_arena: std.heap.ArenaAllocator = .init(alloc);
    defer args_arena.deinit();
    const args = try update_util.processArgs().toSlice(args_arena.allocator());
    if (args.len < 2 or !std.mem.eql(u8, args[1], portable_helper_arg)) return null;
    if (args.len < 6) return 1;

    const parent_pid = std.fmt.parseInt(u32, args[5], 10) catch return 1;
    const mode = std.meta.stringToEnum(PortableHelperMode, args[4]) orelse return 1;
    const original_args = args[6..];
    var launch_lock = claimPortableHelperLaunchLock(alloc, args[2], args[3], mode) catch |err|
        return try recoverPendingPortableFailure(alloc, args[2], args[3], original_args, err);
    defer launch_lock.close(updateIo());
    waitForProcessExit(parent_pid, 30_000) catch |err|
        return try recoverPendingPortableFailure(alloc, args[2], args[3], original_args, err);
    return runPortableUpdateHelper(alloc, args[2], args[3], mode, original_args) catch |err|
        try recoverPendingPortableFailure(alloc, args[2], args[3], original_args, err);
}

pub fn preflightPortableUpdateStartup(
    alloc: Allocator,
    running_version: []const u8,
) !bool {
    if (builtin.os.tag != .windows) return false;
    if (update_util.processEnviron().getAlloc(alloc, portable_bypass_env)) |value| {
        alloc.free(value);
        _ = internal_os.unsetenv(portable_bypass_env);
        return false;
    } else |_| {}
    const portable_root = try internal_os.xdg.portableRoot(alloc) orelse return false;
    defer alloc.free(portable_root);
    const state_path = try defaultStatePath(alloc);
    defer alloc.free(state_path);
    return preflightPortableUpdateStartupIn(alloc, running_version, portable_root, state_path);
}

fn preflightPortableUpdateStartupIn(
    alloc: Allocator,
    running_version: []const u8,
    portable_root: []const u8,
    state_path: []const u8,
) !bool {
    var state = try loadState(alloc, state_path);
    defer state.deinit(alloc);
    const phase = state.portable_apply_phase orelse return false;
    const target_version = state.staged_version orelse {
        if (phase != .pending) return error.NoStagedPortableInstall;
        _ = abandonPendingPortableApply(alloc, state_path, portable_root) catch false;
        setPortableFailureEnvironment(alloc, error.NoStagedPortableInstall) catch {};
        return false;
    };
    if (state.staged_kind != .portable) {
        if (phase != .pending) return error.StagedKindMismatch;
        _ = abandonPendingPortableApply(alloc, state_path, portable_root) catch false;
        setPortableFailureEnvironment(alloc, error.StagedKindMismatch) catch {};
        return false;
    }
    // The recorded paths are absolute, so they stop matching when the portable
    // folder moves or its drive gets another letter.
    var layout = portableStageLayout(alloc, state_path, &state) catch |err| switch (phase) {
        .pending => {
            _ = abandonPendingPortableApply(alloc, state_path, portable_root) catch false;
            setPortableFailureEnvironment(alloc, err) catch {};
            return false;
        },
        // The update is complete; only its cleanup was left.
        .confirmed => {
            finalizePortableConfirmation(alloc, state_path) catch |cleanup_err| {
                log.warn("portable update confirmation cleanup deferred err={}", .{cleanup_err});
            };
            return false;
        },
        .swapped, .rollback => return err,
    };
    defer layout.deinit(alloc);

    const env_token = update_util.processEnviron().getAlloc(alloc, portable_confirmation_env) catch null;
    defer if (env_token) |value| alloc.free(value);
    const token_matches = if (state.portable_confirmation_token) |expected|
        if (env_token) |actual| std.mem.eql(u8, expected, actual) else false
    else
        false;
    const installed_payload_matches = matches: {
        if (phase != .swapped or !std.mem.eql(u8, running_version, target_version)) {
            break :matches false;
        }
        break :matches installedPortablePayloadMatches(
            alloc,
            portable_root,
            layout.manifest_path,
        );
    };
    const helper_active = active: {
        var probe = openPortableLaunchLock(layout.launch_lock_path, true) catch |err| switch (err) {
            error.FileNotFound => break :active false,
            else => return err,
        };
        if (probe) |*lock| {
            lock.close(updateIo());
            break :active false;
        }
        break :active true;
    };
    if (shouldDeferPortableStartupToHelper(
        phase,
        helper_active,
        token_matches,
        installed_payload_matches,
    )) {
        // The helper still owns the bounded failure window. Concurrent starts
        // must not clean or roll back its backup while it is watching.
        return true;
    }

    const decision = switch (phase) {
        .pending => try portable_apply.decide(.portable, phase, .next_launch),
        .swapped => try portable_apply.decide(.portable, phase, .{ .startup = .{
            .running_version = running_version,
            .target_version = target_version,
            .confirmation_token_matches = token_matches,
            .installed_payload_matches = installed_payload_matches,
        } }),
        .confirmed => try portable_apply.decide(.portable, phase, .next_launch),
        .rollback => try portable_apply.decide(.portable, phase, .next_launch),
    };
    return switch (decision) {
        .continue_for_confirmation => false,
        .swap => launchPortableHelper(alloc, state_path, portable_root, .swap) catch |err| {
            _ = abandonPendingPortableApply(alloc, state_path, portable_root) catch false;
            setPortableFailureEnvironment(alloc, err) catch {};
            return false;
        },
        .rollback => launchPortableHelper(alloc, state_path, portable_root, .rollback),
        .cleanup => cleanup: {
            finalizePortableConfirmation(alloc, state_path) catch |err| {
                log.warn("portable update confirmation cleanup deferred err={}", .{err});
            };
            break :cleanup false;
        },
        else => error.InvalidPortableApplyTransition,
    };
}

fn shouldDeferPortableStartupToHelper(
    phase: portable_apply.Phase,
    helper_active: bool,
    confirmation_token_matches: bool,
    installed_payload_matches: bool,
) bool {
    return helper_active and
        !(phase == .swapped and
            (confirmation_token_matches or installed_payload_matches));
}

pub fn takePortableUpdateFailure(alloc: Allocator) !?[]u8 {
    const failure = update_util.processEnviron().getAlloc(alloc, portable_failure_env) catch return null;
    defer alloc.free(failure);
    _ = internal_os.unsetenv(portable_failure_env);
    if (std.mem.eql(u8, failure, @errorName(error.PortableUpdateRecoveryUnavailable))) {
        const message = try alloc.dupe(
            u8,
            "Portable update recovery files are missing. Noctty abandoned automatic rollback and launched the installed build; reinstall or update manually if it does not work correctly.",
        );
        return message;
    }
    const message = try std.fmt.allocPrint(
        alloc,
        "The portable update could not be applied ({s}); the current noctty build is still running. Open the release page to update manually.",
        .{failure},
    );
    return message;
}

fn setPortableFailureEnvironment(alloc: Allocator, err: anyerror) !void {
    const value = try alloc.dupeSentinel(u8, @errorName(err), 0);
    defer alloc.free(value);
    if (internal_os.setenv(portable_failure_env, value) != 0) return error.EnvironmentUpdateFailed;
}

pub fn confirmPortableUpdateStartup(
    alloc: Allocator,
    running_version: []const u8,
) !void {
    if (builtin.os.tag != .windows) return;
    const portable_root = try internal_os.xdg.portableRoot(alloc) orelse return;
    defer alloc.free(portable_root);
    const state_path = try defaultStatePath(alloc);
    defer alloc.free(state_path);
    var baseline = try loadState(alloc, state_path);
    defer baseline.deinit(alloc);
    if (baseline.portable_apply_phase != .swapped) return;
    const target_version = baseline.staged_version orelse return error.NoStagedPortableInstall;
    var layout = try portableStageLayout(alloc, state_path, &baseline);
    defer layout.deinit(alloc);
    const installed_payload_matches = if (std.mem.eql(u8, running_version, target_version))
        installedPortablePayloadMatches(alloc, portable_root, layout.manifest_path)
    else
        false;
    const env_token = update_util.processEnviron().getAlloc(alloc, portable_confirmation_env) catch null;
    defer if (env_token) |value| alloc.free(value);
    const token_matches = if (baseline.portable_confirmation_token) |expected|
        if (env_token) |actual| std.mem.eql(u8, actual, expected) else false
    else
        false;
    const decision = try portable_apply.confirmationDecision(
        baseline.staged_kind,
        .swapped,
        running_version,
        target_version,
        token_matches,
        installed_payload_matches,
    );
    if (decision != .confirm) return error.PortableUpdateConfirmationFailed;

    const state_lock = try openStateLock(state_path);
    defer state_lock.close(updateIo());
    var fresh = try loadState(alloc, state_path);
    defer fresh.deinit(alloc);
    if (fresh.portable_apply_phase != .swapped) return;
    if (!stagedTransactionEqual(&baseline, &fresh)) {
        return error.PortableUpdateConfirmationFailed;
    }
    fresh.portable_apply_phase = .confirmed;
    try saveState(state_path, &fresh);
}

const PortableHelperMode = enum { swap, rollback };

fn launchPortableHelper(
    alloc: Allocator,
    state_path: []const u8,
    install_root: []const u8,
    mode: PortableHelperMode,
) !bool {
    if (try abandonUnrecoverablePortableApply(alloc, state_path, install_root)) {
        setPortableFailureEnvironment(alloc, error.PortableUpdateRecoveryUnavailable) catch {};
        return false;
    }
    var initial_state = try loadState(alloc, state_path);
    defer initial_state.deinit(alloc);
    var initial_layout = try portableStageLayout(alloc, state_path, &initial_state);
    defer initial_layout.deinit(alloc);
    try validatePortableInstallAndStateRoots(alloc, state_path, install_root);
    try validatePortableStageDirectory(alloc, initial_layout.stage_dir);

    var launch_lock = (try openPortableLaunchLock(initial_layout.launch_lock_path, true)) orelse
        return true;
    defer launch_lock.close(updateIo());

    // Re-read only after winning the lock. Another launcher may have completed
    // the handoff between this process's preflight read and lock acquisition.
    const state_lock = try openStateLock(state_path);
    defer state_lock.close(updateIo());
    var state = try loadState(alloc, state_path);
    defer state.deinit(alloc);
    var layout = try portableStageLayout(alloc, state_path, &state);
    defer layout.deinit(alloc);
    const phase = state.portable_apply_phase orelse return false;
    switch (mode) {
        .swap => if (phase != .pending) return true,
        .rollback => if (phase != .swapped and phase != .confirmed and phase != .rollback) return true,
    }

    const self_path = try std.process.executablePathAlloc(updateIo(), alloc);
    defer alloc.free(self_path);
    try verifyAuthenticodeSignature(self_path, null);
    try std.Io.Dir.copyFileAbsolute(self_path, layout.helper_path, updateIo(), .{});
    try verifyAuthenticodeSignature(layout.helper_path, null);

    const parent_pid = try std.fmt.allocPrint(alloc, "{d}", .{std.os.windows.GetCurrentProcessId()});
    defer alloc.free(parent_pid);
    var args_arena: std.heap.ArenaAllocator = .init(alloc);
    defer args_arena.deinit();
    const original_process_args = try update_util.processArgs().toSlice(args_arena.allocator());
    var helper_args: std.ArrayList([]const u8) = .empty;
    defer helper_args.deinit(alloc);
    try helper_args.appendSlice(alloc, &.{
        layout.helper_path,
        portable_helper_arg,
        state_path,
        install_root,
        @tagName(mode),
        parent_pid,
    });
    try helper_args.appendSlice(alloc, original_process_args[1..]);
    const child = try internal_os.windows_ext.spawnChildHoldingInheritLock(updateIo(), .{
        .argv = helper_args.items,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .create_no_window = true,
    });
    var child_open = true;
    errdefer if (child_open) {
        win32_sys.terminateProcess(child.id.?, 1) catch {};
        std.os.windows.CloseHandle(child.thread_handle);
        std.os.windows.CloseHandle(child.id.?);
    };
    std.os.windows.CloseHandle(child.thread_handle);
    std.os.windows.CloseHandle(child.id.?);
    child_open = false;
    return true;
}

fn openPortableLaunchLock(path: []const u8, nonblocking: bool) !?std.Io.File {
    return std.Io.Dir.createFileAbsolute(updateIo(), path, .{
        .read = true,
        .truncate = false,
        .lock = .exclusive,
        .lock_nonblocking = nonblocking,
    }) catch |err| switch (err) {
        error.WouldBlock => null,
        else => return err,
    };
}

fn claimPortableHelperLaunchLock(
    alloc: Allocator,
    state_path: []const u8,
    install_root: []const u8,
    mode: PortableHelperMode,
) !std.Io.File {
    var initial_state = try loadState(alloc, state_path);
    defer initial_state.deinit(alloc);
    var initial_layout = try portableStageLayout(alloc, state_path, &initial_state);
    defer initial_layout.deinit(alloc);
    try validatePortableInstallAndStateRoots(alloc, state_path, install_root);
    try validatePortableStageDirectory(alloc, initial_layout.stage_dir);

    var launch_lock = (try openPortableLaunchLock(initial_layout.launch_lock_path, false)) orelse
        return error.PortableUpdateTransactionOwned;
    errdefer launch_lock.close(updateIo());

    const state_lock = try openStateLock(state_path);
    defer state_lock.close(updateIo());
    var state = try loadState(alloc, state_path);
    defer state.deinit(alloc);
    var layout = try portableStageLayout(alloc, state_path, &state);
    defer layout.deinit(alloc);
    const phase = state.portable_apply_phase orelse return error.InvalidPortableApplyTransition;
    switch (mode) {
        .swap => if (phase != .pending) return error.InvalidPortableApplyTransition,
        .rollback => if (phase != .swapped and phase != .confirmed and phase != .rollback)
            return error.InvalidPortableApplyTransition,
    }

    const self_path = try std.process.executablePathAlloc(updateIo(), alloc);
    defer alloc.free(self_path);
    if (!windowsPathEqual(self_path, layout.helper_path)) {
        return error.InvalidPortableUpdateHelperPath;
    }
    return launch_lock;
}

fn runPortableUpdateHelper(
    alloc: Allocator,
    state_path: []const u8,
    install_root: []const u8,
    mode: PortableHelperMode,
    original_args: []const []const u8,
) !u8 {
    var invocation_state = try loadState(alloc, state_path);
    defer invocation_state.deinit(alloc);
    var invocation_layout = try portableStageLayout(alloc, state_path, &invocation_state);
    defer invocation_layout.deinit(alloc);
    try validatePortableInstallAndStateRoots(alloc, state_path, install_root);
    try validatePortableStageDirectory(alloc, invocation_layout.stage_dir);
    const self_path = try std.process.executablePathAlloc(updateIo(), alloc);
    defer alloc.free(self_path);
    if (!windowsPathEqual(self_path, invocation_layout.helper_path)) {
        return error.InvalidPortableUpdateHelperPath;
    }
    return switch (mode) {
        .rollback => try rollbackPortableUpdateAndRelaunch(alloc, state_path, install_root, original_args),
        .swap => swap: {
            const state_lock = try openStateLock(state_path);
            var state_locked = true;
            defer if (state_locked) state_lock.close(updateIo());
            var state = try loadState(alloc, state_path);
            defer state.deinit(alloc);
            if (state.staged_kind != .portable or state.portable_apply_phase != .pending)
                return error.StagedKindMismatch;
            const backup_path = state.portable_backup_path orelse return error.NoStagedPortableInstall;
            const confirmation_token = state.portable_confirmation_token orelse return error.NoStagedPortableInstall;

            // The helper runs inside a transaction the app already decided
            // to start, so the feed check here is a self-comparison by
            // design: refusing mid-swap would strand a half-applied
            // install. The feed gate lives in `applyStagedUpdate`.
            var staged = try verifyStagedWindowsInstall(
                alloc,
                state_path,
                state.stagedFeedUrl(),
                .portable,
            );
            var staged_open = true;
            defer if (staged_open) staged.deinit(alloc);
            const payload_path = staged.payload_path orelse return error.IncompletePortablePayload;

            try portable_apply.prepareBackup(alloc, install_root, backup_path);
            state.portable_apply_phase = .swapped;
            try saveState(state_path, &state);
            state_lock.close(updateIo());
            state_locked = false;
            portable_apply.swapPayload(
                alloc,
                install_root,
                payload_path,
                backup_path,
                invocation_layout.displaced_path,
            ) catch |err| {
                markPortableRollback(alloc, state_path) catch {};
                _ = rollbackPortableUpdateAndRelaunch(alloc, state_path, install_root, original_args) catch {};
                return err;
            };
            staged.deinit(alloc);
            staged_open = false;

            var child = spawnInstalledNoctty(
                alloc,
                install_root,
                original_args,
                confirmation_token,
                null,
            ) catch |err| {
                try markPortableRollback(alloc, state_path);
                _ = try rollbackPortableUpdateAndRelaunch(alloc, state_path, install_root, original_args);
                return err;
            };
            win32_sys.waitForSingleObject(child.id.?, 15_000) catch |err| switch (err) {
                error.WaitTimeOut => {
                    std.os.windows.CloseHandle(child.thread_handle);
                    std.os.windows.CloseHandle(child.id.?);
                    var after = try loadState(alloc, state_path);
                    const confirmed = after.portable_apply_phase == .confirmed;
                    after.deinit(alloc);
                    if (confirmed) try finalizePortableConfirmation(alloc, state_path);
                    break :swap 0;
                },
                else => return err,
            };
            const term = try child.wait(updateIo());
            var after = try loadState(alloc, state_path);
            defer after.deinit(alloc);
            const failed = switch (term) {
                .exited => |code| code != 0,
                else => true,
            };
            if (failed and
                (after.portable_apply_phase == .swapped or after.portable_apply_phase == .confirmed))
            {
                try markPortableRollback(alloc, state_path);
                break :swap try rollbackPortableUpdateAndRelaunch(alloc, state_path, install_root, original_args);
            }
            if (!failed and after.portable_apply_phase == .confirmed) {
                try finalizePortableConfirmation(alloc, state_path);
                break :swap 0;
            }
            break :swap 0;
        },
    };
}

fn markPortableRollback(alloc: Allocator, state_path: []const u8) !void {
    const state_lock = try openStateLock(state_path);
    defer state_lock.close(updateIo());
    var state = try loadState(alloc, state_path);
    defer state.deinit(alloc);
    if (state.portable_apply_phase != .swapped and state.portable_apply_phase != .confirmed and
        state.portable_apply_phase != .rollback)
    {
        return error.InvalidPortableApplyTransition;
    }
    state.portable_apply_phase = .rollback;
    try saveState(state_path, &state);
}

fn abandonPendingPortableApply(
    alloc: Allocator,
    state_path: []const u8,
    install_root: []const u8,
) !bool {
    try validatePortableInstallAndStateRoots(alloc, state_path, install_root);
    const state_lock = try openStateLock(state_path);
    defer state_lock.close(updateIo());
    var state = try loadState(alloc, state_path);
    defer state.deinit(alloc);
    if (state.portable_apply_phase != .pending) return false;
    state.portable_apply_phase = null;
    state.apply_requested_at = 0;
    clearOptionalOwned(alloc, &state.portable_confirmation_token);
    try saveState(state_path, &state);
    return true;
}

fn abandonUnrecoverablePortableApply(
    alloc: Allocator,
    state_path: []const u8,
    install_root: []const u8,
) !bool {
    try validatePortableInstallAndStateRoots(alloc, state_path, install_root);
    const state_lock = try openStateLock(state_path);
    defer state_lock.close(updateIo());
    var state = try loadState(alloc, state_path);
    defer state.deinit(alloc);
    if (state.staged_kind != .portable) return false;
    const phase = state.portable_apply_phase orelse return false;
    if (phase != .swapped and phase != .rollback) return false;

    var layout = try portableStageLayout(alloc, state_path, &state);
    defer layout.deinit(alloc);
    portable_apply.validateBackup(alloc, layout.backup_path) catch |err| switch (err) {
        error.FileNotFound, error.IncompletePortableUpdateBackup => {
            clearStagedPortableState(alloc, &state);
            try saveState(state_path, &state);
            return true;
        },
        else => return err,
    };
    return false;
}

fn recoverPendingPortableFailure(
    alloc: Allocator,
    state_path: []const u8,
    install_root: []const u8,
    original_args: []const []const u8,
    err: anyerror,
) !u8 {
    const pending = abandonPendingPortableApply(alloc, state_path, install_root) catch pending: {
        var state = loadState(alloc, state_path) catch break :pending false;
        defer state.deinit(alloc);
        break :pending state.staged_kind == .portable and state.portable_apply_phase == .pending;
    };
    if (!pending) return 1;
    const child = try spawnInstalledNoctty(
        alloc,
        install_root,
        original_args,
        null,
        @errorName(err),
    );
    std.os.windows.CloseHandle(child.thread_handle);
    std.os.windows.CloseHandle(child.id.?);
    return 0;
}

fn rollbackPortableUpdateAndRelaunch(
    alloc: Allocator,
    state_path: []const u8,
    install_root: []const u8,
    original_args: []const []const u8,
) !u8 {
    var layout = layout: {
        const state_lock = try openStateLock(state_path);
        defer state_lock.close(updateIo());
        var state = try loadState(alloc, state_path);
        defer state.deinit(alloc);
        if (state.staged_kind != .portable) return error.StagedKindMismatch;
        const value = try portableStageLayout(alloc, state_path, &state);
        state.portable_apply_phase = .rollback;
        try saveState(state_path, &state);
        break :layout value;
    };
    defer layout.deinit(alloc);
    try validatePortableInstallAndStateRoots(alloc, state_path, install_root);
    try validatePortableStageDirectory(alloc, layout.stage_dir);

    try portable_apply.rollback(
        alloc,
        install_root,
        layout.backup_path,
        layout.displaced_path,
    );
    {
        const state_lock = try openStateLock(state_path);
        defer state_lock.close(updateIo());
        var state = try loadState(alloc, state_path);
        defer state.deinit(alloc);
        if (state.portable_apply_phase != .rollback) return error.InvalidPortableApplyTransition;
        state.portable_apply_phase = null;
        state.apply_requested_at = 0;
        clearOptionalOwned(alloc, &state.portable_confirmation_token);
        try saveState(state_path, &state);
    }
    cleanupPortableRecoveryPaths(layout.backup_path, layout.displaced_path);

    const child = try spawnInstalledNoctty(alloc, install_root, original_args, null, null);
    std.os.windows.CloseHandle(child.thread_handle);
    std.os.windows.CloseHandle(child.id.?);
    return 0;
}

fn spawnInstalledNoctty(
    alloc: Allocator,
    install_root: []const u8,
    original_args: []const []const u8,
    confirmation_token: ?[]const u8,
    failure_name: ?[]const u8,
) !std.process.Child {
    const exe_path = try std.fs.path.join(alloc, &.{ install_root, "noctty.exe" });
    defer alloc.free(exe_path);
    var env = try update_util.processEnviron().createMap(alloc);
    defer env.deinit();
    if (confirmation_token) |token| {
        try env.put(portable_confirmation_env, token);
    } else {
        _ = env.swapRemove(portable_confirmation_env);
    }
    if (failure_name) |failure| {
        try env.put(portable_failure_env, failure);
        try env.put(portable_bypass_env, "1");
    } else {
        _ = env.swapRemove(portable_failure_env);
        _ = env.swapRemove(portable_bypass_env);
    }
    const child_args = try buildInstalledNocttyArgv(alloc, exe_path, original_args);
    defer alloc.free(child_args);
    return internal_os.windows_ext.spawnChildHoldingInheritLock(updateIo(), .{
        .argv = child_args,
        .environ_map = &env,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
}

fn buildInstalledNocttyArgv(
    alloc: Allocator,
    exe_path: []const u8,
    original_args: []const []const u8,
) ![][]const u8 {
    const result = try alloc.alloc([]const u8, original_args.len + 1);
    result[0] = exe_path;
    @memcpy(result[1..], original_args);
    return result;
}

fn waitForProcessExit(pid: u32, timeout_ms: u32) !void {
    const handle = OpenProcess(win32_types.SYNCHRONIZE, 0, pid) orelse return;
    defer std.os.windows.CloseHandle(handle);
    return win32_sys.waitForSingleObject(handle, timeout_ms);
}

fn clearStagedPortableState(alloc: Allocator, state: *State) void {
    clearOptionalOwned(alloc, &state.staged_version);
    state.staged_kind = null;
    clearOptionalOwned(alloc, &state.staged_portable_path);
    clearOptionalOwned(alloc, &state.staged_payload_path);
    clearOptionalOwned(alloc, &state.staged_sha256);
    state.staged_at = 0;
    state.apply_requested_at = 0;
    state.portable_apply_phase = null;
    clearOptionalOwned(alloc, &state.portable_backup_path);
    clearOptionalOwned(alloc, &state.portable_confirmation_token);
}

fn finalizePortableConfirmation(alloc: Allocator, state_path: []const u8) !void {
    var cleanup_paths: ?struct { backup: []u8, displaced: []u8 } = null;
    defer if (cleanup_paths) |paths| {
        alloc.free(paths.backup);
        alloc.free(paths.displaced);
    };
    {
        const state_lock = try openStateLock(state_path);
        defer state_lock.close(updateIo());
        var state = try loadState(alloc, state_path);
        defer state.deinit(alloc);
        if (state.portable_apply_phase != .confirmed) return;
        if (portableStageLayout(alloc, state_path, &state)) |found| {
            var layout = found;
            defer layout.deinit(alloc);
            try validatePortableStageDirectory(alloc, layout.stage_dir);
            const backup = try alloc.dupe(u8, layout.backup_path);
            errdefer alloc.free(backup);
            const displaced = try alloc.dupe(u8, layout.displaced_path);
            cleanup_paths = .{ .backup = backup, .displaced = displaced };
        } else |err| switch (err) {
            // The portable folder moved after the update. The next download
            // deletes what the update left (`pruneObsoleteStageDirectories`).
            error.InvalidPortableUpdatePath => {},
            else => return err,
        }
        clearStagedPortableState(alloc, &state);
        try saveState(state_path, &state);
    }
    const paths = cleanup_paths orelse return;
    cleanupPortableRecoveryPaths(paths.backup, paths.displaced);
}

fn cleanupPortableRecoveryPaths(backup_path: []const u8, displaced_path: []const u8) void {
    portable_apply.cleanupBackup(backup_path) catch |err| {
        log.warn("portable update backup cleanup failed err={}", .{err});
    };
    portable_apply.cleanupUpdatePath(displaced_path) catch |err| {
        log.warn("portable update displaced cleanup failed err={}", .{err});
    };
}

extern "kernel32" fn OpenProcess(
    desired_access: u32,
    inherit_handle: i32,
    process_id: u32,
) callconv(.winapi) ?std.os.windows.HANDLE;

fn writeOptionalJsonString(writer: *std.Io.Writer, value: ?[]const u8) !void {
    if (value) |text| {
        try writer.writeByte('"');
        for (text) |c| {
            switch (c) {
                '\\', '"' => {
                    try writer.writeByte('\\');
                    try writer.writeByte(c);
                },
                '\n' => try writer.writeAll("\\n"),
                '\r' => try writer.writeAll("\\r"),
                '\t' => try writer.writeAll("\\t"),
                0x08 => try writer.writeAll("\\b"),
                0x0C => try writer.writeAll("\\f"),
                0x00...0x07, 0x0B, 0x0E...0x1F => try writer.print("\\u{x:0>4}", .{c}),
                else => try writer.writeByte(c),
            }
        }
        try writer.writeByte('"');
        return;
    }

    try writer.writeAll("null");
}

fn writeOptionalEnum(writer: *std.Io.Writer, value: anytype) !void {
    if (value) |tag| return writeOptionalJsonString(writer, @tagName(tag));
    return writeOptionalJsonString(writer, null);
}

fn replaceOptionalOwned(alloc: Allocator, slot: *?[]u8, value: []u8) void {
    if (slot.*) |old| alloc.free(old);
    slot.* = value;
}

fn resolveRedirectTarget(
    alloc: Allocator,
    base_url: []const u8,
    location: []const u8,
) ![]u8 {
    const base_uri = try validateHttpsUrl(base_url);
    const combined_len = std.math.add(
        usize,
        base_url.len,
        location.len,
    ) catch return error.OutOfMemory;
    const resolution_len = std.math.mul(
        usize,
        3,
        std.math.add(usize, combined_len, 1) catch return error.OutOfMemory,
    ) catch return error.OutOfMemory;
    const resolution_buf = try alloc.alloc(u8, resolution_len);
    defer alloc.free(resolution_buf);
    @memcpy(resolution_buf[0..location.len], location);
    var aux_buf = resolution_buf;
    const resolved = base_uri.resolveInPlace(location.len, &aux_buf) catch
        return error.InvalidUpdateUrl;

    const resolved_url = try std.fmt.allocPrint(
        alloc,
        "{f}",
        .{resolved.fmt(.all)},
    );
    errdefer alloc.free(resolved_url);
    _ = try validateHttpsUrl(resolved_url);
    return resolved_url;
}

/// Response body caps. `std.Io.Reader.streamRemaining` pumps until EOF with
/// no limit, so an oversized or hostile response would otherwise grow the
/// caller's buffer (metadata) or the staged file (download) without bound.
/// Every body read below is bounded by one of these.
const max_checksum_bytes = 1024 * 1024;
const max_metadata_response_bytes: u64 = 4 * 1024 * 1024;
const max_download_response_bytes: u64 = 512 * 1024 * 1024;
const max_redirect_body_bytes: u64 = 1024 * 1024;

fn clearOptionalOwned(alloc: Allocator, slot: *?[]u8) void {
    if (slot.*) |old| alloc.free(old);
    slot.* = null;
}

fn fetchHttps(
    alloc: Allocator,
    feed: Feed,
    context: []const u8,
    initial_url: []const u8,
    extra_headers: []const std.http.Header,
    response_writer: *std.Io.Writer,
    max_response_bytes: u64,
) !void {
    var current_url = try alloc.dupe(u8, initial_url);
    defer alloc.free(current_url);

    var redirect_count: u8 = 0;
    while (true) {
        try feed.checkCancelled();
        const uri = try feed.target(current_url);
        var response = try http_windows.Response.open(alloc, uri, extra_headers, feed.cancelled);
        defer response.deinit();

        if (response.status.class() == .redirect) {
            if (redirect_count >= 3) return error.TooManyHttpRedirects;
            const location = try response.header(alloc, http_windows.query_location) orelse return error.HttpRedirectLocationMissing;
            defer alloc.free(location);
            const next_url = try resolveRedirectTarget(alloc, current_url, location);
            errdefer alloc.free(next_url);
            try response.discardBody(alloc, max_redirect_body_bytes);
            alloc.free(current_url);
            current_url = next_url;
            redirect_count += 1;
            continue;
        }
        try requireOkHttpStatus(context, current_url, redirect_count, response.status);

        try response.streamBody(alloc, response_writer, max_response_bytes);
        return;
    }
}

fn downloadUrlToFile(alloc: Allocator, feed: Feed, url: []const u8, dest_path: []const u8) !void {
    if (!std.fs.path.isAbsolute(dest_path)) return error.InvalidDownloadPath;
    const dir_path = std.fs.path.dirname(dest_path) orelse return error.InvalidDownloadPath;
    const leaf = std.fs.path.basename(dest_path);
    if (leaf.len == 0) return error.InvalidDownloadPath;
    try makeDirPath(dir_path);

    // Every child below is created, replaced, and renamed relative to this
    // one handle. Holding the stage directory keeps that directory from
    // being renamed, but it does not protect a child resolved by absolute
    // pathname: between the delete and the create, a same-user process can
    // plant a hard link or reparse point at the leaf and the write lands
    // outside the stage tree. A handle-relative open cannot be redirected
    // above the directory whose identity we just confirmed.
    var dir = try std.Io.Dir.openDirAbsolute(updateIo(), dir_path, .{});
    defer dir.close(updateIo());
    if (!try lockedHandleMatchesPath(alloc, dir_path, dir.handle)) {
        return error.InvalidUpdateStageRoot;
    }

    const temp_leaf = try std.fmt.allocPrint(alloc, "{s}.part", .{leaf});
    defer alloc.free(temp_leaf);

    var committed = false;
    defer if (!committed) {
        dir.deleteFile(updateIo(), temp_leaf) catch {};
    };
    // `Dir.deleteFile` opens with FILE_OPEN_REPARSE_POINT, so a planted link
    // is unlinked rather than followed to its target.
    dir.deleteFile(updateIo(), temp_leaf) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };

    var file = try createStageChild(alloc, dir, dir_path, temp_leaf);
    var file_open = true;
    errdefer if (file_open) file.close(updateIo());

    var file_buf: [64 * 1024]u8 = undefined;
    var file_writer = file.writer(updateIo(), &file_buf);
    try fetchHttps(
        alloc,
        feed,
        "download",
        url,
        &.{
            .{ .name = "accept", .value = "application/octet-stream" },
        },
        &file_writer.interface,
        if (std.mem.endsWith(u8, leaf, ".txt")) max_checksum_bytes else if (std.mem.endsWith(u8, leaf, ".ps1")) max_portable_manifest_bytes else max_download_response_bytes,
    );
    try file_writer.interface.flush();
    file.close(updateIo());
    file_open = false;

    dir.deleteFile(updateIo(), leaf) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
    try dir.rename(temp_leaf, dir, leaf, updateIo());
    committed = true;
}

/// Create `leaf` inside `dir` so that the returned handle can only be the
/// child we named.
///
/// `.exclusive` maps to `FILE_CREATE`, so anything already sitting at the
/// leaf — including the hard link an unprivileged same-user process can
/// plant — is a collision rather than a write. `FILE_CREATE` still traverses
/// a reparse point at the leaf whose target does not exist yet, so the
/// handle is then checked: it must not be a reparse point, and its final
/// path must be exactly `<dir_path>\<leaf>`. Both checks read the handle we
/// hold, not the name, so nothing can be swapped underneath them afterwards.
///
/// Residual, stated plainly: if a same-user process wins the window between
/// the unlink and this create and plants a symlink to a path that does not
/// exist, `FILE_CREATE` creates that path as an empty file before the check
/// below rejects the handle. No response byte is ever written to it, and a
/// process running as this user could have created that file directly. What
/// this closes is the escape of downloaded content out of the stage tree.
/// The handle is not opened with `FILE_OPEN_REPARSE_POINT`, which would
/// refuse the link outright, because Zig's `OpenFile` drops
/// `FILE_SYNCHRONOUS_IO_NONALERT` in that mode and the resulting
/// asynchronous handle is not usable with `std.Io.File.write`.
fn createStageChild(
    alloc: Allocator,
    dir: std.Io.Dir,
    dir_path: []const u8,
    leaf: []const u8,
) !std.Io.File {
    // `.read` only for the access right: `GENERIC_WRITE` alone does not
    // carry FILE_READ_ATTRIBUTES, and the reparse-point check below queries
    // the handle's attributes.
    const file = try dir.createFile(updateIo(), leaf, .{ .exclusive = true, .read = true });
    errdefer file.close(updateIo());
    try requireStageChildHandle(alloc, dir_path, leaf, file.handle);
    return file;
}

fn requireStageChildHandle(
    alloc: Allocator,
    dir_path: []const u8,
    leaf: []const u8,
    handle: std.os.windows.HANDLE,
) !void {
    if (builtin.os.tag != .windows) return;
    if (try handleIsReparsePoint(handle)) return error.InvalidUpdateStagePath;
    const expected = try std.fs.path.join(alloc, &.{ dir_path, leaf });
    defer alloc.free(expected);
    if (!try lockedHandleMatchesPath(alloc, expected, handle)) {
        return error.InvalidUpdateStagePath;
    }
}

fn handleIsReparsePoint(handle: std.os.windows.HANDLE) !bool {
    const windows = std.os.windows;
    var io: windows.IO_STATUS_BLOCK = undefined;
    var info: win32_types.FILE_BASIC_INFORMATION = undefined;
    const rc = windows.ntdll.NtQueryInformationFile(
        handle,
        &io,
        &info,
        @sizeOf(win32_types.FILE_BASIC_INFORMATION),
        .Basic,
    );
    return switch (rc) {
        .SUCCESS => info.FileAttributes & win32_types.FILE_ATTRIBUTE_REPARSE_POINT != 0,
        else => error.InvalidUpdateStagePath,
    };
}

/// `context` says which request it was (`release metadata` for the feed,
/// `download` for an asset) and `redirects` how many redirects led to `url`.
fn requireOkHttpStatus(context: []const u8, url: []const u8, redirects: u8, status: std.http.Status) !void {
    if (status == .ok) return;

    var line: [512]u8 = undefined;
    log.warn("{s}", .{httpFailureLine(&line, context, url, redirects, status)});

    return switch (status) {
        .unauthorized => error.UpdateHttpUnauthorized,
        .forbidden => error.UpdateHttpForbidden,
        .not_found => error.UpdateHttpNotFound,
        .too_many_requests => error.UpdateHttpRateLimited,
        else => error.UnexpectedHttpStatus,
    };
}

/// The log line for a failed update request: which request, how many
/// redirects led to it, its status, and at most the host it went to. The
/// rest of the URL (userinfo, port, path, query, fragment) never reaches the
/// log: a redirect's target is chosen by the server and can carry a signed,
/// expiring download token in its query, and a configured feed URL can carry
/// credentials.
fn httpFailureLine(
    buf: []u8,
    context: []const u8,
    url: []const u8,
    redirects: u8,
    status: std.http.Status,
) []const u8 {
    return std.fmt.bufPrint(buf, "{s} HTTP request failed status={d} phrase={s} host={s} redirects={d}", .{
        context,
        @backingInt(status),
        status.phrase() orelse "unknown",
        logHost(url),
        redirects,
    }) catch "update HTTP request failed";
}

/// The host `url` names, for a log line, or `?` when it has none or holds a
/// byte other than a letter, digit, `.`, `-`, `:`, `[` or `]` (a
/// percent-encoded or otherwise odd host is not printed).
fn logHost(url: []const u8) []const u8 {
    const uri = std.Uri.parse(url) catch return "?";
    const component = uri.host orelse return "?";
    const host = switch (component) {
        .raw, .percent_encoded => |value| value,
    };
    if (host.len == 0 or host.len > 253) return "?";
    for (host) |c| {
        if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, ".-:[]", c) == null) return "?";
    }
    return host;
}

fn parseExpectedSha256(checksums: []const u8, installer_name: []const u8) ![Sha256.digest_length]u8 {
    var matched: ?[Sha256.digest_length]u8 = null;
    var lines = std.mem.splitScalar(u8, checksums, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;

        const checksum = checksumLine(line) orelse continue;
        if (!std.mem.eql(u8, checksum.filename, installer_name)) continue;
        if (matched != null) return error.InstallerChecksumDuplicate;
        matched = try parseSha256Hex(checksum.hex);
    }

    return matched orelse error.InstallerChecksumMissing;
}

const ChecksumLine = struct {
    hex: []const u8,
    filename: []const u8,
};

fn checksumLine(line: []const u8) ?ChecksumLine {
    const separator = std.mem.indexOfAny(u8, line, " \t") orelse return null;
    const hex = line[0..separator];
    const raw_filename = std.mem.trimStart(u8, line[separator..], " \t");
    if (raw_filename.len == 0) return null;
    const filename = if (raw_filename[0] == '*') raw_filename[1..] else raw_filename;
    if (filename.len == 0) return null;
    return .{ .hex = hex, .filename = filename };
}

const max_portable_zip_bytes: u64 = 128 * 1024 * 1024;
const max_portable_expanded_bytes: u64 = 256 * 1024 * 1024;
const max_portable_entry_bytes: u64 = 128 * 1024 * 1024;
const max_portable_entries: u64 = 4096;
const max_portable_name_bytes: usize = 4096;
const max_portable_compression_ratio: u64 = 200;
const max_portable_manifest_bytes: usize = 2 * 1024 * 1024;

fn extractAndVerifyPortableZip(
    alloc: Allocator,
    zip_path: []const u8,
    stage_dir: []const u8,
    manifest_path: []const u8,
    version_text: []const u8,
    comptime verify_payload: anytype,
) ![]u8 {
    if (builtin.os.tag != .windows) return error.AuthenticodeRequiresWindows;
    try validatePortableZipEntries(alloc, zip_path);

    const partial_root = try std.fs.path.join(alloc, &.{ stage_dir, "payload.partial" });
    defer alloc.free(partial_root);
    const extracted_root = try std.fs.path.join(alloc, &.{ stage_dir, "payload" });
    defer alloc.free(extracted_root);
    try portable_apply.cleanupUpdatePath(partial_root);
    errdefer portable_apply.cleanupUpdatePath(partial_root) catch {};
    try makeDirPath(partial_root);

    // `extractPortableZip` creates every entry relative to this handle, so
    // the archive cannot escape it. The handle itself is still resolved by
    // pathname, so confirm it is the directory we asked for before anything
    // is written through it: a junction planted at `payload.partial` between
    // the makePath and this open would otherwise redirect the whole payload.
    var destination = try std.Io.Dir.openDirAbsolute(updateIo(), partial_root, .{});
    var destination_open = true;
    defer if (destination_open) destination.close(updateIo());
    if (!try lockedHandleMatchesPath(alloc, partial_root, destination.handle)) {
        return error.InvalidPortableUpdatePath;
    }
    try extractPortableZip(alloc, destination, zip_path);
    destination.close(updateIo());
    destination_open = false;

    const partial_payload = try std.fs.path.join(alloc, &.{ partial_root, "noctty" });
    defer alloc.free(partial_payload);
    try verify_payload(alloc, partial_payload, manifest_path);
    const exe = try std.fs.path.join(alloc, &.{ partial_payload, "noctty.exe" });
    defer alloc.free(exe);
    try verifyStagedBinaryVersion(alloc, exe, version_text);

    // Keep the previous payload until the replacement passes every check.
    const payload_path = try std.fs.path.join(alloc, &.{ extracted_root, "noctty" });
    errdefer alloc.free(payload_path);
    try portable_apply.cleanupUpdatePath(extracted_root);
    try std.Io.Dir.renameAbsolute(partial_root, extracted_root, updateIo());
    return payload_path;
}

fn validatePortableZipEntries(alloc: Allocator, zip_path: []const u8) !void {
    var file = try std.Io.Dir.openFileAbsolute(updateIo(), zip_path, .{ .allow_directory = false });
    defer file.close(updateIo());
    if ((try file.stat(updateIo())).size > max_portable_zip_bytes) return error.PortableArchiveTooLarge;
    var reader_buffer: [64 * 1024]u8 = undefined;
    var reader = file.reader(updateIo(), &reader_buffer);
    var iterator = std.zip.Iterator.init(&reader) catch return error.InvalidPortableArchive;
    if (iterator.cd_record_count == 0) return error.InvalidPortableArchive;
    if (iterator.cd_record_count > max_portable_entries) return error.PortableArchiveTooLarge;

    var names: std.StringHashMapUnmanaged(void) = .empty;
    defer {
        var keys = names.keyIterator();
        while (keys.next()) |key| alloc.free(key.*);
        names.deinit(alloc);
    }
    var expanded_bytes: u64 = 0;
    while (iterator.next() catch return error.InvalidPortableArchive) |entry| {
        if (entry.filename_len == 0 or entry.filename_len > max_portable_name_bytes) {
            return error.UnsafePortableArchiveEntry;
        }
        var name_buffer: [max_portable_name_bytes]u8 = undefined;
        const name = name_buffer[0..entry.filename_len];
        reader.seekTo(entry.header_zip_offset + @sizeOf(std.zip.CentralDirectoryFileHeader)) catch
            return error.InvalidPortableArchive;
        reader.interface.readSliceAll(name) catch return error.InvalidPortableArchive;
        if (!portable_apply.isSafeZipEntryPath(name)) return error.UnsafePortableArchiveEntry;
        switch (entry.compression_method) {
            .store, .deflate => {},
            else => return error.UnsupportedPortableArchive,
        }
        if (entry.uncompressed_size > max_portable_entry_bytes) return error.PortableArchiveTooLarge;
        if (entry.uncompressed_size > 0) {
            if (entry.compressed_size == 0) return error.PortableArchiveTooLarge;
            const ratio_limit = std.math.mul(
                u64,
                entry.compressed_size,
                max_portable_compression_ratio,
            ) catch std.math.maxInt(u64);
            if (entry.uncompressed_size > ratio_limit) return error.PortableArchiveTooLarge;
        }
        expanded_bytes = std.math.add(u64, expanded_bytes, entry.uncompressed_size) catch
            return error.PortableArchiveTooLarge;
        if (expanded_bytes > max_portable_expanded_bytes) return error.PortableArchiveTooLarge;
        const key = try std.ascii.allocLowerString(alloc, name);
        const gop = try names.getOrPut(alloc, key);
        if (gop.found_existing) {
            alloc.free(key);
            return error.DuplicatePortableArchiveEntry;
        }
    }
}

/// Extract a ZIP that `validatePortableZipEntries` accepted into
/// `destination`, creating every entry relative to that handle.
///
/// This replaces `std.zip.extract`, which inflated with Zig 0.15.2's
/// std.compress.flate: a fixed-Huffman match that crossed the end of its
/// 64 KiB window reached `unreachable` there, a segfault in ReleaseFast
/// (#570, ziglang/zig#24963), and for any malformed deflate entry it
/// unwrapped the file reader's null error (`stream.err.?`). 0.17.1's std
/// fixes both; the replacement is kept by decision (build-release-ci.md, the
/// 2026-10-30 std flate entry: update traffic is decoded by WUFFS or not at
/// all), and for the checks std lacks. The checks below are
/// std's; the inflater is WUFFS. Unlike std, a file's decoded size and CRC-32
/// must match its central directory record, and a directory's recorded ones
/// must be 0 (its stored bytes are not decoded, as in std).
fn extractPortableZip(alloc: Allocator, destination: std.Io.Dir, zip_path: []const u8) !void {
    var zip_file = try std.Io.Dir.openFileAbsolute(updateIo(), zip_path, .{ .allow_directory = false });
    defer zip_file.close(updateIo());
    var reader_buffer: [64 * 1024]u8 = undefined;
    var zip_reader = zip_file.reader(updateIo(), &reader_buffer);
    // A local extra area (at most 64 KiB) first, then the output file's,
    // the CRC's and the entry data's buffers.
    const buffers = try alloc.alloc(u8, 96 * 1024);
    defer alloc.free(buffers);
    var iterator = std.zip.Iterator.init(&zip_reader) catch return error.InvalidPortableArchive;
    var diagnostics: std.zip.Diagnostics = .{ .allocator = alloc };
    defer diagnostics.deinit();
    var name_buffer: [max_portable_name_bytes]u8 = undefined;
    while (iterator.next() catch return error.InvalidPortableArchive) |entry| {
        const name = try extractPortableZipEntry(alloc, &zip_reader, entry, &name_buffer, destination, buffers);
        try diagnostics.nextFilename(name);
    }
    if (!std.mem.eql(u8, diagnostics.root_dir, "noctty")) return error.InvalidPortableArchiveRoot;
}

fn extractPortableZipEntry(
    alloc: Allocator,
    zip_reader: *std.Io.File.Reader,
    entry: std.zip.Iterator.Entry,
    name_buffer: *[max_portable_name_bytes]u8,
    destination: std.Io.Dir,
    buffers: []u8,
) ![]const u8 {
    if (entry.filename_len == 0 or entry.filename_len > max_portable_name_bytes) {
        return error.UnsafePortableArchiveEntry;
    }
    const name = name_buffer[0..entry.filename_len];
    try zip_reader.seekTo(entry.header_zip_offset + @sizeOf(std.zip.CentralDirectoryFileHeader));
    try zip_reader.interface.readSliceAll(name);
    // Validation read the same name; check it again where it is used. This
    // also covers std's backslash, absolute and `..` refusals.
    if (!portable_apply.isSafeZipEntryPath(name)) return error.UnsafePortableArchiveEntry;
    switch (entry.compression_method) {
        .store, .deflate => {},
        else => return error.UnsupportedPortableArchive,
    }

    // The local header has to agree with the central directory. A zip64
    // local header (sizes of 0xFFFFFFFF) is refused rather than parsed: no
    // entry may exceed max_portable_entry_bytes anyway.
    try zip_reader.seekTo(entry.file_offset);
    const local = try zip_reader.interface.takeStruct(std.zip.LocalFileHeader, .little);
    if (!std.mem.eql(u8, &local.signature, &std.zip.local_file_header_sig) or
        local.version_needed_to_extract != entry.version_needed_to_extract or
        local.last_modification_time != entry.last_modification_time or
        local.last_modification_date != entry.last_modification_date or
        @as(u16, @bitCast(local.flags)) != @as(u16, @bitCast(entry.flags)) or
        local.compression_method != entry.compression_method or
        (local.crc32 != 0 and local.crc32 != entry.crc32) or
        (local.compressed_size != 0 and local.compressed_size != entry.compressed_size) or
        (local.uncompressed_size != 0 and local.uncompressed_size != entry.uncompressed_size) or
        local.filename_len != entry.filename_len)
    {
        return error.InvalidPortableArchive;
    }
    // As in std, the whole declared local extra area must be in the file,
    // and each field must fit inside it; a tail too short for a field is
    // ignored. Field contents are not needed, since zip64 sizes are refused
    // above. The area is read rather than discarded: in Zig 0.15.2 a
    // positional File.Reader's discard returned 0 at the end of the file, and
    // discardAll then looped forever. 0.17.1's discard reports EndOfStream
    // there; the read is kept, since it is bounded by the buffer and reports
    // a cut-off area as EndOfStream itself (readSliceAll).
    const extra = buffers[0..local.extra_len];
    try zip_reader.seekTo(entry.file_offset + @sizeOf(std.zip.LocalFileHeader) + local.filename_len);
    try zip_reader.interface.readSliceAll(extra);
    var extra_offset: usize = 0;
    while (extra_offset + 4 <= extra.len) {
        extra_offset += 4 + std.mem.readInt(u16, extra[extra_offset + 2 ..][0..2], .little);
        if (extra_offset > extra.len) return error.InvalidPortableArchive;
    }

    if (name[name.len - 1] == '/') {
        if (entry.uncompressed_size != 0) return error.InvalidPortableArchive;
        // An empty entry's CRC-32 is 0.
        if (entry.crc32 != 0) return error.PortableArchiveChecksumMismatch;
        try destination.createDirPath(updateIo(), name[0 .. name.len - 1]);
        return name;
    }
    var parent = try destination.createDirPathOpen(updateIo(), std.fs.path.dirname(name).?, .{});
    defer parent.close(updateIo());
    const file = try parent.createFile(updateIo(), std.fs.path.basename(name), .{ .exclusive = true });
    defer file.close(updateIo());
    var file_writer = file.writer(updateIo(), buffers[0 .. 64 * 1024]);
    var crc = file_writer.interface.hashed(std.hash.Crc32.init(), buffers[64 * 1024 ..][0 .. 16 * 1024]);
    try zip_reader.seekTo(entry.file_offset + @sizeOf(std.zip.LocalFileHeader) + local.filename_len + local.extra_len);
    switch (entry.compression_method) {
        .store => {
            if (entry.compressed_size != entry.uncompressed_size) return error.InvalidPortableArchive;
            zip_reader.interface.streamExact64(&crc.writer, entry.uncompressed_size) catch |err| switch (err) {
                error.ReadFailed => return zip_reader.err orelse err,
                error.WriteFailed => return file_writer.err orelse err,
                error.EndOfStream => return error.InvalidPortableArchive,
            };
        },
        .deflate => {
            // Bounded by the entry's compressed size: unlike std, inflate
            // cannot read on into the next entry or the central directory.
            var data = zip_reader.interface.limited(.limited64(entry.compressed_size), buffers[80 * 1024 ..]);
            const len = wuffs.deflate.decompress(alloc, &data.interface, &crc.writer, entry.uncompressed_size) catch |err| switch (err) {
                error.ReadFailed => return zip_reader.err orelse err,
                error.WriteFailed => return file_writer.err orelse err,
                error.WuffsError, error.Overflow => return error.InvalidPortableArchive,
                error.OutOfMemory => return error.OutOfMemory,
            };
            if (len != entry.uncompressed_size) return error.InvalidPortableArchive;
        },
        else => unreachable, // Refused before the local header was read.
    }
    crc.writer.flush() catch return file_writer.err orelse error.WriteFailed;
    if (crc.hasher.final() != entry.crc32) return error.PortableArchiveChecksumMismatch;
    try file_writer.end();
    return name;
}

fn verifyPortablePayloadManifest(path: []const u8) !void {
    var locked = try openLockedInstaller(path);
    defer locked.close(updateIo());
    if (!try lockedHandleMatchesPath(std.heap.page_allocator, path, locked.handle)) {
        return error.InvalidPortablePayloadManifest;
    }
    try verifyAuthenticodeSignature(path, locked.handle);
}

fn verifiedPortablePayloadManifestAlloc(alloc: Allocator, path: []const u8) ![]u8 {
    var locked = try openLockedInstaller(path);
    defer locked.close(updateIo());
    if (!try lockedHandleMatchesPath(alloc, path, locked.handle)) {
        return error.InvalidPortablePayloadManifest;
    }
    try verifyAuthenticodeSignature(path, locked.handle);
    try update_util.seekFileTo(updateIo(), locked, 0);
    return update_util.readToEndAlloc(locked, alloc, max_portable_manifest_bytes);
}

fn verifyPortablePayload(
    alloc: Allocator,
    payload_root: []const u8,
    manifest_path: []const u8,
) !void {
    const manifest = try verifiedPortablePayloadManifestAlloc(alloc, manifest_path);
    defer alloc.free(manifest);
    try portable_apply.requirePayloadEntries(alloc, payload_root);
    try verifyPortablePayloadAgainstManifest(alloc, payload_root, manifest);
    try verifyPortablePayloadBinaries(alloc, payload_root);
}

fn verifyPortablePayloadAgainstManifest(
    alloc: Allocator,
    payload_root: []const u8,
    manifest: []const u8,
) !void {
    var payload_dir = try std.Io.Dir.openDirAbsolute(updateIo(), payload_root, .{ .iterate = true });
    defer payload_dir.close(updateIo());
    var walker = try payload_dir.walk(alloc);
    defer walker.deinit();
    var manifest_file_count: usize = 0;
    var manifest_lines = std.mem.splitScalar(u8, manifest, '\n');
    while (manifest_lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        const checksum = checksumLine(line) orelse continue;
        _ = parseSha256Hex(checksum.hex) catch continue;
        if (!portable_apply.isManagedRelativePath(checksum.filename)) {
            return error.InvalidPortablePayloadManifest;
        }
        manifest_file_count += 1;
    }

    var payload_file_count: usize = 0;
    while (try walker.next(updateIo())) |entry| {
        if (entry.kind == .directory) continue;
        if (entry.kind != .file) return error.InvalidPortablePayload;
        const relative = try portableRelativePathAlloc(alloc, entry.path);
        defer alloc.free(relative);
        if (!portable_apply.isManagedRelativePath(relative)) return error.InvalidPortablePayload;
        try verifyPortableManifestFile(alloc, payload_root, entry.path, relative, manifest);
        payload_file_count += 1;
    }
    if (payload_file_count != manifest_file_count) return error.PortablePayloadManifestFileSetMismatch;
}

fn verifyInstalledPortablePayloadAgainstManifest(
    alloc: Allocator,
    install_root: []const u8,
    manifest: []const u8,
) !void {
    var manifest_file_count: usize = 0;
    var manifest_lines = std.mem.splitScalar(u8, manifest, '\n');
    while (manifest_lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        const checksum = checksumLine(line) orelse continue;
        _ = parseSha256Hex(checksum.hex) catch continue;
        if (!portable_apply.isManagedRelativePath(checksum.filename)) {
            return error.InvalidPortablePayloadManifest;
        }
        manifest_file_count += 1;
    }

    var installed_file_count: usize = 0;
    for (portable_apply.managed_entries) |managed_entry| {
        const managed_path = try std.fs.path.join(alloc, &.{ install_root, managed_entry });
        defer alloc.free(managed_path);
        if (!std.mem.eql(u8, managed_entry, "share")) {
            // A retired file the target payload does not ship is not part of
            // its identity, whether or not a copy is still on disk.
            if (portable_apply.isRetiredEntry(managed_entry)) {
                _ = parseExpectedSha256(manifest, managed_entry) catch |err| switch (err) {
                    error.InstallerChecksumMissing => continue,
                    else => {},
                };
            }
            try verifyPortableManifestFile(
                alloc,
                install_root,
                managed_entry,
                managed_entry,
                manifest,
            );
            installed_file_count += 1;
            continue;
        }

        var managed_dir = try std.Io.Dir.openDirAbsolute(updateIo(), managed_path, .{ .iterate = true });
        defer managed_dir.close(updateIo());
        var walker = try managed_dir.walk(alloc);
        defer walker.deinit();
        while (try walker.next(updateIo())) |entry| {
            if (entry.kind == .directory) continue;
            if (entry.kind != .file) return error.InvalidPortablePayload;
            const native_relative = try std.fs.path.join(
                alloc,
                &.{ managed_entry, entry.path },
            );
            defer alloc.free(native_relative);
            const portable_relative = try portableRelativePathAlloc(alloc, native_relative);
            defer alloc.free(portable_relative);
            try verifyPortableManifestFile(
                alloc,
                install_root,
                native_relative,
                portable_relative,
                manifest,
            );
            installed_file_count += 1;
        }
    }
    if (installed_file_count != manifest_file_count) {
        return error.PortablePayloadManifestFileSetMismatch;
    }
}

fn verifyPortableManifestFile(
    alloc: Allocator,
    root: []const u8,
    native_relative: []const u8,
    portable_relative: []const u8,
    manifest: []const u8,
) !void {
    const path = try std.fs.path.join(alloc, &.{ root, native_relative });
    defer alloc.free(path);
    const expected = parseExpectedSha256(manifest, portable_relative) catch |err| switch (err) {
        error.InstallerChecksumMissing => return error.PortablePayloadManifestEntryMissing,
        error.InstallerChecksumDuplicate => return error.PortablePayloadManifestEntryDuplicate,
        else => return err,
    };
    const actual = try sha256File(path);
    if (!std.mem.eql(u8, &expected, &actual)) return error.PortablePayloadManifestMismatch;
}

fn installedPortablePayloadMatches(
    alloc: Allocator,
    install_root: []const u8,
    manifest_path: []const u8,
) bool {
    const manifest = verifiedPortablePayloadManifestAlloc(alloc, manifest_path) catch return false;
    defer alloc.free(manifest);
    verifyInstalledPortablePayloadAgainstManifest(alloc, install_root, manifest) catch return false;
    return true;
}

/// How a PE inside the portable payload earns trust.
const PortableBinaryTrust = union(enum) {
    /// Signed by noctty under one of the updater's publisher policies.
    pinned_publisher,
    /// Microsoft's bundled ConPTY pair, which noctty never re-signs and which
    /// therefore can never satisfy the publisher pin. Bound by the exact bytes
    /// scripts/conpty-redist.ps1 staged, plus a signature that has to chain to
    /// a trusted root on this machine.
    pinned_conpty: conpty_redist.Entry,
};

fn portableBinaryTrust(payload_relative_path: []const u8) PortableBinaryTrust {
    if (conpty_redist.find(payload_relative_path)) |entry| {
        return .{ .pinned_conpty = entry };
    }
    return .pinned_publisher;
}

fn verifyPortablePayloadBinaries(alloc: Allocator, payload_root: []const u8) !void {
    var payload_dir = try std.Io.Dir.openDirAbsolute(updateIo(), payload_root, .{ .iterate = true });
    defer payload_dir.close(updateIo());
    var walker = try payload_dir.walk(alloc);
    defer walker.deinit();
    var verified_binary_count: usize = 0;
    var verified_conpty_count: usize = 0;
    while (try walker.next(updateIo())) |entry| {
        if (entry.kind == .directory) continue;
        if (entry.kind != .file) return error.InvalidPortablePayload;
        const extension = std.fs.path.extension(entry.basename);
        if (!std.ascii.eqlIgnoreCase(extension, ".exe") and
            !std.ascii.eqlIgnoreCase(extension, ".com") and
            !std.ascii.eqlIgnoreCase(extension, ".dll")) continue;
        const path = try std.fs.path.join(alloc, &.{ payload_root, entry.path });
        defer alloc.free(path);
        const relative = try portableRelativePathAlloc(alloc, entry.path);
        defer alloc.free(relative);
        try verifyPortablePeMachine(path);
        switch (portableBinaryTrust(relative)) {
            .pinned_publisher => try verifyAuthenticodeSignature(path, null),
            .pinned_conpty => |pin| {
                try verifyPinnedConPtyBinary(path, &pin.sha256);
                verified_conpty_count += 1;
            },
        }
        verified_binary_count += 1;
    }
    if (verified_binary_count == 0) return error.IncompletePortablePayload;
    // Every pinned ConPTY file has to be present and verified, so dropping one
    // from the payload cannot silently produce a ConPTY-less install.
    if (verified_conpty_count != conpty_redist.entries.len) {
        return error.IncompletePortablePayload;
    }
}

fn verifyPinnedConPtyBinary(
    path: []const u8,
    expected_sha256: *const [Sha256.digest_length]u8,
) !void {
    try verifyPinnedConPtyHash(path, expected_sha256);
    // No publisher pin here: this is Microsoft's signature, not ours. The
    // signature still has to be valid against this machine's trust stores,
    // and unlike the publisher-pinned path an untrusted root is not accepted,
    // because there is no pin left to act as the trust anchor.
    try verifyAuthenticodeSignatureFor(path, null, .trusted_root);
}

fn verifyPinnedConPtyHash(
    path: []const u8,
    expected_sha256: *const [Sha256.digest_length]u8,
) !void {
    const actual = try sha256File(path);
    if (!std.mem.eql(u8, expected_sha256, &actual)) {
        return error.UntrustedConPtyRedistributable;
    }
}

fn verifyPortablePeMachine(path: []const u8) !void {
    const actual = try readPeMachine(path);
    if (actual != windows_asset_metadata.pe_machine) {
        return error.PortablePayloadArchitectureMismatch;
    }
}

fn readPeMachine(path: []const u8) !u16 {
    const file = try std.Io.Dir.openFileAbsolute(updateIo(), path, .{ .allow_directory = false });
    defer file.close(updateIo());

    var dos_signature: [2]u8 = undefined;
    if (try file.readPositionalAll(updateIo(), &dos_signature, 0) != dos_signature.len or
        !std.mem.eql(u8, &dos_signature, "MZ"))
    {
        return error.InvalidPortableExecutable;
    }

    // Microsoft PE/COFF specifies the PE-header file offset at DOS offset
    // 0x3c, followed by "PE\0\0" and the two-byte COFF Machine field.
    var pe_offset_bytes: [4]u8 = undefined;
    if (try file.readPositionalAll(updateIo(), &pe_offset_bytes, pe_header_pointer_offset) != pe_offset_bytes.len) {
        return error.InvalidPortableExecutable;
    }
    const pe_offset = std.mem.readInt(u32, &pe_offset_bytes, .little);
    var pe_prefix: [6]u8 = undefined;
    if (try file.readPositionalAll(updateIo(), &pe_prefix, pe_offset) != pe_prefix.len or
        !std.mem.eql(u8, pe_prefix[0..4], "PE\x00\x00"))
    {
        return error.InvalidPortableExecutable;
    }
    return std.mem.readInt(u16, pe_prefix[4..6], .little);
}

fn openLockedInstaller(path: []const u8) !std.Io.File {
    if (builtin.os.tag != .windows) return error.AuthenticodeRequiresWindows;

    const windows = std.os.windows;
    const path_w = try std.unicode.utf8ToUtf16LeAllocZ(std.heap.page_allocator, path);
    defer std.heap.page_allocator.free(path_w);

    const handle = win32_sys.CreateFileW(
        path_w.ptr,
        win32_types.GENERIC_READ,
        win32_types.FILE_SHARE_READ,
        null,
        win32_types.OPEN_EXISTING,
        win32_types.FILE_ATTRIBUTE_NORMAL,
        null,
    );
    if (handle == windows.INVALID_HANDLE_VALUE) {
        return windows.unexpectedError(std.os.windows.GetLastError());
    }
    return .{ .handle = handle, .flags = .{ .nonblocking = false } };
}

fn openLockedStageDirectory(path: []const u8) !std.Io.File {
    if (builtin.os.tag != .windows) return error.AuthenticodeRequiresWindows;

    const windows = std.os.windows;
    const path_w = try std.unicode.utf8ToUtf16LeAllocZ(std.heap.page_allocator, path);
    defer std.heap.page_allocator.free(path_w);

    const handle = win32_sys.CreateFileW(
        path_w.ptr,
        win32_types.GENERIC_READ,
        win32_types.FILE_SHARE_READ | win32_types.FILE_SHARE_WRITE,
        null,
        win32_types.OPEN_EXISTING,
        win32_types.FILE_FLAG_BACKUP_SEMANTICS,
        null,
    );
    if (handle == windows.INVALID_HANDLE_VALUE) {
        return windows.unexpectedError(std.os.windows.GetLastError());
    }
    return .{ .handle = handle, .flags = .{ .nonblocking = false } };
}

/// Whether `handle` is the object `path` names, by its final path. The file
/// system gives its own case back (`getFinalPathNameByHandle`), so the two are
/// compared with Windows' own case-insensitive rules, non-ASCII letters
/// included (`RtlEqualUnicodeString`; council T2: an ASCII-only compare read a
/// state folder made as "\u{c9}tat" and given as "\u{e9}tat" as another).
///
/// The limit (council U1): a final path that differs from `path` only by case
/// passes. In a directory with per-directory case sensitivity turned on, a
/// junction "\u{c9}tat" pointing at a distinct sibling "\u{e9}tat" would pass as
/// the same folder, as an ASCII case variant ("State" to "state") already did
/// before T2. Planting one takes write access to the state folder's parent,
/// the user's own folder, which already allows replacing the files.
fn lockedHandleMatchesPath(alloc: Allocator, path: []const u8, handle: std.os.windows.HANDLE) !bool {
    var final_buf: [std.os.windows.PATH_MAX_WIDE]u16 = undefined;
    const final_w = try win32_sys.getFinalPathNameByHandle(handle, &final_buf);
    const verbatim = std.unicode.utf8ToUtf16LeStringLiteral("\\\\?\\");
    const final_path = if (std.mem.startsWith(u16, final_w, verbatim)) final_w[verbatim.len..] else final_w;
    const path_w = try std.unicode.wtf8ToWtf16LeAlloc(alloc, path);
    defer alloc.free(path_w);
    // RtlEqualUnicodeString's lengths are 16-bit byte counts.
    const max_units = std.math.maxInt(u16) / 2;
    if (final_path.len > max_units or path_w.len > max_units) return false;
    return win32_sys.eqlIgnoreCaseWtf16(final_path, path_w);
}

test "the staging lock matches a state folder spelled in another non-ASCII case (council T2)" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // Made as "\u{c9}tat" (capital E acute), given as "\u{e9}tat" (small).
    try tmp.dir.createDirPath(io, "\u{c9}tat");
    const made = try tmp.dir.realPathFileAlloc(io, "\u{c9}tat", alloc);
    defer alloc.free(made);
    const given = try std.mem.concat(alloc, u8, &.{ made[0 .. made.len - "\u{c9}tat".len], "\u{e9}tat" });
    defer alloc.free(given);
    var dir = try openLockedStageDirectory(given);
    defer dir.close(io);
    try std.testing.expect(try lockedHandleMatchesPath(alloc, given, dir.handle));
    try std.testing.expect(try lockedHandleMatchesPath(alloc, made, dir.handle));
    // Another folder still does not match.
    try tmp.dir.createDirPath(io, "other");
    const other = try tmp.dir.realPathFileAlloc(io, "other", alloc);
    defer alloc.free(other);
    try std.testing.expect(!try lockedHandleMatchesPath(alloc, other, dir.handle));
}

const WindowsFileVersion = struct {
    major: u16,
    minor: u16,
    patch: u16,
    build: u16,
};

fn installerVersionMatches(installer: WindowsFileVersion, claimed: std.SemanticVersion) bool {
    return installer.major == claimed.major and installer.minor == claimed.minor and installer.patch == claimed.patch;
}

fn verifyStagedBinaryVersion(alloc: Allocator, path: []const u8, version_text: []const u8) !void {
    const actual = try readWindowsFileVersion(alloc, path);
    if (!installerVersionMatches(actual, try parseVersionText(version_text))) {
        return error.InstallerVersionMismatch;
    }
}

test "portable staging downgrade guard reads the built exe version" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const path = @import("windows_version_fixture").exe_path;
    const expected = @import("build_options").app_version;
    const actual = try readWindowsFileVersion(alloc, path);
    try std.testing.expectEqual(expected.major, actual.major);
    try std.testing.expectEqual(expected.minor, actual.minor);
    try std.testing.expectEqual(expected.patch, actual.patch);
    try std.testing.expectEqual(@as(u16, 0), actual.build);

    const claim = try std.fmt.allocPrint(alloc, "{d}.{d}.{d}", .{ expected.major, expected.minor, expected.patch });
    defer alloc.free(claim);
    try verifyStagedBinaryVersion(alloc, path, claim);
    const newer = try std.fmt.allocPrint(alloc, "{d}.{d}.{d}", .{ expected.major, expected.minor, expected.patch + 1 });
    defer alloc.free(newer);
    try std.testing.expectError(error.InstallerVersionMismatch, verifyStagedBinaryVersion(alloc, path, newer));
}

fn readWindowsFileVersion(alloc: Allocator, path: []const u8) !WindowsFileVersion {
    if (builtin.os.tag != .windows) return error.AuthenticodeRequiresWindows;

    const GetFileVersionInfoSizeWFn = *const fn ([*:0]const u16, *u32) callconv(.winapi) u32;
    const GetFileVersionInfoWFn = *const fn ([*:0]const u16, u32, u32, *anyopaque) callconv(.winapi) win32_types.BOOL;
    const VerQueryValueWFn = *const fn (*const anyopaque, [*:0]const u16, *?*anyopaque, *u32) callconv(.winapi) win32_types.BOOL;

    const module = win32_sys.loadLibraryW(
        std.unicode.utf8ToUtf16LeStringLiteral("version.dll"),
    ) catch return error.InstallerVersionInfoUnavailable;
    defer win32_sys.freeLibrary(module);

    const size_proc = win32_sys.GetProcAddress(module, "GetFileVersionInfoSizeW") orelse
        return error.InstallerVersionInfoUnavailable;
    const info_proc = win32_sys.GetProcAddress(module, "GetFileVersionInfoW") orelse
        return error.InstallerVersionInfoUnavailable;
    const query_proc = win32_sys.GetProcAddress(module, "VerQueryValueW") orelse
        return error.InstallerVersionInfoUnavailable;
    const getFileVersionInfoSize: GetFileVersionInfoSizeWFn = @ptrCast(@alignCast(size_proc));
    const getFileVersionInfo: GetFileVersionInfoWFn = @ptrCast(@alignCast(info_proc));
    const verQueryValue: VerQueryValueWFn = @ptrCast(@alignCast(query_proc));

    const path_w = try std.unicode.utf8ToUtf16LeAllocZ(alloc, path);
    defer alloc.free(path_w);

    var unused_handle: u32 = 0;
    const info_size = getFileVersionInfoSize(path_w.ptr, &unused_handle);
    if (info_size == 0) return error.InstallerVersionInfoUnavailable;

    const info = try alloc.alignedAlloc(u8, std.mem.Alignment.of(VsFixedFileInfo), info_size);
    defer alloc.free(info);
    if (getFileVersionInfo(path_w.ptr, 0, info_size, info.ptr) == 0) {
        return error.InstallerVersionInfoUnavailable;
    }

    var fixed_raw: ?*anyopaque = null;
    var fixed_len: u32 = 0;
    if (verQueryValue(
        info.ptr,
        std.unicode.utf8ToUtf16LeStringLiteral("\\"),
        &fixed_raw,
        &fixed_len,
    ) == 0 or fixed_raw == null or fixed_len < @sizeOf(VsFixedFileInfo)) {
        return error.InstallerVersionInfoUnavailable;
    }

    const fixed: *const VsFixedFileInfo = @ptrCast(@alignCast(fixed_raw.?));
    if (fixed.signature != vs_fixed_file_info_signature) {
        return error.InstallerVersionInfoUnavailable;
    }
    return .{
        .major = @truncate(fixed.file_version_ms >> 16),
        .minor = @truncate(fixed.file_version_ms),
        .patch = @truncate(fixed.file_version_ls >> 16),
        .build = @truncate(fixed.file_version_ls),
    };
}

/// What an Authenticode verdict has to prove about the signer.
const AuthenticodeTrust = enum {
    /// A pinned leaf key or a trusted Artifact Signing chain and profile.
    /// Only the leaf key can anchor a signature with an untrusted root.
    pinned_publisher,
    /// The signature must be valid against this machine's trust stores. Used
    /// only where a pinned SHA-256 already fixes the exact bytes, so there is
    /// no publisher pin left to anchor an untrusted root.
    trusted_root,
};

fn verifyAuthenticodeSignature(
    path: []const u8,
    file_handle: ?std.os.windows.HANDLE,
) !void {
    return verifyAuthenticodeSignatureFor(path, file_handle, .pinned_publisher);
}

fn verifyAuthenticodeSignatureFor(
    path: []const u8,
    file_handle: ?std.os.windows.HANDLE,
    trust: AuthenticodeTrust,
) !void {
    if (builtin.os.tag != .windows) return error.AuthenticodeRequiresWindows;

    const windows = std.os.windows;
    const WinVerifyTrustFn = *const fn (?windows.HWND, *windows.GUID, *WinTrustData) callconv(.winapi) i32;
    const WTHelperProvDataFromStateDataFn = *const fn (windows.HANDLE) callconv(.winapi) ?*CryptProviderData;
    const WTHelperGetProvSignerFromChainFn = *const fn (
        *CryptProviderData,
        u32,
        win32_types.BOOL,
        u32,
    ) callconv(.winapi) ?*CryptProviderSgnr;
    const module = try win32_sys.loadLibraryW(std.unicode.utf8ToUtf16LeStringLiteral("wintrust.dll"));
    defer win32_sys.freeLibrary(module);

    const proc = win32_sys.GetProcAddress(module, "WinVerifyTrust") orelse return error.SignatureVerifierUnavailable;
    const winVerifyTrust: WinVerifyTrustFn = @ptrCast(@alignCast(proc));
    const prov_data_proc = win32_sys.GetProcAddress(module, "WTHelperProvDataFromStateData") orelse return error.SignatureVerifierUnavailable;
    const signer_proc = win32_sys.GetProcAddress(module, "WTHelperGetProvSignerFromChain") orelse return error.SignatureVerifierUnavailable;
    const wtHelperProvDataFromStateData: WTHelperProvDataFromStateDataFn = @ptrCast(@alignCast(prov_data_proc));
    const wtHelperGetProvSignerFromChain: WTHelperGetProvSignerFromChainFn = @ptrCast(@alignCast(signer_proc));

    const path_w = try std.unicode.utf8ToUtf16LeAllocZ(std.heap.page_allocator, path);
    defer std.heap.page_allocator.free(path_w);

    var action = windows.GUID.parse("{00AAC56B-CD44-11D0-8CC2-00C04FC295EE}");
    var file_info: WinTrustFileInfo = .{
        .cbStruct = @sizeOf(WinTrustFileInfo),
        .pcwszFilePath = path_w.ptr,
        .hFile = file_handle,
        .pgKnownSubject = null,
    };
    var data: WinTrustData = .{
        .cbStruct = @sizeOf(WinTrustData),
        .pPolicyCallbackData = null,
        .pSIPClientData = null,
        .dwUIChoice = WTD_UI_NONE,
        .fdwRevocationChecks = WTD_REVOKE_WHOLECHAIN,
        .dwUnionChoice = WTD_CHOICE_FILE,
        .pFile = &file_info,
        .dwStateAction = WTD_STATEACTION_VERIFY,
        .hWVTStateData = null,
        .pwszURLReference = null,
        .dwProvFlags = 0,
        .dwUIContext = 0,
        .pSignatureSettings = null,
    };
    defer {
        data.dwStateAction = WTD_STATEACTION_CLOSE;
        _ = winVerifyTrust(null, &action, &data);
    }

    const trust_status = winVerifyTrust(null, &action, &data);
    switch (trust) {
        .pinned_publisher => {
            if (!authenticodeStatusAllowsPinnedPublisherCheck(trust_status)) {
                return error.InvalidAuthenticodeSignature;
            }
            try verifyPinnedPublisherIdentityFromState(
                trust_status,
                data.hWVTStateData orelse return error.UpdatePublisherIdentityUnavailable,
                wtHelperProvDataFromStateData,
                wtHelperGetProvSignerFromChain,
            );
        },
        .trusted_root => if (trust_status != 0) return error.InvalidAuthenticodeSignature,
    }
}

fn verifyPinnedPublisherIdentityFromState(
    trust_status: i32,
    state: std.os.windows.HANDLE,
    wtHelperProvDataFromStateData: *const fn (std.os.windows.HANDLE) callconv(.winapi) ?*CryptProviderData,
    wtHelperGetProvSignerFromChain: *const fn (
        *CryptProviderData,
        u32,
        win32_types.BOOL,
        u32,
    ) callconv(.winapi) ?*CryptProviderSgnr,
) !void {
    const provider = wtHelperProvDataFromStateData(state) orelse return error.UpdatePublisherIdentityUnavailable;
    // The primary signer from this WinVerifyTrust state, never a timestamp
    // countersigner or a certificate from the message's unverified bag.
    const signer = wtHelperGetProvSignerFromChain(provider, 0, 0, 0) orelse return error.UpdatePublisherIdentityUnavailable;
    const chain = signer.pasCertChain orelse return error.UpdatePublisherIdentityUnavailable;
    return verifyPinnedPublisherChain(trust_status, chain[0..signer.csCertChain], .{
        .spki_sha256 = &pinned_publisher_spki_sha256,
        .ekus = &pinned_publisher_artifact_signing_ekus,
        .pca_tbs_sha256 = &pinned_publisher_artifact_signing_pca_tbs_sha256,
    });
}

const PublisherPins = struct {
    spki_sha256: []const [Sha256.digest_length]u8,
    ekus: []const []const u8,
    pca_tbs_sha256: []const []const u8,
};

fn verifyPinnedPublisherChain(
    trust_status: i32,
    chain: []const CryptProviderCert,
    comptime pins: PublisherPins,
) !void {
    if (!authenticodeStatusAllowsPinnedPublisherCheck(trust_status)) return error.InvalidAuthenticodeSignature;
    if (chain.len == 0) return error.UpdatePublisherIdentityUnavailable;
    const leaf = try chain[0].der();
    const spki_hash = try certificateSpkiSha256(leaf);
    if (spkiHashInPinSet(pins.spki_sha256, &spki_hash)) return;

    // The PCA can sit above the issuing CA, so check every intermediate
    // certificate in this trusted chain, excluding the leaf and root.
    if (trust_status != 0 or chain.len < 3) return error.UntrustedUpdatePublisher;
    if (chain[0].cbStruct != @sizeOf(CryptProviderCert)) return error.UpdatePublisherIdentityUnavailable;
    const eku = try certificateSubscriberEku(leaf) orelse return error.UntrustedUpdatePublisher;
    if (!subscriberEkuAllowed(eku, pins.ekus)) return error.UntrustedUpdatePublisher;
    var found_pca = false;
    for (chain[1 .. chain.len - 1]) |*intermediate| {
        if (intermediate.cbStruct != @sizeOf(CryptProviderCert)) return error.UpdatePublisherIdentityUnavailable;
        const tbs = try certificateTbs(try intermediate.der());
        var digest: [Sha256.digest_length]u8 = undefined;
        Sha256.hash(tbs, &digest, .{});
        const hex = std.fmt.bytesToHex(digest, .lower);
        for (pins.pca_tbs_sha256) |pin| {
            if (!std.mem.eql(u8, &hex, pin)) continue;
            if (found_pca) return error.UntrustedUpdatePublisher;
            found_pca = true;
            break;
        }
    }
    if (!found_pca) return error.UntrustedUpdatePublisher;
}

/// Membership test over an arbitrary pin set so rotation-sized allowlists
/// (old key plus next key) are testable without editing the compiled pins.
fn spkiHashInPinSet(
    pins: []const [Sha256.digest_length]u8,
    spki_hash: *const [Sha256.digest_length]u8,
) bool {
    for (pins) |pinned| {
        if (std.mem.eql(u8, &pinned, spki_hash)) return true;
    }
    return false;
}

fn authenticodeStatusAllowsPinnedPublisherCheck(status: i32) bool {
    return status == 0 or status == cert_e_untrusted_root;
}

const Oid = std.crypto.codecs.asn1.Oid;

fn subscriberEkuAllowed(eku: []const u8, comptime pins: []const []const u8) bool {
    inline for (pins) |pin| {
        // Encoding the four large decimal arcs exceeds the default comptime
        // branch limit. Compare DER bytes directly, without decoding untrusted
        // arcs into fixed-width integers or looking up OID display names.
        const encoded = comptime blk: {
            @setEvalBranchQuota(50_000);
            break :blk Oid.fromDotComptime(pin).encoded;
        };
        if (std.mem.eql(u8, eku, encoded)) return true;
    }
    return false;
}

/// Read only the signed v3 Extended Key Usage extension (2.5.29.37).
/// Certificate properties, unauthenticated attributes and unrelated
/// extensions containing the same bytes cannot supply a subscriber EKU.
fn certificateSubscriberEku(leaf: []const u8) !?[]const u8 {
    var fields = try singleDer(try certificateTbs(leaf), der_tag_sequence);
    const version = try takeDer(&fields, der_tag_context_0);
    if (!std.mem.eql(u8, version, "\x02\x01\x02")) return error.InvalidCertificate;
    _ = try takeDer(&fields, 0x02); // serialNumber
    // signature, issuer, validity, subject, subjectPublicKeyInfo
    for (0..5) |_| _ = try takeDer(&fields, der_tag_sequence);
    for ([_]u8{ 0x81, 0x82 }) |tag| { // optional issuer/subject unique IDs
        if (fields.len != 0 and fields[0] == tag) _ = try takeDer(&fields, tag);
    }
    if (fields.len == 0) return null;
    var extensions = try singleDer(try singleDer(fields, 0xa3), der_tag_sequence);
    var eku: ?[]const u8 = null;
    while (extensions.len != 0) {
        var extension = try takeDer(&extensions, der_tag_sequence);
        const id = try takeDerOid(&extension);
        if (extension.len != 0 and extension[0] == 0x01) {
            // critical BOOLEAN DEFAULT FALSE: DER omits the default.
            if (!std.mem.eql(u8, try takeDer(&extension, 0x01), "\xff")) return error.InvalidDer;
        }
        const value = try singleDer(extension, 0x04); // extnValue OCTET STRING
        if (!std.mem.eql(u8, id, Oid.fromDotComptime("2.5.29.37").encoded)) continue;
        if (eku != null) return error.InvalidCertificate;
        eku = value;
    }

    const prefix = Oid.fromDotComptime("1.3.6.1.4.1.311.97").encoded;
    const signing = Oid.fromDotComptime("1.3.6.1.5.5.7.3.3").encoded;
    var usages = try singleDer(eku orelse return null, der_tag_sequence);
    var code_signing = false;
    var subscriber: ?[]const u8 = null;
    while (usages.len != 0) {
        const usage = try takeDerOid(&usages);
        if (std.mem.eql(u8, usage, signing)) code_signing = true;
        if (!std.mem.startsWith(u8, usage, prefix)) continue;
        // The shared .1.0 usage accompanies the unique four-arc profile.
        const suffix = usage[prefix.len..];
        if (std.mem.eql(u8, suffix, "\x01\x00")) continue;
        var arcs: usize = 0;
        for (suffix) |byte| {
            if (byte & 0x80 == 0) arcs += 1;
        }
        if (arcs != 4 or subscriber != null or std.mem.eql(u8, suffix, "\x00\x00\x00\x00"))
            return error.InvalidCertificate;
        subscriber = usage;
    }
    return if (code_signing) subscriber else null;
}

/// Preserve the exact TBSCertificate TLV, including the SEQUENCE header.
fn certificateTbs(cert_der: []const u8) ![]const u8 {
    var cert = try singleDer(cert_der, der_tag_sequence);
    const body = cert;
    _ = try takeDer(&cert, der_tag_sequence);
    const tbs = body[0 .. body.len - cert.len];
    _ = try takeDer(&cert, der_tag_sequence); // signatureAlgorithm
    const signature = try singleDer(cert, 0x03); // signatureValue BIT STRING
    if (signature.len < 2 or signature[0] != 0) return error.InvalidCertificate;
    return tbs;
}

/// Consume exactly one child within its parent's bounds. Require minimal
/// lengths for the Artifact Signing policy without changing legacy SPKI reads.
fn takeDer(bytes: *[]const u8, tag: u8) ![]const u8 {
    const input = bytes.*;
    const elem = try readDerElement(input, 0);
    if (elem.tag != tag) return error.InvalidDer;
    const value = input[elem.content_start..elem.end];
    if (elem.content_start > 2 and (value.len < 128 or input[2] == 0)) return error.InvalidDer;
    bytes.* = input[elem.end..];
    return value;
}

fn singleDer(bytes: []const u8, tag: u8) ![]const u8 {
    var remaining = bytes;
    const value = try takeDer(&remaining, tag);
    if (remaining.len != 0) return error.InvalidDer;
    return value;
}

fn takeDerOid(bytes: *[]const u8) ![]const u8 {
    const encoded = try takeDer(bytes, 0x06);
    if (encoded.len == 0) return error.InvalidDer;
    var first = true;
    for (encoded) |byte| {
        if (first and byte == 0x80) return error.InvalidDer;
        first = byte & 0x80 == 0;
    }
    if (!first) return error.InvalidDer;
    return encoded;
}

fn certificateSpkiSha256(cert_der: []const u8) ![Sha256.digest_length]u8 {
    const cert = try readDerElement(cert_der, 0);
    if (cert.tag != der_tag_sequence) return error.InvalidCertificate;

    const tbs = try readDerElement(cert_der, cert.content_start);
    if (tbs.tag != der_tag_sequence or tbs.end > cert.content_end) return error.InvalidCertificate;

    var offset = tbs.content_start;
    if (offset < tbs.content_end and cert_der[offset] == der_tag_context_0) {
        const version = try readDerElement(cert_der, offset);
        if (version.end > tbs.content_end) return error.InvalidCertificate;
        offset = version.end;
    }

    // TBSCertificate fields before subjectPublicKeyInfo:
    // serialNumber, signature, issuer, validity, subject.
    var fields_to_skip: usize = 5;
    while (fields_to_skip > 0) : (fields_to_skip -= 1) {
        const field = try readDerElement(cert_der, offset);
        if (field.end > tbs.content_end) return error.InvalidCertificate;
        offset = field.end;
    }

    const spki = try readDerElement(cert_der, offset);
    if (spki.tag != der_tag_sequence or spki.end > tbs.content_end) return error.InvalidCertificate;

    var hasher = Sha256.init(.{});
    hasher.update(cert_der[spki.start..spki.end]);
    var digest: [Sha256.digest_length]u8 = undefined;
    hasher.final(&digest);
    return digest;
}

const DerElement = struct {
    tag: u8,
    start: usize,
    content_start: usize,
    content_end: usize,
    end: usize,
};

const der_tag_sequence: u8 = 0x30;
const der_tag_context_0: u8 = 0xa0;

fn readDerElement(buf: []const u8, start: usize) !DerElement {
    if (start > buf.len or buf.len - start < 2) return error.InvalidDer;

    const tag = buf[start];
    var offset = start + 1;
    const len_byte = buf[offset];
    offset += 1;

    var len: usize = 0;
    if ((len_byte & 0x80) == 0) {
        len = len_byte;
    } else {
        const len_len: usize = len_byte & 0x7f;
        if (len_len == 0 or len_len > @sizeOf(usize) or len_len > buf.len - offset) {
            return error.InvalidDer;
        }
        for (buf[offset .. offset + len_len]) |b| {
            len = (len << 8) | b;
        }
        offset += len_len;
    }

    if (len > buf.len - offset) return error.InvalidDer;
    const end = offset + len;
    return .{
        .tag = tag,
        .start = start,
        .content_start = offset,
        .content_end = end,
        .end = end,
    };
}

const WTD_UI_NONE: u32 = 2;
const WTD_REVOKE_WHOLECHAIN: u32 = 1;
const WTD_CHOICE_FILE: u32 = 1;
const WTD_STATEACTION_VERIFY: u32 = 1;
const WTD_STATEACTION_CLOSE: u32 = 2;
const cert_e_untrusted_root: i32 = @bitCast(@as(u32, 0x800B0109));
const vs_fixed_file_info_signature: u32 = 0xFEEF04BD;
const VsFixedFileInfo = extern struct {
    signature: u32,
    struct_version: u32,
    file_version_ms: u32,
    file_version_ls: u32,
    product_version_ms: u32,
    product_version_ls: u32,
    file_flags_mask: u32,
    file_flags: u32,
    file_os: u32,
    file_type: u32,
    file_subtype: u32,
    file_date_ms: u32,
    file_date_ls: u32,
};
const WinTrustFileInfo = extern struct {
    cbStruct: u32,
    pcwszFilePath: [*:0]const u16,
    hFile: ?std.os.windows.HANDLE,
    pgKnownSubject: ?*std.os.windows.GUID,
};

const WinTrustData = extern struct {
    cbStruct: u32,
    pPolicyCallbackData: ?*anyopaque,
    pSIPClientData: ?*anyopaque,
    dwUIChoice: u32,
    fdwRevocationChecks: u32,
    dwUnionChoice: u32,
    pFile: *WinTrustFileInfo,
    dwStateAction: u32,
    hWVTStateData: ?std.os.windows.HANDLE,
    pwszURLReference: ?[*:0]const u16,
    dwProvFlags: u32,
    dwUIContext: u32,
    pSignatureSettings: ?*anyopaque,
};

const CertContext = extern struct {
    dwCertEncodingType: u32,
    pbCertEncoded: ?[*]const u8,
    cbCertEncoded: u32,
    pCertInfo: ?*anyopaque,
    hCertStore: ?*anyopaque,
};

const FileTime = extern struct {
    dwLowDateTime: u32,
    dwHighDateTime: u32,
};

const CryptProviderData = opaque {};

const CryptProviderSgnr = extern struct {
    cbStruct: u32,
    sftVerifyAsOf: FileTime,
    csCertChain: u32,
    pasCertChain: ?[*]CryptProviderCert,
    dwSignerType: u32,
    psSigner: ?*anyopaque,
    dwError: u32,
    csCounterSigners: u32,
    pasCounterSigners: ?*CryptProviderSgnr,
    pChainContext: ?*anyopaque,
};

const CryptProviderCert = extern struct {
    cbStruct: u32,
    pCert: ?*const CertContext,
    fCommercial: i32,
    fTrustedRoot: i32,
    fSelfSigned: i32,
    fTestCert: i32,
    dwRevokedReason: u32,
    dwConfidence: u32,
    dwError: u32,
    pTrustListContext: ?*anyopaque,
    fTrustListSignerCert: i32,
    pCtlContext: ?*const anyopaque,
    dwCtlError: u32,
    fIsCyclic: i32,
    pChainElement: ?*const anyopaque,

    fn der(self: *const CryptProviderCert) ![]const u8 {
        const cert = self.pCert orelse return error.UpdatePublisherIdentityUnavailable;
        const bytes = cert.pbCertEncoded orelse return error.UpdatePublisherIdentityUnavailable;
        return bytes[0..cert.cbCertEncoded];
    }
};

fn shouldCheckNetwork(state: *const State, release_feed_url: []const u8, now: i64) bool {
    const cached_feed_url = state.release_feed_url orelse return true;
    if (state.release_url == null) return true;
    if (!std.mem.eql(u8, cached_feed_url, release_feed_url)) return true;
    if (state.last_checked_at <= 0) return true;
    if (now < state.last_checked_at) return true;
    return now - state.last_checked_at >= throttle_seconds;
}

fn cachedAvailableRelease(
    alloc: Allocator,
    state: *const State,
    current_version: std.SemanticVersion,
    respect_dismissal: bool,
) !?Release {
    const last_seen = state.last_seen_version orelse return null;
    const cached_release_url = state.release_url orelse return null;
    const feed: Feed = .{ .url = state.release_feed_url orelse return null };
    feed.checkPage(cached_release_url) catch return null;
    const latest_version = stableVersion(last_seen) catch return null;
    if (feed.githubTagVersion()) |tag| {
        if (!std.mem.eql(u8, tag, last_seen)) return null;
    }
    if (current_version.order(latest_version) != .lt) return null;
    if (respect_dismissal) {
        if (state.dismissed_version) |dismissed| {
            if (std.mem.eql(u8, dismissed, last_seen)) return null;
        }
    }

    const version_text = try alloc.dupe(u8, last_seen);
    errdefer alloc.free(version_text);
    const release_url = try alloc.dupe(u8, cached_release_url);

    return .{
        .version_text = version_text,
        .release_url = release_url,
        .cached_downloads = state.downloads,
    };
}

fn fetchLatestStableRelease(alloc: Allocator, feed: Feed) !Release {
    var response_buf: std.Io.Writer.Allocating = .init(alloc);
    defer response_buf.deinit();

    try fetchHttps(
        alloc,
        feed,
        "release metadata",
        feed.url,
        if (feed.isProjectGitHub()) &.{
            .{ .name = "accept", .value = "application/vnd.github+json" },
            .{ .name = "x-github-api-version", .value = "2022-11-28" },
        } else &.{.{ .name = "accept", .value = "application/json" }},
        &response_buf.writer,
        max_metadata_response_bytes,
    );

    return parseFeedResponse(alloc, feed, response_buf.written());
}

fn parseFeedResponse(alloc: Allocator, feed: Feed, body: []const u8) !Release {
    var release = try parseLatestStableReleaseResponse(alloc, body);
    errdefer release.deinit(alloc);
    _ = try stableVersion(release.version_text);
    if (feed.githubTagVersion()) |tag| {
        if (!std.mem.eql(u8, tag, release.version_text)) return error.InvalidReleaseResponse;
    }
    try feed.checkPage(release.release_url);
    if (release.windows_install) |assets| {
        if (assets.installer_url) |url| _ = try feed.target(url);
        _ = try feed.target(assets.checksums_url);
        if (assets.portable_url) |url| _ = try feed.target(url);
        if (assets.portable_manifest_url) |url| _ = try feed.target(url);
    }
    return release;
}

fn parseLatestStableReleaseResponse(alloc: Allocator, body: []const u8) !Release {
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();

    const root = switch (parsed.value) {
        .object => |value| value,
        else => return error.InvalidReleaseResponse,
    };

    for ([_][]const u8{ "draft", "prerelease" }) |key| {
        if (root.get(key)) |flag| {
            if (flag != .bool or flag.bool) return error.InvalidReleaseResponse;
        }
    }
    const tag_name = switch (root.get("tag_name") orelse return error.InvalidReleaseResponse) {
        .string => |value| value,
        else => return error.InvalidReleaseResponse,
    };
    const html_url = switch (root.get("html_url") orelse return error.InvalidReleaseResponse) {
        .string => |value| value,
        else => return error.InvalidReleaseResponse,
    };
    _ = try validateHttpsUrl(html_url);

    const version_text = try canonicalVersionText(alloc, tag_name);
    errdefer alloc.free(version_text);
    _ = try parseVersionText(version_text);
    const release_url = try alloc.dupe(u8, html_url);
    errdefer alloc.free(release_url);

    return .{
        .version_text = version_text,
        .release_url = release_url,
        .windows_install = try parseWindowsInstallCandidate(alloc, root, version_text),
    };
}

fn parseWindowsInstallCandidate(
    alloc: Allocator,
    root: anytype,
    version_text: []const u8,
) !?WindowsInstallCandidate {
    const assets_value = root.get("assets") orelse return null;
    const assets = switch (assets_value) {
        .array => |value| value,
        else => return null,
    };

    const expected_installer_name = try windowsInstallerNameAlloc(alloc, version_text);
    errdefer alloc.free(expected_installer_name);
    const expected_portable_name = try std.fmt.allocPrint(
        alloc,
        "noctty-{s}-windows-{s}-portable.zip",
        .{ version_text, windowsInstallerArch() },
    );
    errdefer alloc.free(expected_portable_name);
    const expected_portable_manifest_name = try portableManifestNameAlloc(alloc, version_text);
    errdefer alloc.free(expected_portable_manifest_name);
    const expected_checksums_name = windowsChecksumsAssetName();

    var installer_url: ?[]const u8 = null;
    var portable_url: ?[]const u8 = null;
    var portable_manifest_url: ?[]const u8 = null;
    var checksums_url: ?[]const u8 = null;

    for (assets.items) |asset_value| {
        const asset = switch (asset_value) {
            .object => |value| value,
            else => continue,
        };

        const name = switch (asset.get("name") orelse continue) {
            .string => |value| value,
            else => continue,
        };
        const browser_download_url = switch (asset.get("browser_download_url") orelse continue) {
            .string => |value| value,
            else => continue,
        };

        if (std.mem.eql(u8, name, expected_installer_name)) {
            _ = try validateHttpsUrl(browser_download_url);
            installer_url = browser_download_url;
            continue;
        }
        if (std.mem.eql(u8, name, expected_portable_name)) {
            _ = try validateHttpsUrl(browser_download_url);
            portable_url = browser_download_url;
            continue;
        }
        if (std.mem.eql(u8, name, expected_portable_manifest_name)) {
            _ = try validateHttpsUrl(browser_download_url);
            portable_manifest_url = browser_download_url;
            continue;
        }
        if (std.mem.eql(u8, name, expected_checksums_name)) {
            _ = try validateHttpsUrl(browser_download_url);
            checksums_url = browser_download_url;
            continue;
        }
        if (checksums_url == null and
            std.mem.eql(u8, windowsInstallerArch(), "x64") and
            std.mem.eql(u8, name, windows_checksums_asset_name_legacy))
        {
            _ = try validateHttpsUrl(browser_download_url);
            checksums_url = browser_download_url;
            continue;
        }
    }

    // An internal mirror may serve only portable installations.
    if (checksums_url == null or (installer_url == null and portable_url == null)) {
        alloc.free(expected_installer_name);
        alloc.free(expected_portable_name);
        alloc.free(expected_portable_manifest_name);
        return null;
    }

    const owned_installer_url = if (installer_url) |url| try alloc.dupe(u8, url) else null;
    errdefer if (owned_installer_url) |value| alloc.free(value);
    const owned_checksums_url = try alloc.dupe(u8, checksums_url.?);
    errdefer alloc.free(owned_checksums_url);
    const owned_portable_url = if (portable_url) |url|
        try alloc.dupe(u8, url)
    else
        null;
    errdefer if (owned_portable_url) |value| alloc.free(value);
    const owned_portable_manifest_url = if (portable_manifest_url) |url|
        try alloc.dupe(u8, url)
    else
        null;
    errdefer if (owned_portable_manifest_url) |value| alloc.free(value);
    const owned_portable_name: ?[]u8 = if (owned_portable_url != null)
        expected_portable_name
    else blk: {
        alloc.free(expected_portable_name);
        break :blk null;
    };
    const owned_portable_manifest_name: ?[]u8 = if (owned_portable_manifest_url != null)
        expected_portable_manifest_name
    else blk: {
        alloc.free(expected_portable_manifest_name);
        break :blk null;
    };

    return .{
        .installer_name = expected_installer_name,
        .installer_url = owned_installer_url,
        .portable_name = owned_portable_name,
        .portable_url = owned_portable_url,
        .portable_manifest_name = owned_portable_manifest_name,
        .portable_manifest_url = owned_portable_manifest_url,
        .checksums_url = owned_checksums_url,
    };
}

fn windowsInstallerNameAlloc(alloc: Allocator, version: []const u8) ![]u8 {
    return std.fmt.allocPrint(alloc, "noctty-{s}-windows-{s}-setup.exe", .{ version, windowsInstallerArch() });
}

fn windowsInstallerArch() []const u8 {
    return windows_asset_metadata.arch;
}

fn windowsChecksumsAssetName() []const u8 {
    return windows_asset_metadata.checksums_asset_name;
}

fn portableManifestNameAlloc(alloc: Allocator, version_text: []const u8) ![]u8 {
    return std.fmt.allocPrint(
        alloc,
        "noctty-{s}-windows-{s}-portable.manifest.ps1",
        .{ version_text, windowsInstallerArch() },
    );
}

fn canonicalVersionText(alloc: Allocator, raw_tag: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, raw_tag, " \t\r\n");
    if (trimmed.len == 0) return error.InvalidVersion;
    const without_v = if (trimmed[0] == 'v' or trimmed[0] == 'V') trimmed[1..] else trimmed;
    if (without_v.len == 0) return error.InvalidVersion;
    return alloc.dupe(u8, without_v);
}

fn stableVersion(text: []const u8) !std.SemanticVersion {
    const version = try parseVersionText(text);
    if (version.pre != null or version.build != null) return error.InvalidVersion;
    return version;
}

fn parseVersionText(version_text: []const u8) !std.SemanticVersion {
    return std.SemanticVersion.parse(version_text);
}

test "canonical version strips v prefix" {
    const alloc = std.testing.allocator;
    const version_text = try canonicalVersionText(alloc, "v1.2.3");
    defer alloc.free(version_text);
    try std.testing.expectEqualStrings("1.2.3", version_text);
}

test "the official release tag used for acceptance only serves that version" {
    const alloc = std.testing.allocator;
    const feed: Feed = .{ .url = "https://api.github.com/repos/amanthanvi/noctty/releases/tags/v1.3.137" };
    var release = try parseFeedResponse(alloc, feed,
        \\{"tag_name":"v1.3.137","html_url":"https://github.com/amanthanvi/noctty/releases/tag/v1.3.137"}
    );
    defer release.deinit(alloc);
    try std.testing.expectError(error.InvalidReleaseResponse, parseFeedResponse(alloc, feed,
        \\{"tag_name":"v1.3.138","html_url":"https://github.com/amanthanvi/noctty/releases/tag/v1.3.138"}
    ));
}

test "a stable mirror binds the release, matching asset, checksum and redirects to one origin" {
    const alloc = std.testing.allocator;
    const feed: Feed = .{ .url = "https://mirror.example:9443/latest.json" };
    const origin = "https://mirror.example:9443";
    const body = try std.fmt.allocPrint(alloc,
        \\{{"tag_name":"v3.0.0","html_url":"{s}/notes","assets":[
        \\{{"name":"noctty-3.0.0-windows-{s}-setup.exe","browser_download_url":"{s}/setup"}},
        \\{{"name":"{s}","browser_download_url":"{s}/checksums"}}]}}
    , .{ origin, windowsInstallerArch(), origin, windowsChecksumsAssetName(), origin });
    defer alloc.free(body);
    var good = try parseFeedResponse(alloc, feed, body);
    defer good.deinit(alloc);
    try std.testing.expect(good.offersDownload(.installer));
    try std.testing.expect(!good.offersDownload(.portable));
    for ([_][]const u8{ "/notes", "/setup", "/checksums" }) |path| {
        const from = try std.mem.concat(alloc, u8, &.{ origin, path });
        defer alloc.free(from);
        const changed = try std.mem.replaceOwned(u8, alloc, body, from, "https://github.com/external");
        defer alloc.free(changed);
        try std.testing.expectError(error.UpdateOriginMismatch, parseFeedResponse(alloc, feed, changed));
    }
    const redirect = try resolveRedirectTarget(alloc, feed.url, "//public.example/asset");
    defer alloc.free(redirect);
    try std.testing.expectError(error.UpdateOriginMismatch, feed.target(redirect));
    const relative = try resolveRedirectTarget(alloc, feed.url, "/current");
    defer alloc.free(relative);
    _ = try feed.target(relative);
}

test "a portable mirror needs a signed manifest and checksum but no setup executable" {
    const alloc = std.testing.allocator;
    const feed: Feed = .{ .url = "https://mirror.example/latest" };
    const body = try std.fmt.allocPrint(alloc,
        \\{{"tag_name":"v3.0.0","html_url":"https://mirror.example/notes","assets":[
        \\{{"name":"noctty-3.0.0-windows-{s}-portable.zip","browser_download_url":"https://mirror.example/zip"}},
        \\{{"name":"noctty-3.0.0-windows-{s}-portable.manifest.ps1","browser_download_url":"https://mirror.example/manifest"}},
        \\{{"name":"{s}","browser_download_url":"https://mirror.example/checksums"}}]}}
    , .{ windowsInstallerArch(), windowsInstallerArch(), windowsChecksumsAssetName() });
    defer alloc.free(body);
    var release = try parseFeedResponse(alloc, feed, body);
    defer release.deinit(alloc);
    try std.testing.expect(!release.offersDownload(.installer));
    try std.testing.expect(release.offersDownload(.portable));
    const foreign = try std.mem.replaceOwned(u8, alloc, body, "mirror.example/manifest", "public.invalid/manifest");
    defer alloc.free(foreign);
    try std.testing.expectError(error.UpdateOriginMismatch, parseFeedResponse(alloc, feed, foreign));
}

test "stable mirror refuses draft and prerelease metadata and foreign cached links" {
    const alloc = std.testing.allocator;
    const feed: Feed = .{ .url = "https://mirror.example/latest" };
    for ([_][]const u8{ "\"draft\":true", "\"prerelease\":true", "\"draft\":\"false\"" }) |field| {
        const body = try std.fmt.allocPrint(alloc,
            \\{{"tag_name":"v3.0.0","html_url":"https://mirror.example/notes",{s}}}
        , .{field});
        defer alloc.free(body);
        try std.testing.expectError(error.InvalidReleaseResponse, parseFeedResponse(alloc, feed, body));
    }
    try std.testing.expectError(error.InvalidVersion, parseFeedResponse(alloc, feed,
        \\{"tag_name":"v3.0.0-rc.1","html_url":"https://mirror.example/notes"}
    ));
    var state: State = .{
        .release_feed_url = try alloc.dupe(u8, feed.url),
        .last_seen_version = try alloc.dupe(u8, "3.0.0"),
        .release_url = try alloc.dupe(u8, "https://github.com/notes"),
    };
    defer state.deinit(alloc);
    try std.testing.expect(try cachedAvailableRelease(alloc, &state, try std.SemanticVersion.parse("2.0.0"), false) == null);
}

test "cancelled checks and foreign download targets stop before opening a connection" {
    const alloc = std.testing.allocator;
    const cancelled: std.atomic.Value(bool) = .init(true);
    const feed: Feed = .{ .url = "https://mirror.invalid/latest" };
    try std.testing.expectError(error.UpdateCancelled, checkLatestStableRelease(alloc, "unused", .{
        .current_version = try std.SemanticVersion.parse("1.0.0"),
        .release_feed_url = feed.url,
        .cancelled = &cancelled,
    }));
    var writer: std.Io.Writer.Allocating = .init(alloc);
    defer writer.deinit();
    try std.testing.expectError(error.UpdateOriginMismatch, fetchHttps(
        alloc,
        feed,
        "download",
        "https://public.invalid/asset",
        &.{},
        &writer.writer,
        1024,
    ));
    try std.testing.expectEqual(@as(usize, 0), writer.written().len);
}

test "update release feed resolution" {
    const alloc = std.testing.allocator;
    const env_name = "NOCTTY_UPDATE_FEED_URL";
    const saved_env = update_util.processEnviron().getAlloc(alloc, env_name) catch |err| switch (err) {
        error.EnvironmentVariableMissing => null,
        else => return err,
    };
    defer {
        if (saved_env) |value| {
            const sentinel = alloc.dupeSentinel(u8, value, 0) catch unreachable;
            defer alloc.free(sentinel);
            _ = internal_os.setenv(env_name, sentinel);
            alloc.free(value);
        } else {
            _ = internal_os.unsetenv(env_name);
        }
    }

    const cases = [_]struct {
        env: ?[:0]const u8,
        configured: ?[]const u8,
        expected: []const u8,
    }{
        .{ .env = "https://env.example/latest", .configured = "https://config.example/latest", .expected = "https://config.example/latest" },
        .{ .env = null, .configured = "https://config.example/latest", .expected = "https://config.example/latest" },
        .{ .env = null, .configured = null, .expected = latest_stable_api_url },
        .{ .env = " \t\r\n ", .configured = "  https://config.example/latest  ", .expected = "https://config.example/latest" },
        .{ .env = "https://env.example/latest", .configured = " \t\r\n ", .expected = "https://env.example/latest" },
        .{ .env = " \t\r\n ", .configured = " \t\r\n ", .expected = latest_stable_api_url },
        .{ .env = "http://env.example/latest", .configured = "https://config.example/latest", .expected = "https://config.example/latest" },
    };

    for (cases) |case| {
        if (case.env) |value| {
            _ = internal_os.setenv(env_name, value);
        } else {
            _ = internal_os.unsetenv(env_name);
        }

        const resolved = try resolveReleaseFeedUrl(alloc, case.configured);
        defer alloc.free(resolved);
        try std.testing.expectEqualStrings(case.expected, resolved);
    }

    _ = internal_os.setenv(env_name, "https://env.example/latest");
    try std.testing.expectError(error.InvalidConfiguredUpdateFeed, resolveReleaseFeedUrl(alloc, "file:///tmp/latest"));
    _ = internal_os.setenv(env_name, "http://env.example/latest");
    try std.testing.expectError(error.InvalidEnvironmentUpdateFeed, resolveReleaseFeedUrl(alloc, null));
    try std.testing.expectError(error.InvalidConfiguredUpdateFeed, resolveReleaseFeedUrl(alloc, "not a url"));
}

test "update installer version must meet the claimed release version" {
    const claimed = try std.SemanticVersion.parse("1.3.100");
    try std.testing.expect(installerVersionMatches(.{
        .major = 1,
        .minor = 3,
        .patch = 100,
        .build = 0,
    }, claimed));
    try std.testing.expect(installerVersionMatches(.{
        .major = 1,
        .minor = 3,
        .patch = 100,
        .build = 7,
    }, claimed));
    try std.testing.expect(!installerVersionMatches(.{
        .major = 1,
        .minor = 4,
        .patch = 0,
        .build = 0,
    }, claimed));
    try std.testing.expect(!installerVersionMatches(.{
        .major = 1,
        .minor = 3,
        .patch = 99,
        .build = 65535,
    }, claimed));
}

test "cached update offers only the downloads present for this architecture and keeps asset links transient" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(root);
    const path = try std.fs.path.join(alloc, &.{ root, "update-state.json" });
    defer alloc.free(path);

    const Fake = struct {
        var body: []const u8 = undefined;
        var fetch_count: usize = 0;

        fn fetch(a: Allocator, feed: Feed) !Release {
            fetch_count += 1;
            return parseFeedResponse(a, feed, body);
        }
    };
    Fake.fetch_count = 0;
    var options: CheckOptions = .{
        .release_feed_url = "https://mirror.example/latest",
        .current_version = try std.SemanticVersion.parse("1.0.0"),
    };
    const cases = [_]struct { installer: bool, zip: bool, manifest: bool }{
        .{ .installer = true, .zip = false, .manifest = false },
        .{ .installer = false, .zip = true, .manifest = true },
        .{ .installer = true, .zip = true, .manifest = true },
        .{ .installer = false, .zip = true, .manifest = false },
    };
    for (cases, 0..) |case, i| {
        options.now += throttle_seconds;
        Fake.body = try std.fmt.allocPrint(alloc,
            \\{{"tag_name":"v2.0.0","html_url":"https://mirror.example/notes","assets":[
            \\{{"name":"noctty-2.0.0-windows-{s}-setup.exe","browser_download_url":"https://mirror.example/setup?sig=transient"}},
            \\{{"name":"noctty-2.0.0-windows-{s}-portable.zip","browser_download_url":"https://mirror.example/zip?sig=transient"}},
            \\{{"name":"noctty-2.0.0-windows-{s}-portable.manifest.ps1","browser_download_url":"https://mirror.example/manifest?sig=transient"}},
            \\{{"name":"{s}","browser_download_url":"https://mirror.example/hash?sig=transient"}}]}}
        , .{
            if (case.installer) windowsInstallerArch() else "other",
            if (case.zip) windowsInstallerArch() else "other",
            if (case.manifest) windowsInstallerArch() else "other",
            windowsChecksumsAssetName(),
        });
        defer alloc.free(Fake.body);
        for ([_]bool{ false, true }) |cached| {
            var outcome = try checkLatestStableReleaseWithFetch(alloc, path, options, Fake.fetch);
            defer outcome.deinit(alloc);
            try std.testing.expectEqual(i + 1, Fake.fetch_count);
            const release = outcome.result.update_available;
            try std.testing.expectEqual(cached, release.windows_install == null);
            try std.testing.expectEqual(case.installer, release.offersDownload(.installer));
            try std.testing.expectEqual(case.zip and case.manifest, release.offersDownload(.portable));
        }
        const json = try tmp.dir.readFileAlloc(std.testing.io, "update-state.json", alloc, .limited(max_state_bytes));
        defer alloc.free(json);
        try std.testing.expect(std.mem.indexOf(u8, json, "transient") == null);
    }
}

test "cached update respects dismissal" {
    const alloc = std.testing.allocator;
    var state: State = .{
        .last_seen_version = try alloc.dupe(u8, "1.2.3"),
        .release_feed_url = try alloc.dupe(u8, "https://updates.example/latest"),
        .release_url = try alloc.dupe(u8, "https://updates.example/releases/1.2.3"),
        .dismissed_version = try alloc.dupe(u8, "1.2.3"),
    };
    defer state.deinit(alloc);

    const current = try std.SemanticVersion.parse("1.2.2");
    try std.testing.expect((try cachedAvailableRelease(alloc, &state, current, true)) == null);
}

test "cached update without download availability offers only the persisted release page" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(root);
    const path = try std.fs.path.join(alloc, &.{ root, "update-state.json" });
    defer alloc.free(path);
    const current = try std.SemanticVersion.parse("1.2.2");
    // A legacy cache, a different architecture, and invalid availability flags.
    const prefix =
        \\{"last_seen_version":"1.2.3","release_feed_url":"https://updates.example/latest","release_url":"https://updates.example/notes"
    ;
    for ([_][]const u8{
        prefix ++ "}",
        prefix ++ ",\"download_arch\":\"other\",\"installer_available\":true,\"portable_available\":true}",
        prefix ++ ",\"download_arch\":\"" ++ windows_asset_metadata.arch ++ "\",\"installer_available\":\"true\",\"portable_available\":1}",
    }) |data| {
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "update-state.json", .data = data });
        var state = try loadState(alloc, path);
        defer state.deinit(alloc);
        var release = (try cachedAvailableRelease(alloc, &state, current, true)).?;
        defer release.deinit(alloc);
        try std.testing.expectEqualStrings("https://updates.example/notes", release.release_url);
        try std.testing.expect(!release.offersDownload(.installer));
        try std.testing.expect(!release.offersDownload(.portable));
    }
}

test "dismissal only changes the displayed version on its own feed" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(root);
    const path = try std.fs.path.join(alloc, &.{ root, "update-state.json" });
    defer alloc.free(path);
    const feed = "https://updates.example/feed-b";
    var state: State = .{
        .release_feed_url = try alloc.dupe(u8, feed),
        .last_seen_version = try alloc.dupe(u8, "2.0.0"),
    };
    defer state.deinit(alloc);
    try saveState(path, &state);

    try recordDismissal(alloc, path, "2.0.0", "https://updates.example/feed-a");
    var current = try loadState(alloc, path);
    defer current.deinit(alloc);
    try std.testing.expect(current.dismissed_version == null);

    try recordDismissal(alloc, path, "2.0.0", feed);
    try recordDismissal(alloc, path, "1.9.0", feed);
    var dismissed = try loadState(alloc, path);
    defer dismissed.deinit(alloc);
    try std.testing.expectEqualStrings("2.0.0", dismissed.dismissed_version.?);
}

test "changed release feed bypasses throttle" {
    const alloc = std.testing.allocator;
    const now: i64 = 1_000_000;
    var state: State = .{
        .last_checked_at = now - 1,
        .release_feed_url = try alloc.dupe(u8, "https://updates.example/feed-a"),
        .release_url = try alloc.dupe(u8, "https://updates.example/releases/1.2.3"),
    };
    defer state.deinit(alloc);

    try std.testing.expect(!shouldCheckNetwork(&state, "https://updates.example/feed-a", now));
    try std.testing.expect(shouldCheckNetwork(&state, "https://updates.example/feed-b", now));
    const feed = state.release_feed_url.?;
    try std.testing.expect(shouldCheckNetwork(&state, feed, state.last_checked_at - 1));
    try std.testing.expect(!shouldCheckNetwork(&state, feed, state.last_checked_at));
    try std.testing.expect(!shouldCheckNetwork(&state, feed, state.last_checked_at + throttle_seconds - 1));
    try std.testing.expect(shouldCheckNetwork(&state, feed, state.last_checked_at + throttle_seconds));

    const legacy_state: State = .{ .last_checked_at = now - 1 };
    try std.testing.expect(shouldCheckNetwork(&legacy_state, "https://updates.example/feed-a", now));

    alloc.free(state.release_url.?);
    state.release_url = null;
    try std.testing.expect(shouldCheckNetwork(&state, "https://updates.example/feed-a", now));
}

// The strict rename (below Windows 1809) refuses to replace an open file
// whatever its share mode; the POSIX-semantics rename replaces one whose
// opener shares delete, as std's own opens do.
test "update state replaces a destination held open with delete sharing" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(root);
    const path = try std.fs.path.join(alloc, &.{ root, "update-state.json" });
    defer alloc.free(path);
    try saveState(path, &.{ .last_checked_at = 1 });

    const windows = std.os.windows;
    const path_w = try std.unicode.utf8ToUtf16LeAllocZ(alloc, path);
    defer alloc.free(path_w);
    const handle = win32_sys.CreateFileW(
        path_w.ptr,
        win32_types.GENERIC_READ,
        win32_types.FILE_SHARE_READ | win32_types.FILE_SHARE_WRITE | win32_types.FILE_SHARE_DELETE,
        null,
        win32_types.OPEN_EXISTING,
        win32_types.FILE_ATTRIBUTE_NORMAL,
        null,
    );
    try std.testing.expect(handle != windows.INVALID_HANDLE_VALUE);
    defer windows.CloseHandle(handle);

    try saveState(path, &.{ .last_checked_at = 2 });
    var state = try loadState(alloc, path);
    defer state.deinit(alloc);
    try std.testing.expectEqual(@as(i64, 2), state.last_checked_at);
}

test "state persists staged windows install metadata with escaped path" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(tmp_path);
    const state_path = try std.fs.path.join(alloc, &.{ tmp_path, "noctty-test", "update-state.json" });
    defer alloc.free(state_path);

    var state: State = .{
        .last_checked_at = 123,
        .last_seen_version = try alloc.dupe(u8, "1.3.100"),
        .release_feed_url = try alloc.dupe(u8, "https://updates.example/latest?channel=\"stable\""),
        .release_url = try alloc.dupe(u8, "https://updates.example/releases/1.3.100"),
        .staged_version = try alloc.dupe(u8, "1.3.101"),
        .staged_kind = .installer,
        .staged_installer_path = try alloc.dupe(u8, "C:\\Users\\Aman\\updates\\noctty-1.3.101-windows-x64-setup.exe"),
        .staged_sha256 = try alloc.dupe(u8, "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff"),
        .staged_feed_url = try alloc.dupe(u8, "https://updates.example/latest?channel=\"stable\""),
        .staged_at = 456,
        .apply_requested_at = 789,
    };
    defer state.deinit(alloc);

    try saveState(state_path, &state);
    var loaded = try loadState(alloc, state_path);
    defer loaded.deinit(alloc);

    try std.testing.expectEqual(@as(i64, 123), loaded.last_checked_at);
    try std.testing.expectEqual(@as(i64, 456), loaded.staged_at);
    try std.testing.expectEqual(@as(i64, 789), loaded.apply_requested_at);
    try std.testing.expectEqualStrings(state.release_feed_url.?, loaded.release_feed_url.?);
    try std.testing.expectEqualStrings(state.release_url.?, loaded.release_url.?);
    try std.testing.expectEqualStrings("1.3.101", loaded.staged_version.?);
    try std.testing.expectEqual(portable_apply.StagedKind.installer, loaded.staged_kind.?);
    try std.testing.expectEqualStrings(state.staged_installer_path.?, loaded.staged_installer_path.?);
    try std.testing.expectEqualStrings(state.staged_sha256.?, loaded.staged_sha256.?);
    try std.testing.expectEqualStrings(state.staged_feed_url.?, loaded.staged_feed_url.?);
}

test "staged install without a recorded feed is attributed to the default feed" {
    const alloc = std.testing.allocator;
    var legacy: State = .{
        .staged_version = try alloc.dupe(u8, "1.3.101"),
    };
    defer legacy.deinit(alloc);
    try std.testing.expectEqualStrings(latest_stable_api_url, legacy.stagedFeedUrl());

    var bound: State = .{
        .staged_version = try alloc.dupe(u8, "1.3.101"),
        .staged_feed_url = try alloc.dupe(u8, "https://updates.example/feed-b"),
    };
    defer bound.deinit(alloc);
    try std.testing.expectEqualStrings("https://updates.example/feed-b", bound.stagedFeedUrl());
}

test "legacy dismissal and staged metadata belong only to the default feed" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(root);
    const path = try std.fs.path.join(alloc, &.{ root, "update-state.json" });
    defer alloc.free(path);
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "update-state.json",
        .data =
        \\{"last_seen_version":"2.0.0","dismissed_version":"2.0.0","staged_version":"2.0.0","staged_kind":"installer"}
        ,
    });
    var legacy = try loadState(alloc, path);
    defer legacy.deinit(alloc);
    try std.testing.expect(!try invalidateForeignFeedState(alloc, path, &legacy, latest_stable_api_url));
    try std.testing.expect(legacy.dismissed_version != null and legacy.staged_version != null);

    const Fake = struct {
        fn fetch(a: Allocator, feed: Feed) !Release {
            return parseFeedResponse(a, feed,
                \\{"tag_name":"v2.0.0","html_url":"https://mirror.example/notes"}
            );
        }
    };
    var outcome = try checkLatestStableReleaseWithFetch(alloc, path, .{
        .current_version = try std.SemanticVersion.parse("1.0.0"),
        .release_feed_url = "https://mirror.example/latest",
    }, Fake.fetch);
    defer outcome.deinit(alloc);
    try std.testing.expect(outcome.feed_state_invalidated);
    try std.testing.expect(outcome.result == .update_available);
    var saved = try loadState(alloc, path);
    defer saved.deinit(alloc);
    try std.testing.expect(saved.staged_version == null and saved.staged_kind == null);
    try std.testing.expect(saved.dismissed_version == null);
}

test "changing the feed discards the previous feed's staged install and notice state" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(tmp_path);
    const state_path = try std.fs.path.join(alloc, &.{ tmp_path, "noctty-test", "update-state.json" });
    defer alloc.free(state_path);
    const installer_path = try std.fs.path.join(alloc, &.{ tmp_path, "staged-installer.exe" });
    defer alloc.free(installer_path);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "staged-installer.exe", .data = "not a real installer" });

    var state: State = .{
        .last_checked_at = 123,
        .last_seen_version = try alloc.dupe(u8, "1.3.101"),
        .release_feed_url = try alloc.dupe(u8, "https://updates.example/feed-a"),
        .release_url = try alloc.dupe(u8, "https://updates.example/releases/1.3.101"),
        .downloads = .{ .installer = true, .portable = true },
        .dismissed_version = try alloc.dupe(u8, "1.3.101"),
        .staged_version = try alloc.dupe(u8, "1.3.101"),
        .staged_installer_path = try alloc.dupe(u8, installer_path),
        .staged_sha256 = try alloc.dupe(u8, "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff"),
        .staged_feed_url = try alloc.dupe(u8, "https://updates.example/feed-a"),
        .staged_at = 456,
        .apply_requested_at = 789,
    };
    defer state.deinit(alloc);

    // Same feed: nothing is touched.
    try std.testing.expect(!try invalidateForeignFeedState(
        alloc,
        state_path,
        &state,
        "https://updates.example/feed-a",
    ));
    try std.testing.expect(state.staged_version != null);

    // Different feed: the staged install, the dismissal, and the cached
    // release all belonged to feed A and are dropped.
    try std.testing.expect(try invalidateForeignFeedState(
        alloc,
        state_path,
        &state,
        "https://updates.example/feed-b",
    ));
    try std.testing.expect(state.staged_version == null);
    try std.testing.expect(state.staged_installer_path == null);
    try std.testing.expect(state.staged_sha256 == null);
    try std.testing.expect(state.staged_feed_url == null);
    try std.testing.expectEqual(@as(i64, 0), state.staged_at);
    try std.testing.expectEqual(@as(i64, 0), state.apply_requested_at);
    try std.testing.expect(state.dismissed_version == null);
    try std.testing.expect(state.last_seen_version == null);
    try std.testing.expect(state.release_url == null);
    // Even an absolute path in old state does not authorize deletion.
    try tmp.dir.access(std.testing.io, "staged-installer.exe", .{});

    // It was persisted, not just cleared in memory.
    var loaded = try loadState(alloc, state_path);
    defer loaded.deinit(alloc);
    try std.testing.expect(loaded.staged_version == null);
    try std.testing.expect(loaded.dismissed_version == null);
    try std.testing.expect(!loaded.downloads.installer and !loaded.downloads.portable);

    // Idempotent: a second pass has nothing left to discard.
    try std.testing.expect(!try invalidateForeignFeedState(
        alloc,
        state_path,
        &state,
        "https://updates.example/feed-b",
    ));
}

test "staged install from another feed is refused at apply time" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(tmp_path);
    const state_path = try std.fs.path.join(alloc, &.{ tmp_path, "noctty-test", "update-state.json" });
    defer alloc.free(state_path);

    var state: State = .{
        .staged_version = try alloc.dupe(u8, "1.3.101"),
        .staged_installer_path = try alloc.dupe(u8, "C:\\updates\\noctty-setup.exe"),
        .staged_sha256 = try alloc.dupe(u8, "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff"),
        .staged_feed_url = try alloc.dupe(u8, "https://updates.example/feed-a"),
    };
    defer state.deinit(alloc);
    try saveState(state_path, &state);

    try std.testing.expectError(
        error.StagedInstallFeedMismatch,
        verifyStagedWindowsInstall(alloc, state_path, "https://updates.example/feed-b", .installer),
    );
}

test "state loader ignores retired portable watcher fields" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(root);
    const state_path = try std.fs.path.join(alloc, &.{ root, "update-state.json" });
    defer alloc.free(state_path);
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "update-state.json",
        .data =
        \\{"last_checked_at":123,"portable_watcher_pid":4242,"portable_watcher_started_at":123456789}
        ,
    });

    var state = try loadState(alloc, state_path);
    defer state.deinit(alloc);
    try std.testing.expectEqual(@as(i64, 123), state.last_checked_at);
    try saveState(state_path, &state);
    const saved = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, state_path, alloc, .limited(16 * 1024));
    defer alloc.free(saved);
    try std.testing.expect(std.mem.indexOf(u8, saved, "portable_watcher") == null);
}

test "record staged apply request requires staged installer metadata" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(tmp_path);
    const state_path = try std.fs.path.join(alloc, &.{ tmp_path, "noctty-test", "update-state.json" });
    defer alloc.free(state_path);

    var state: State = .{
        .last_seen_version = try alloc.dupe(u8, "1.3.101"),
    };
    defer state.deinit(alloc);
    try saveState(state_path, &state);

    try std.testing.expectError(
        error.NoStagedWindowsInstall,
        recordStagedApplyRequested(alloc, state_path, 123),
    );
}

test "record staged apply request persists timestamp" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(tmp_path);
    const state_path = try std.fs.path.join(alloc, &.{ tmp_path, "noctty-test", "update-state.json" });
    defer alloc.free(state_path);

    var state: State = .{
        .staged_version = try alloc.dupe(u8, "1.3.101"),
        .staged_kind = .installer,
        .staged_installer_path = try alloc.dupe(u8, "C:\\Users\\Aman\\updates\\noctty-1.3.101-windows-x64-setup.exe"),
        .staged_sha256 = try alloc.dupe(u8, "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff"),
    };
    defer state.deinit(alloc);
    try saveState(state_path, &state);

    try recordStagedApplyRequested(alloc, state_path, 1234);

    var loaded = try loadState(alloc, state_path);
    defer loaded.deinit(alloc);
    try std.testing.expectEqual(@as(i64, 1234), loaded.apply_requested_at);
}

test "a start after an install that did not replace the build reports it once, with the log" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(root);
    const state_path = try std.fs.path.join(alloc, &.{ root, "update-state.json" });
    defer alloc.free(state_path);
    const installer_path = try std.fs.path.join(alloc, &.{ root, "updates", "1.3.101", "setup.exe" });
    defer alloc.free(installer_path);
    const log_path = try applyLogPathAlloc(alloc, installer_path);
    defer alloc.free(log_path);
    try std.testing.expect(std.mem.endsWith(u8, log_path, "1.3.101\\logs\\apply.log"));

    const old_build: std.SemanticVersion = .{ .major = 1, .minor = 3, .patch = 100 };
    const staged_build: std.SemanticVersion = .{ .major = 1, .minor = 3, .patch = 101 };
    var state: State = .{
        .staged_version = try alloc.dupe(u8, "1.3.101"),
        .staged_kind = .installer,
        .staged_installer_path = try alloc.dupe(u8, installer_path),
        .staged_sha256 = try alloc.dupe(u8, "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff"),
    };
    defer state.deinit(alloc);
    try saveState(state_path, &state);

    // No request recorded: nothing to say, nothing written.
    try std.testing.expectEqual(@as(?[]u8, null), try takeFailedInstallerApply(alloc, state_path, old_build));

    // The installer ran and left no log.
    try recordStagedApplyRequested(alloc, state_path, 1_000_000);
    const no_log = (try takeFailedInstallerApply(alloc, state_path, old_build)).?;
    defer alloc.free(no_log);
    try std.testing.expect(std.mem.indexOf(u8, no_log, "noctty 1.3.101 did not finish installing") != null);
    try std.testing.expect(std.mem.indexOf(u8, no_log, "left no log") != null);

    // Said once, and the staged installer stays so Install is offered again.
    var loaded = try loadState(alloc, state_path);
    defer loaded.deinit(alloc);
    try std.testing.expectEqual(@as(i64, 0), loaded.apply_requested_at);
    try std.testing.expectEqualStrings("1.3.101", loaded.staged_version.?);
    try std.testing.expectEqual(@as(?[]u8, null), try takeFailedInstallerApply(alloc, state_path, old_build));

    // With a log, the message names it.
    try tmp.dir.createDirPath(std.testing.io, "updates/1.3.101/logs");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "updates/1.3.101/logs/apply.log", .data = "setup log" });
    try recordStagedApplyRequested(alloc, state_path, 1_000_000);
    const with_log = (try takeFailedInstallerApply(alloc, state_path, old_build)).?;
    defer alloc.free(with_log);
    try std.testing.expect(std.mem.indexOf(u8, with_log, log_path) != null);

    // A build that is the staged version or newer means Setup worked. The
    // request is cleared without a message.
    for ([_]std.SemanticVersion{ staged_build, .{ .major = 1, .minor = 4, .patch = 0 } }) |running| {
        try recordStagedApplyRequested(alloc, state_path, 1_000_000);
        try std.testing.expectEqual(@as(?[]u8, null), try takeFailedInstallerApply(alloc, state_path, running));
        var after = try loadState(alloc, state_path);
        defer after.deinit(alloc);
        try std.testing.expectEqual(@as(i64, 0), after.apply_requested_at);
    }
}

test "a start while Setup is still running leaves the request for a later start" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(root);
    const state_path = try std.fs.path.join(alloc, &.{ root, "update-state.json" });
    defer alloc.free(state_path);
    try tmp.dir.createDirPath(std.testing.io, "updates/1.3.101");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "updates/1.3.101/setup.exe", .data = "setup" });
    const installer_path = try std.fs.path.join(alloc, &.{ root, "updates", "1.3.101", "setup.exe" });
    defer alloc.free(installer_path);
    var state: State = .{
        .staged_version = try alloc.dupe(u8, "1.3.101"),
        .staged_kind = .installer,
        .staged_installer_path = try alloc.dupe(u8, installer_path),
        .staged_sha256 = try alloc.dupe(u8, "00"),
        .apply_requested_at = 1_000_000,
    };
    defer state.deinit(alloc);
    try saveState(state_path, &state);
    const old_build: std.SemanticVersion = .{ .major = 1, .minor = 3, .patch = 100 };

    // A running image refuses write access, which the updater's own locked
    // open of the staged installer (read-only share) reproduces: the probe
    // sees a sharing violation.
    {
        var running = try openLockedInstaller(installer_path);
        defer running.close(std.testing.io);
        try std.testing.expect(installerImageInUse(installer_path));
        try std.testing.expectEqual(@as(?[]u8, null), try takeFailedInstallerApply(alloc, state_path, old_build));
        var loaded = try loadState(alloc, state_path);
        defer loaded.deinit(alloc);
        try std.testing.expectEqual(@as(i64, 1_000_000), loaded.apply_requested_at);
    }

    // Once it has exited, the same start reports the failure.
    try std.testing.expect(!installerImageInUse(installer_path));
    const message = (try takeFailedInstallerApply(alloc, state_path, old_build)).?;
    defer alloc.free(message);
    try std.testing.expect(std.mem.indexOf(u8, message, "did not finish installing") != null);
}

test "held file: the installer probe answers at once for a held or pending-delete installer (re-check item 34)" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(root);
    const installer_path = try std.fs.path.join(alloc, &.{ root, "setup.exe" });
    defer alloc.free(installer_path);

    // A holder that refuses writes, as a running image does, and a file left
    // pending delete both read as in use at once, so a start neither waits
    // nor reports a Setup that may still run; a later start decides.
    for ([_]win32_sys.HeldFile.Kind{ .deny_write, .delete_pending }) |kind| {
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "setup.exe", .data = "setup" });
        const held = try win32_sys.HeldFile.hold(installer_path, kind);
        defer held.release();
        const start = win32_sys.HeldFile.now();
        try std.testing.expect(installerImageInUse(installer_path));
        const ms = win32_sys.HeldFile.msSince(start);
        std.debug.print("held file: installer probe against {t}: in use after {d} ms\n", .{ kind, ms });
        try std.testing.expect(ms < win32_sys.HeldFile.once_bound_ms);
    }
    // The pending delete finished with its last handle: nothing is there.
    try std.testing.expect(!installerImageInUse(installer_path));
}

test "a staged installer reads as running only while a process runs from it" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(root);
    const state_path = try std.fs.path.join(alloc, &.{ root, "update-state.json" });
    defer alloc.free(state_path);

    // No stage directory.
    try std.testing.expect(!stagedInstallerRunning(alloc, state_path));

    const name = "noctty-1.3.200-windows-x64-setup.exe";
    try tmp.dir.createDirPath(std.testing.io, "updates/1.3.200/backup");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "updates/1.3.200/" ++ name, .data = "setup" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "updates/1.3.200/noctty-1.3.200-windows-x64-portable.zip", .data = "zip" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "updates/1.3.200/backup/noctty.exe", .data = "old" });
    const installer_path = try std.fs.path.join(alloc, &.{ root, "updates", "1.3.200", name });
    defer alloc.free(installer_path);
    try std.testing.expect(!stagedInstallerRunning(alloc, state_path));

    // The updater's own verification open (shared reads only), held by any
    // noctty's update check while it hashes and checks the signature, refuses
    // write access as a running image does. No process runs from the file,
    // so it is not an Install, and an external upgrade's restart stays.
    inline for (.{ name, "noctty-1.3.200-windows-x64-portable.zip", "backup\\noctty.exe" }) |other| {
        const other_path = try std.fs.path.join(alloc, &.{ root, "updates", "1.3.200", other });
        defer alloc.free(other_path);
        var held = try openLockedInstaller(other_path);
        defer held.close(std.testing.io);
        try std.testing.expect(installerImageInUse(other_path));
        try std.testing.expect(!stagedInstallerRunning(alloc, state_path));
    }

    // Nor is a read-only leftover.
    {
        var file = try std.Io.Dir.openFileAbsolute(std.testing.io, installer_path, .{ .mode = .read_write });
        defer file.close(std.testing.io);
        try file.setPermissions(std.testing.io, @fromBackingInt(win32_types.FILE_ATTRIBUTE_READONLY));
        defer file.setPermissions(std.testing.io, @fromBackingInt(win32_types.FILE_ATTRIBUTE_NORMAL)) catch {};
        try std.testing.expect(installerImageInUse(installer_path));
        try std.testing.expect(!stagedInstallerRunning(alloc, state_path));
    }

    // A running process is: this test runner, whose image sits at
    // <dir>\<subdir>\<name>.exe, the shape of updates\<version>\setup.exe.
    // Its attributes and the state record play no part.
    const self_exe = try std.process.executablePathAlloc(std.testing.io, alloc);
    defer alloc.free(self_exe);
    const self_dir = std.fs.path.dirname(self_exe).?;
    try std.testing.expect(processRunsFromStage(alloc, std.fs.path.dirname(self_dir).?));
    // One level off is not.
    try std.testing.expect(!processRunsFromStage(alloc, self_dir));
}

/// For tests: a stage in the temp folder whose state folder has an 8.3 alias,
/// with a copy of the system's cmd.exe as its Setup, and both spellings of
/// each path. In the temp folder because the checkout's drive may make no 8.3
/// names (a ReFS Dev Drive, a CI work volume); null where the temp volume
/// makes none either.
const StagedSetupFixture = struct {
    tmp: internal_os.TempDir,
    /// `realPathFileAlloc`'s, with its sentinel: freed at its own length.
    state_long: [:0]u8,
    state_short: []u8,
    image_long: []u8,
    image_short: []u8,

    fn init(alloc: Allocator) !?StagedSetupFixture {
        const io = std.testing.io;
        var tmp = try internal_os.TempDir.init();
        errdefer tmp.deinit();
        const state = "noctty state folder";
        const version = "1.3.200 staged version";
        const name = "noctty staged setup.exe";
        try tmp.dir.createDirPath(io, state ++ "\\updates\\" ++ version);
        const state_long = try tmp.dir.realPathFileAlloc(io, state, alloc);
        errdefer alloc.free(state_long);
        const image_long = try std.fs.path.join(alloc, &.{ state_long, "updates", version, name });
        errdefer alloc.free(image_long);
        // A real image, never run: the system's cmd.exe, copied into the stage.
        var system_w: [std.os.windows.PATH_MAX_WIDE]u16 = undefined;
        const system_len = win32_sys.GetSystemDirectoryW(&system_w, system_w.len);
        if (system_len == 0 or system_len >= system_w.len) return error.Unexpected;
        const system = try std.unicode.wtf16LeToWtf8Alloc(alloc, system_w[0..system_len]);
        defer alloc.free(system);
        const cmd = try std.fs.path.join(alloc, &.{ system, "cmd.exe" });
        defer alloc.free(cmd);
        try std.Io.Dir.copyFileAbsolute(cmd, image_long, io, .{});
        const state_short = try testShortPath(alloc, state_long);
        errdefer alloc.free(state_short);
        const image_short = try testShortPath(alloc, image_long);
        errdefer alloc.free(image_short);
        if (std.mem.eql(u8, state_short, state_long)) {
            std.log.warn("no 8.3 alias for the fixture; 8.3 names are off on this volume", .{});
            alloc.free(image_short);
            alloc.free(state_short);
            alloc.free(image_long);
            alloc.free(state_long);
            tmp.deinit();
            return null;
        }
        return .{ .tmp = tmp, .state_long = state_long, .state_short = state_short, .image_long = image_long, .image_short = image_short };
    }

    fn deinit(self: *StagedSetupFixture, alloc: Allocator) void {
        alloc.free(self.image_short);
        alloc.free(self.image_long);
        alloc.free(self.state_short);
        alloc.free(self.state_long);
        self.tmp.deinit();
    }

    /// Setup started from `image`: suspended and detached, so it never runs.
    /// End it with `endSetup` before the fixture goes.
    fn startSetup(alloc: Allocator, image: []const u8) !internal_os.windows.PROCESS_INFORMATION {
        const image_w = try std.unicode.wtf8ToWtf16LeAllocZ(alloc, image);
        defer alloc.free(image_w);
        var startup = std.mem.zeroes(std.os.windows.STARTUPINFOW);
        startup.cb = @sizeOf(std.os.windows.STARTUPINFOW);
        var process: internal_os.windows.PROCESS_INFORMATION = undefined;
        if (internal_os.windows_ext.CreateProcessW(image_w, null, null, null, 0, .{ .detached_process = true, .create_suspended = true }, null, null, &startup, &process) == 0)
            return error.Unexpected;
        return process;
    }

    fn endSetup(process: internal_os.windows.PROCESS_INFORMATION) void {
        _ = win32_sys.TerminateProcess(process.hProcess, 1);
        _ = win32_sys.WaitForSingleObject(process.hProcess, 10_000);
        std.os.windows.CloseHandle(process.hThread);
        std.os.windows.CloseHandle(process.hProcess);
    }
};

/// For tests: whether a Setup started from `image` reads as running through
/// the state path in `state_dir`'s spelling, and not before it starts.
/// `string_match`: whether the fast string compare (`isStagedImage`) alone
/// finds it, read from the stage's final path and the started process's own
/// image name (council U4): in a mixed spelling it must miss, so the find is
/// the identity fallback's.
fn expectStagedSetupFound(alloc: Allocator, state_dir: []const u8, image: []const u8, string_match: bool) !void {
    const io = std.testing.io;
    const state_path = try std.fs.path.join(alloc, &.{ state_dir, "update-state.json" });
    defer alloc.free(state_path);
    try std.testing.expect(!stagedInstallerRunning(alloc, state_path));
    const process = try StagedSetupFixture.startSetup(alloc, image);
    defer StagedSetupFixture.endSetup(process);
    {
        const updates_dir = try std.fs.path.join(alloc, &.{ state_dir, "updates" });
        defer alloc.free(updates_dir);
        var dir = try std.Io.Dir.openDirAbsolute(io, updates_dir, .{});
        defer dir.close(io);
        const final_buf = try alloc.alloc(u16, std.os.windows.PATH_MAX_WIDE);
        defer alloc.free(final_buf);
        const final = try win32_sys.getFinalPathNameByHandle(dir.handle, final_buf);
        const image_buf = try alloc.alloc(u16, std.os.windows.PATH_MAX_WIDE);
        defer alloc.free(image_buf);
        var image_len: u32 = @intCast(image_buf.len);
        if (QueryFullProcessImageNameW(process.hProcess, 0, image_buf.ptr, &image_len) == 0) return error.Unexpected;
        try std.testing.expectEqual(string_match, isStagedImage(final, image_buf[0..image_len]));
    }
    try std.testing.expect(stagedInstallerRunning(alloc, state_path));
}

test "a staged Setup started by the stage's 8.3 spelling reads as running (council P1)" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var fixture = (try StagedSetupFixture.init(alloc)) orelse return error.SkipZigTest;
    defer fixture.deinit(alloc);
    // Setup started by the stage's short spelling, as a short-spelled state
    // path launches it. Since T3's identity fallback this checks the scan as
    // a whole, string match and fallback; S1's flag on its own is guarded by
    // win32/sys.zig's 8.3 test, and the string match here by U4's
    // `string_match` (council U4, Opus's nit).
    try expectStagedSetupFound(alloc, fixture.state_short, fixture.image_short, true);
}

test "a staged Setup and its stage spelled differently are matched by the folder's identity (council T3)" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var fixture = (try StagedSetupFixture.init(alloc)) orelse return error.SkipZigTest;
    defer fixture.deinit(alloc);
    // The stage queried by its 8.3 alias, Setup started by the long spelling.
    try expectStagedSetupFound(alloc, fixture.state_short, fixture.image_long, false);
    // The stage queried by its long spelling, Setup started by the alias.
    try expectStagedSetupFound(alloc, fixture.state_long, fixture.image_short, false);
    // The long spelling both ways.
    try expectStagedSetupFound(alloc, fixture.state_long, fixture.image_long, true);
}

/// For tests: `long` as GetShortPathNameW spells it, every component that has
/// an 8.3 alias shortened.
fn testShortPath(alloc: Allocator, long: []const u8) ![]u8 {
    const long_w = try std.unicode.wtf8ToWtf16LeAllocZ(alloc, long);
    defer alloc.free(long_w);
    var short_w: [std.os.windows.PATH_MAX_WIDE]u16 = undefined;
    const len = win32_sys.GetShortPathNameW(long_w.ptr, &short_w, short_w.len);
    if (len == 0 or len >= short_w.len) return error.Unexpected;
    return std.unicode.wtf16LeToWtf8Alloc(alloc, short_w[0..len]);
}

test "a running staged Setup stays found after another feed's check drops the staged record" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(root);
    const state_path = try std.fs.path.join(alloc, &.{ root, "update-state.json" });
    defer alloc.free(state_path);
    try tmp.dir.createDirPath(std.testing.io, "updates/1.3.200");
    const setup_path = try std.fs.path.join(alloc, &.{ root, "updates", "1.3.200", "noctty-1.3.200-windows-x64-setup.exe" });
    defer alloc.free(setup_path);
    // The stand-in Setup: a copy of ping.exe, started with no console window.
    const system_root = try update_util.processEnviron().getAlloc(alloc, "SystemRoot");
    defer alloc.free(system_root);
    const ping = try std.fs.path.join(alloc, &.{ system_root, "System32", "PING.EXE" });
    defer alloc.free(ping);
    try std.Io.Dir.copyFileAbsolute(ping, setup_path, std.testing.io, .{});

    var state: State = .{
        .release_feed_url = try alloc.dupe(u8, "https://updates.example/feed-a"),
        .staged_version = try alloc.dupe(u8, "1.3.200"),
        .staged_kind = .installer,
        .staged_installer_path = try alloc.dupe(u8, setup_path),
        .staged_sha256 = try alloc.dupe(u8, "00"),
        .staged_feed_url = try alloc.dupe(u8, "https://updates.example/feed-a"),
    };
    defer state.deinit(alloc);
    try saveState(state_path, &state);
    try std.testing.expect(!stagedInstallerRunning(alloc, state_path));

    var setup = try std.process.spawn(std.testing.io, .{
        .argv = &.{ setup_path, "-n", "60", "127.0.0.1" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .create_no_window = true,
    });
    var running = true;
    defer if (running) {
        setup.kill(std.testing.io);
    };
    try std.testing.expect(stagedInstallerRunning(alloc, state_path));

    // An update check from another noctty with another feed drops the staged
    // record; it cannot delete the running image, and Setup still runs.
    try std.testing.expect(try invalidateForeignFeedState(alloc, state_path, &state, "https://updates.example/feed-b"));
    {
        var loaded = try loadState(alloc, state_path);
        defer loaded.deinit(alloc);
        try std.testing.expect(loaded.staged_kind == null);
        try std.testing.expect(loaded.staged_installer_path == null);
    }
    try std.Io.Dir.accessAbsolute(std.testing.io, setup_path, .{});
    try std.testing.expect(stagedInstallerRunning(alloc, state_path));

    setup.kill(std.testing.io);
    running = false;
    try std.testing.expect(!stagedInstallerRunning(alloc, state_path));
}

test "a staged installer image is an exe directly inside a version directory" {
    @setEvalBranchQuota(10_000);
    const w = std.unicode.utf8ToUtf16LeStringLiteral;
    const updates = w("C:\\L\\noctty\\updates");
    try std.testing.expect(isStagedImage(updates, w("C:\\L\\noctty\\updates\\1.3.200\\setup.exe")));
    try std.testing.expect(isStagedImage(updates, w("c:\\l\\NOCTTY\\UPDATES\\1.3.200\\SETUP.EXE")));
    try std.testing.expect(isStagedImage(updates, w("C:\\L\\noctty\\updates\\1.3.200\\helper.exe")));
    try std.testing.expect(!isStagedImage(updates, w("C:\\L\\noctty\\updates\\1.3.200\\payload\\noctty\\a.exe")));
    try std.testing.expect(!isStagedImage(updates, w("C:\\L\\noctty\\updates\\1.3.200\\backup\\noctty.exe")));
    try std.testing.expect(!isStagedImage(updates, w("C:\\L\\noctty\\updates\\setup.exe")));
    try std.testing.expect(!isStagedImage(updates, w("C:\\L\\noctty\\updates\\\\setup.exe")));
    try std.testing.expect(!isStagedImage(updates, w("C:\\L\\noctty\\updates\\1.3.200\\setup.zip")));
    try std.testing.expect(!isStagedImage(updates, w("C:\\L\\noctty\\updates\\1.3.200\\.exe")));
    try std.testing.expect(!isStagedImage(updates, w("C:\\L\\noctty\\updates-old\\1\\setup.exe")));
    try std.testing.expect(!isStagedImage(updates, w("C:\\L\\Temp\\WinGet\\setup.exe")));
    try std.testing.expect(!isStagedImage(updates, w("C:\\Program Files\\noctty\\noctty.exe")));
}

test "a start leaves a portable apply request to the portable recovery" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(root);
    const state_path = try std.fs.path.join(alloc, &.{ root, "update-state.json" });
    defer alloc.free(state_path);

    var state: State = .{
        .staged_version = try alloc.dupe(u8, "1.3.101"),
        .staged_kind = .portable,
        .staged_sha256 = try alloc.dupe(u8, "00"),
        .apply_requested_at = 1,
        .portable_apply_phase = .pending,
    };
    defer state.deinit(alloc);
    try saveState(state_path, &state);
    try std.testing.expectEqual(
        @as(?[]u8, null),
        try takeFailedInstallerApply(alloc, state_path, .{ .major = 1, .minor = 3, .patch = 100 }),
    );
    var loaded = try loadState(alloc, state_path);
    defer loaded.deinit(alloc);
    try std.testing.expectEqual(@as(i64, 1), loaded.apply_requested_at);
}

test "portable update rejects persisted paths outside its stage" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(root);
    const state_path = try std.fs.path.join(alloc, &.{ root, "update-state.json" });
    defer alloc.free(state_path);
    const stage_dir = try std.fs.path.join(alloc, &.{ root, "updates", "1.3.200" });
    defer alloc.free(stage_dir);
    const artifact_name = try std.fmt.allocPrint(
        alloc,
        "noctty-1.3.200-windows-{s}-portable.zip",
        .{windowsInstallerArch()},
    );
    defer alloc.free(artifact_name);

    var state: State = .{
        .staged_version = try alloc.dupe(u8, "1.3.200"),
        .staged_kind = .portable,
        .staged_portable_path = try std.fs.path.join(alloc, &.{ stage_dir, artifact_name }),
        .staged_payload_path = try std.fs.path.join(alloc, &.{ stage_dir, "payload", "noctty" }),
        .staged_sha256 = try alloc.dupe(u8, "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff"),
        .portable_backup_path = try std.fs.path.join(alloc, &.{ root, "unrelated-user-data" }),
    };
    defer state.deinit(alloc);

    try std.testing.expectError(
        error.InvalidPortableUpdatePath,
        portableStageLayout(alloc, state_path, &state),
    );
}

test "portable update ZIP preflight binds EOCD to archive end" {
    const alloc = std.testing.allocator;
    const name = "noctty/";
    const central_len = 46 + name.len;
    var archive: [central_len + 22]u8 = @splat(0);
    std.mem.writeInt(u32, archive[0..4], 0x02014b50, .little);
    std.mem.writeInt(u16, archive[28..30], name.len, .little);
    @memcpy(archive[46..central_len], name);
    std.mem.writeInt(u32, archive[central_len..][0..4], 0x06054b50, .little);
    std.mem.writeInt(u16, archive[central_len + 8 ..][0..2], 1, .little);
    std.mem.writeInt(u16, archive[central_len + 10 ..][0..2], 1, .little);
    std.mem.writeInt(u32, archive[central_len + 12 ..][0..4], central_len, .little);
    std.mem.writeInt(u32, archive[central_len + 16 ..][0..4], 0, .little);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "valid.zip", .data = &archive });
    const valid_path = try tmp.dir.realPathFileAlloc(std.testing.io, "valid.zip", alloc);
    defer alloc.free(valid_path);
    try validatePortableZipEntries(alloc, valid_path);

    var with_trailing_byte: [archive.len + 1]u8 = undefined;
    @memcpy(with_trailing_byte[0..archive.len], &archive);
    with_trailing_byte[archive.len] = 0;
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "trailing.zip", .data = &with_trailing_byte });
    const trailing_path = try tmp.dir.realPathFileAlloc(std.testing.io, "trailing.zip", alloc);
    defer alloc.free(trailing_path);
    try std.testing.expectError(
        error.InvalidPortableArchive,
        validatePortableZipEntries(alloc, trailing_path),
    );
}

const TestZipEntry = struct {
    name: []const u8,
    method: std.zip.CompressionMethod = .store,
    /// What the archive holds for the entry: raw DEFLATE for `.deflate`.
    data: []const u8,
    /// What the entry decodes to; the CRC-32 and sizes derive from it and
    /// `data` unless overridden below.
    contents: []const u8,
    crc32: ?u32 = null,
    compressed_size: ?u32 = null,
    /// The local header's extra area; the central directory record has none.
    local_extra: []const u8 = "",
};

fn testZipLocalHeader(entry: TestZipEntry) std.zip.LocalFileHeader {
    return .{
        .signature = std.zip.local_file_header_sig,
        .version_needed_to_extract = 20,
        .flags = @bitCast(@as(u16, 0)),
        .compression_method = entry.method,
        .last_modification_time = 0,
        .last_modification_date = 0x21, // 1980-01-01
        .crc32 = entry.crc32 orelse std.hash.Crc32.hash(entry.contents),
        .compressed_size = entry.compressed_size orelse @intCast(entry.data.len),
        .uncompressed_size = @intCast(entry.contents.len),
        .filename_len = @intCast(entry.name.len),
        .extra_len = @intCast(entry.local_extra.len),
    };
}

fn writeTestPortableZip(alloc: Allocator, dir: std.Io.Dir, sub_path: []const u8, entries: []const TestZipEntry) !void {
    var zip: std.Io.Writer.Allocating = .init(alloc);
    defer zip.deinit();
    const offsets = try alloc.alloc(u32, entries.len);
    defer alloc.free(offsets);
    for (entries, offsets) |entry, *offset| {
        offset.* = @intCast(zip.written().len);
        try zip.writer.writeStruct(testZipLocalHeader(entry), .little);
        try zip.writer.writeAll(entry.name);
        try zip.writer.writeAll(entry.local_extra);
        try zip.writer.writeAll(entry.data);
    }
    const directory_offset = zip.written().len;
    for (entries, offsets) |entry, offset| {
        try zip.writer.writeStruct(testZipCentralHeader(testZipLocalHeader(entry), offset), .little);
        try zip.writer.writeAll(entry.name);
    }
    try zip.writer.writeStruct(testZipEndRecord(entries.len, directory_offset, zip.written().len - directory_offset, 0), .little);
    try dir.writeFile(std.testing.io, .{ .sub_path = sub_path, .data = zip.written() });
}

fn testZipCentralHeader(local: std.zip.LocalFileHeader, local_offset: usize) std.zip.CentralDirectoryFileHeader {
    return .{
        .signature = std.zip.central_file_header_sig,
        .version_made_by = 20,
        .version_needed_to_extract = local.version_needed_to_extract,
        .flags = local.flags,
        .compression_method = local.compression_method,
        .last_modification_time = local.last_modification_time,
        .last_modification_date = local.last_modification_date,
        .crc32 = local.crc32,
        .compressed_size = local.compressed_size,
        .uncompressed_size = local.uncompressed_size,
        .filename_len = local.filename_len,
        .extra_len = 0,
        .comment_len = 0,
        .disk_number = 0,
        .internal_file_attributes = 0,
        .external_file_attributes = 0,
        .local_file_header_offset = @intCast(local_offset),
    };
}

fn testZipEndRecord(count: usize, directory_offset: usize, directory_len: usize, comment_len: usize) std.zip.EndRecord {
    return .{
        .signature = std.zip.end_record_sig,
        .disk_number = 0,
        .central_directory_disk_number = 0,
        .record_count_disk = @intCast(count),
        .record_count_total = @intCast(count),
        .central_directory_size = @intCast(directory_len),
        .central_directory_offset = @intCast(directory_offset),
        .comment_len = @intCast(comment_len),
    };
}

/// Validate and extract `sub_path` into a fresh `out` directory beside it.
fn extractTestPortableZip(alloc: Allocator, dir: std.Io.Dir, sub_path: []const u8) !std.Io.Dir {
    const zip_path = try dir.realPathFileAlloc(std.testing.io, sub_path, alloc);
    defer alloc.free(zip_path);
    try validatePortableZipEntries(alloc, zip_path);
    try dir.deleteTree(std.testing.io, "out");
    try dir.createDir(std.testing.io, "out", .default_dir);
    var out = try dir.openDir(std.testing.io, "out", .{});
    errdefer out.close(std.testing.io);
    try extractPortableZip(alloc, out, zip_path);
    return out;
}

/// #609's fixture: a 160x120 RGBA frame (76,800 bytes) compressed by zlib
/// 1.3.1 with `Z_FIXED`, so every block uses the fixed Huffman code and its
/// matches cross std.compress.flate's 64 KiB window. The raw DEFLATE stream a
/// ZIP holds sits between the 2-byte zlib header and the Adler-32 trailer.
const fixed_huffman_zlib = @embedFile("../terminal/kitty/testdata/image-rgba-zlib_deflate_fixed-160x120-raw.data");
const fixed_huffman_deflate = fixed_huffman_zlib[2 .. fixed_huffman_zlib.len - 4];

test "portable update ZIP extraction inflates fixed Huffman blocks past 64 KiB (#570)" {
    const alloc = std.testing.allocator;
    // The zlib decoder checks the encoder's Adler-32, so these are the bytes
    // zlib compressed.
    const frame = try wuffs.zlib.decompress(alloc, fixed_huffman_zlib, 1 << 20, null);
    defer alloc.free(frame);
    try std.testing.expectEqual(@as(usize, 160 * 120 * 4), frame.len);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestPortableZip(alloc, tmp.dir, "fixed.zip", &.{
        .{ .name = "noctty/", .data = "", .contents = "" },
        .{ .name = "noctty/themes/fixed", .method = .deflate, .data = fixed_huffman_deflate, .contents = frame },
        .{ .name = "noctty/LICENSE", .data = "stored", .contents = "stored" },
    });
    var out = try extractTestPortableZip(alloc, tmp.dir, "fixed.zip");
    defer out.close(std.testing.io);
    const inflated = try out.readFileAlloc(std.testing.io, "noctty/themes/fixed", alloc, .limited(1 << 20));
    defer alloc.free(inflated);
    try std.testing.expectEqualSlices(u8, frame, inflated);
    const stored = try out.readFileAlloc(std.testing.io, "noctty/LICENSE", alloc, .limited(64));
    defer alloc.free(stored);
    try std.testing.expectEqualStrings("stored", stored);
}

test "portable update ZIP inflate decodes across short compressed reads" {
    // Extraction reads entry data through a 16 KiB `limited` buffer, which
    // holds this whole fixture at once. Smaller buffers make the decoder
    // suspend for input mid-stream, around the same 64 KiB output flushes.
    const alloc = std.testing.allocator;
    const frame = try wuffs.zlib.decompress(alloc, fixed_huffman_zlib, 1 << 20, null);
    defer alloc.free(frame);
    for ([_]usize{ 1, 7, 4096 }) |buffer_len| {
        const buffer = try alloc.alloc(u8, buffer_len);
        defer alloc.free(buffer);
        var input: std.Io.Reader = .fixed(fixed_huffman_deflate);
        var data = input.limited(.unlimited, buffer);
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try std.testing.expectEqual(@as(u64, frame.len), try wuffs.deflate.decompress(alloc, &data.interface, &out.writer, frame.len));
        try std.testing.expectEqualSlices(u8, frame, out.written());
    }
}

test "portable update ZIP extraction checks each entry's CRC-32 and sizes" {
    const alloc = std.testing.allocator;
    // Raw DEFLATE, one fixed Huffman block too short to cross std's window.
    const hello = "hello, wuffs deflate";
    const hello_deflate = "\xcb\x48\xcd\xc9\xc9\xd7\x51\x28\x2f\x4d\x4b\x2b\x56\x48\x49\x4d\xcb\x49\x2c\x49\x05\x00";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // std.zip.extract wrote every one of these without an error.
    for ([_]struct { entry: TestZipEntry, err: anyerror }{
        .{ .entry = .{ .name = "noctty/stored", .data = hello, .contents = hello, .crc32 = 0x12345678 }, .err = error.PortableArchiveChecksumMismatch },
        .{ .entry = .{ .name = "noctty/inflated", .method = .deflate, .data = hello_deflate, .contents = hello, .crc32 = 0x12345678 }, .err = error.PortableArchiveChecksumMismatch },
        .{ .entry = .{ .name = "noctty/directory/", .data = "", .contents = "", .crc32 = 0x12345678 }, .err = error.PortableArchiveChecksumMismatch },
        // Decodes past its declared size: std stopped there and kept the rest out.
        .{ .entry = .{ .name = "noctty/longer", .method = .deflate, .data = hello_deflate, .contents = hello[0 .. hello.len - 1] }, .err = error.InvalidPortableArchive },
        // Ends past its compressed size: std read on into the next record.
        .{ .entry = .{ .name = "noctty/overrun", .method = .deflate, .data = hello_deflate, .contents = hello, .compressed_size = hello_deflate.len - 3 }, .err = error.InvalidPortableArchive },
    }) |case| {
        try writeTestPortableZip(alloc, tmp.dir, "case.zip", &.{case.entry});
        try std.testing.expectError(case.err, extractTestPortableZip(alloc, tmp.dir, "case.zip"));
    }
}

test "portable ZIP extraction preserves the prior payload until the replacement verifies" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(root);
    try tmp.dir.createDirPath(std.testing.io, "payload/noctty");
    const prior_exe = "payload/noctty/noctty.exe";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = prior_exe, .data = "prior payload" });
    const zip_path = try std.fs.path.join(alloc, &.{ root, "case.zip" });
    defer alloc.free(zip_path);

    const fixture = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        @import("windows_version_fixture").exe_path,
        alloc,
        .limited(max_portable_entry_bytes),
    );
    defer alloc.free(fixture);
    const actual = @import("build_options").app_version;
    const claim = try std.fmt.allocPrint(alloc, "{d}.{d}.{d}", .{ actual.major, actual.minor, actual.patch });
    defer alloc.free(claim);
    const newer = try std.fmt.allocPrint(alloc, "{d}.{d}.{d}", .{ actual.major, actual.minor, actual.patch + 1 });
    defer alloc.free(newer);

    const Fake = struct {
        fn verify(_: Allocator, _: []const u8, manifest: []const u8) !void {
            if (!std.mem.eql(u8, manifest, "accepted")) return error.InvalidAuthenticodeSignature;
        }
    };
    var entry: TestZipEntry = .{
        .name = "noctty/noctty.exe",
        .data = fixture,
        .contents = fixture,
        .crc32 = std.hash.Crc32.hash(fixture) ^ 1,
    };
    for ([_]struct { manifest: []const u8, version: []const u8, err: anyerror }{
        .{ .manifest = "accepted", .version = claim, .err = error.PortableArchiveChecksumMismatch },
        .{ .manifest = "rejected", .version = claim, .err = error.InvalidAuthenticodeSignature },
        .{ .manifest = "accepted", .version = newer, .err = error.InstallerVersionMismatch },
    }) |case| {
        try writeTestPortableZip(alloc, tmp.dir, "case.zip", &.{entry});
        entry.crc32 = null;
        try std.testing.expectError(case.err, extractAndVerifyPortableZip(alloc, zip_path, root, case.manifest, case.version, Fake.verify));
        var buf: [32]u8 = undefined;
        try std.testing.expectEqualStrings("prior payload", try tmp.dir.readFile(std.testing.io, prior_exe, &buf));
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "payload.partial", .{}));
    }

    const payload = try extractAndVerifyPortableZip(alloc, zip_path, root, "accepted", claim, Fake.verify);
    defer alloc.free(payload);
    const installed = try tmp.dir.readFileAlloc(std.testing.io, prior_exe, alloc, .limited(max_portable_entry_bytes));
    defer alloc.free(installed);
    try std.testing.expectEqualSlices(u8, fixture, installed);
}

test "portable update ZIP extraction refuses a local extra field that runs past its area" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // An extended-timestamp field (ID 0x5455) with its five data bytes, then
    // three stray bytes, which std also ignored.
    const framed = "\x55\x54\x05\x00\x01\x00\x00\x00\x00" ++ "\x00\x00\x00";
    try writeTestPortableZip(alloc, tmp.dir, "framed.zip", &.{
        .{ .name = "noctty/framed", .data = "framed", .contents = "framed", .local_extra = framed },
    });
    var out = try extractTestPortableZip(alloc, tmp.dir, "framed.zip");
    out.close(std.testing.io);
    // The same field claiming eight data bytes overruns the nine-byte area.
    try writeTestPortableZip(alloc, tmp.dir, "overrun.zip", &.{
        .{ .name = "noctty/overrun", .data = "overrun", .contents = "overrun", .local_extra = "\x55\x54\x08\x00\x01\x00\x00\x00\x00" },
    });
    try std.testing.expectError(error.InvalidPortableArchive, extractTestPortableZip(alloc, tmp.dir, "overrun.zip"));
}

test "portable update ZIP extraction refuses a local header cut off by the end of the archive" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // std read the whole declared extra area before ignoring a tail too
    // short to be a field, so an area past the end of the file failed. Here
    // the central directory comes first and the end record's comment holds
    // a directory's local header, which declares three extra bytes the file
    // does not have; in the second case its name is cut short too, where
    // skipping it with discardAll looped forever.
    const entry: TestZipEntry = .{ .name = "noctty/directory/", .data = "", .contents = "" };
    var local = testZipLocalHeader(entry);
    local.extra_len = 3;
    const directory_len = @sizeOf(std.zip.CentralDirectoryFileHeader) + entry.name.len;
    for ([_][]const u8{ entry.name, entry.name[0..5] }) |name_left| {
        var zip: std.Io.Writer.Allocating = .init(alloc);
        defer zip.deinit();
        try zip.writer.writeStruct(testZipCentralHeader(local, directory_len + @sizeOf(std.zip.EndRecord)), .little);
        try zip.writer.writeAll(entry.name);
        try zip.writer.writeStruct(testZipEndRecord(1, 0, directory_len, @sizeOf(std.zip.LocalFileHeader) + name_left.len), .little);
        try zip.writer.writeStruct(local, .little);
        try zip.writer.writeAll(name_left);
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "cut.zip", .data = zip.written() });
        try std.testing.expectError(error.EndOfStream, extractTestPortableZip(alloc, tmp.dir, "cut.zip"));
    }
}

test "portable update ZIP extraction fails cleanly on corrupt deflate data" {
    const alloc = std.testing.allocator;
    const frame = try wuffs.zlib.decompress(alloc, fixed_huffman_zlib, 1 << 20, null);
    defer alloc.free(frame);
    const data = try alloc.alloc(u8, fixed_huffman_deflate.len);
    defer alloc.free(data);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var prng = std.Random.DefaultPrng.init(570);
    const random = prng.random();
    // Byte flips and truncations: each must end in a clean error or, where
    // a flip happens to keep the stream, the exact frame the CRC-32 names.
    for (0..100) |i| {
        @memcpy(data, fixed_huffman_deflate);
        var len = data.len;
        if (i % 4 == 0) {
            len = random.intRangeLessThan(usize, data.len / 2, data.len);
        } else for (0..random.intRangeAtMost(usize, 1, 4)) |_| {
            data[random.uintLessThan(usize, data.len)] ^= random.int(u8) | 1;
        }
        try writeTestPortableZip(alloc, tmp.dir, "fuzz.zip", &.{
            .{ .name = "noctty/fuzz", .method = .deflate, .data = data[0..len], .contents = frame },
        });
        if (extractTestPortableZip(alloc, tmp.dir, "fuzz.zip")) |out_dir| {
            var out = out_dir;
            defer out.close(std.testing.io);
            const inflated = try out.readFileAlloc(std.testing.io, "noctty/fuzz", alloc, .limited(1 << 20));
            defer alloc.free(inflated);
            try std.testing.expectEqualSlices(u8, frame, inflated);
        } else |err| switch (err) {
            error.InvalidPortableArchive, error.PortableArchiveChecksumMismatch => {},
            else => return err,
        }
    }
}

test "portable update serializes helper launch handoff" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(root);
    const lock_path = try std.fs.path.join(alloc, &.{ root, "portable-update-launch.lock" });
    defer alloc.free(lock_path);

    var first = (try openPortableLaunchLock(lock_path, true)).?;
    defer first.close(std.testing.io);
    try std.testing.expect((try openPortableLaunchLock(lock_path, true)) == null);
}

test "portable pre-swap failure clears pending intent" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const install_root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(install_root);
    const state_path = try std.fs.path.join(alloc, &.{ install_root, "update-state.json" });
    defer alloc.free(state_path);
    // A damaged state file can name another kind, or none, beside the phase.
    for ([_]?portable_apply.StagedKind{ .portable, .installer, null }) |kind| {
        var state: State = .{
            .staged_version = try alloc.dupe(u8, "1.3.200"),
            .staged_kind = kind,
            .portable_apply_phase = .pending,
            .portable_confirmation_token = try alloc.dupe(u8, "token"),
            .apply_requested_at = 123,
        };
        defer state.deinit(alloc);
        try saveState(state_path, &state);

        try std.testing.expect(try abandonPendingPortableApply(alloc, state_path, install_root));
        var loaded = try loadState(alloc, state_path);
        defer loaded.deinit(alloc);
        try std.testing.expect(loaded.portable_apply_phase == null);
        try std.testing.expect(loaded.portable_confirmation_token == null);
        try std.testing.expectEqual(@as(i64, 0), loaded.apply_requested_at);
    }
}

test "portable recovery abandons stranded swapped transaction" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const install_root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(install_root);
    const state_path = try std.fs.path.join(alloc, &.{ install_root, "update-state.json" });
    defer alloc.free(state_path);
    const stage_dir = try std.fs.path.join(alloc, &.{ install_root, "updates", "1.3.200" });
    defer alloc.free(stage_dir);
    const artifact_name = try std.fmt.allocPrint(
        alloc,
        "noctty-1.3.200-windows-{s}-portable.zip",
        .{windowsInstallerArch()},
    );
    defer alloc.free(artifact_name);
    var state: State = .{
        .staged_version = try alloc.dupe(u8, "1.3.200"),
        .staged_kind = .portable,
        .staged_portable_path = try std.fs.path.join(alloc, &.{ stage_dir, artifact_name }),
        .staged_payload_path = try std.fs.path.join(alloc, &.{ stage_dir, "payload", "noctty" }),
        .staged_sha256 = try alloc.dupe(u8, "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff"),
        .portable_apply_phase = .swapped,
        .portable_backup_path = try std.fs.path.join(alloc, &.{ stage_dir, "backup" }),
        .portable_confirmation_token = try alloc.dupe(u8, "token"),
        .apply_requested_at = 123,
    };
    defer state.deinit(alloc);
    for ([_]portable_apply.Phase{ .swapped, .rollback }) |phase| {
        if (phase == .rollback) try tmp.dir.createDirPath(std.testing.io, "updates/1.3.200");
        state.portable_apply_phase = phase;
        try saveState(state_path, &state);

        try std.testing.expect(!(try launchPortableHelper(alloc, state_path, install_root, .rollback)));
        const message = (try takePortableUpdateFailure(alloc)).?;
        defer alloc.free(message);
        try std.testing.expect(std.mem.indexOf(u8, message, "recovery files are missing") != null);

        var loaded = try loadState(alloc, state_path);
        defer loaded.deinit(alloc);
        try std.testing.expect(loaded.portable_apply_phase == null);
        try std.testing.expect(loaded.staged_version == null);
        try std.testing.expect(loaded.staged_kind == null);
        try std.testing.expect(loaded.portable_backup_path == null);
        try std.testing.expect(loaded.portable_confirmation_token == null);
        try std.testing.expectEqual(@as(i64, 0), loaded.apply_requested_at);
    }

    try tmp.dir.createDirPath(std.testing.io, "updates/1.3.200/backup");
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "updates/1.3.200/backup/.complete",
        .data = "locked",
    });
    const marker_path = try std.fs.path.join(alloc, &.{ stage_dir, "backup", ".complete" });
    defer alloc.free(marker_path);
    const marker_path_w = try std.unicode.utf8ToUtf16LeAllocZ(alloc, marker_path);
    defer alloc.free(marker_path_w);
    // dwShareMode=0 denies subsequent opens per the Microsoft CreateFileW
    // contract, giving this test a deterministic transient access failure:
    // a sharing violation, which Zig 0.17's open retries for about four
    // seconds and then reports as `FileBusy` (0.15: `AccessDenied` at once;
    // ZIG017-SHARING-BUSY-01). Either way it is not a missing backup, so the
    // transaction is kept.
    const held = win32_sys.CreateFileW(
        marker_path_w.ptr,
        win32_types.GENERIC_READ,
        0,
        null,
        win32_types.OPEN_EXISTING,
        win32_types.FILE_ATTRIBUTE_NORMAL,
        null,
    );
    if (held == std.os.windows.INVALID_HANDLE_VALUE) {
        return std.os.windows.unexpectedError(std.os.windows.GetLastError());
    }
    defer std.os.windows.CloseHandle(held);

    state.portable_apply_phase = .swapped;
    try saveState(state_path, &state);
    try std.testing.expectError(
        error.FileBusy,
        abandonUnrecoverablePortableApply(alloc, state_path, install_root),
    );
    {
        var loaded = try loadState(alloc, state_path);
        defer loaded.deinit(alloc);
        try std.testing.expectEqual(portable_apply.Phase.swapped, loaded.portable_apply_phase.?);
    }
}

test "portable recovery preserves complete rollback" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "noctty.com", .data = "old-build" });
    const install_root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(install_root);
    const state_path = try std.fs.path.join(alloc, &.{ install_root, "update-state.json" });
    defer alloc.free(state_path);
    const stage_dir = try std.fs.path.join(alloc, &.{ install_root, "updates", "1.3.200" });
    defer alloc.free(stage_dir);
    const backup_path = try std.fs.path.join(alloc, &.{ stage_dir, "backup" });
    defer alloc.free(backup_path);
    const displaced_path = try std.fs.path.join(alloc, &.{ stage_dir, "displaced" });
    defer alloc.free(displaced_path);
    try portable_apply.prepareBackup(alloc, install_root, backup_path);
    const artifact_name = try std.fmt.allocPrint(
        alloc,
        "noctty-1.3.200-windows-{s}-portable.zip",
        .{windowsInstallerArch()},
    );
    defer alloc.free(artifact_name);
    var state: State = .{
        .staged_version = try alloc.dupe(u8, "1.3.200"),
        .staged_kind = .portable,
        .staged_portable_path = try std.fs.path.join(alloc, &.{ stage_dir, artifact_name }),
        .staged_payload_path = try std.fs.path.join(alloc, &.{ stage_dir, "payload", "noctty" }),
        .staged_sha256 = try alloc.dupe(u8, "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff"),
        .staged_at = 456,
        .apply_requested_at = 123,
        .portable_apply_phase = .swapped,
        .portable_backup_path = try alloc.dupe(u8, backup_path),
        .portable_confirmation_token = try alloc.dupe(u8, "token"),
    };
    defer state.deinit(alloc);

    for ([_]portable_apply.Phase{ .swapped, .rollback }) |phase| {
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "noctty.com", .data = "broken-new-build" });
        state.portable_apply_phase = phase;
        try saveState(state_path, &state);

        try std.testing.expect(!(try abandonUnrecoverablePortableApply(
            alloc,
            state_path,
            install_root,
        )));
        var loaded = try loadState(alloc, state_path);
        defer loaded.deinit(alloc);
        try std.testing.expectEqualStrings(state.staged_version.?, loaded.staged_version.?);
        try std.testing.expectEqual(state.staged_kind.?, loaded.staged_kind.?);
        try std.testing.expectEqualStrings(state.staged_portable_path.?, loaded.staged_portable_path.?);
        try std.testing.expectEqualStrings(state.staged_payload_path.?, loaded.staged_payload_path.?);
        try std.testing.expectEqualStrings(state.staged_sha256.?, loaded.staged_sha256.?);
        try std.testing.expectEqual(state.staged_at, loaded.staged_at);
        try std.testing.expectEqual(state.apply_requested_at, loaded.apply_requested_at);
        try std.testing.expectEqual(phase, loaded.portable_apply_phase.?);
        try std.testing.expectEqualStrings(state.portable_backup_path.?, loaded.portable_backup_path.?);
        try std.testing.expectEqualStrings(state.portable_confirmation_token.?, loaded.portable_confirmation_token.?);

        try portable_apply.rollback(alloc, install_root, backup_path, displaced_path);
        const restored = try tmp.dir.readFileAlloc(std.testing.io, "noctty.com", alloc, .limited(32));
        defer alloc.free(restored);
        try std.testing.expectEqualStrings("old-build", restored);
    }
}

test "confirmed portable cleanup failure cannot rearm startup gating" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "updates/1.3.200/backup");
    try tmp.dir.createDirPath(std.testing.io, "updates/1.3.200/displaced");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "updates/1.3.200/backup/held.txt", .data = "held" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "updates/1.3.200/displaced/held.txt", .data = "held" });
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(root);
    const state_path = try std.fs.path.join(alloc, &.{ root, "update-state.json" });
    defer alloc.free(state_path);
    const stage_dir = try std.fs.path.join(alloc, &.{ root, "updates", "1.3.200" });
    defer alloc.free(stage_dir);
    const artifact_name = try std.fmt.allocPrint(
        alloc,
        "noctty-1.3.200-windows-{s}-portable.zip",
        .{windowsInstallerArch()},
    );
    defer alloc.free(artifact_name);
    var state: State = .{
        .staged_version = try alloc.dupe(u8, "1.3.200"),
        .staged_kind = .portable,
        .staged_portable_path = try std.fs.path.join(alloc, &.{ stage_dir, artifact_name }),
        .staged_payload_path = try std.fs.path.join(alloc, &.{ stage_dir, "payload", "noctty" }),
        .portable_apply_phase = .confirmed,
        .portable_backup_path = try std.fs.path.join(alloc, &.{ stage_dir, "backup" }),
    };
    defer state.deinit(alloc);
    try saveState(state_path, &state);

    const held_path = try std.fs.path.join(alloc, &.{ stage_dir, "backup", "held.txt" });
    defer alloc.free(held_path);
    const held = try openLockedInstaller(held_path);
    defer held.close(std.testing.io);
    const displaced_held_path = try std.fs.path.join(alloc, &.{ stage_dir, "displaced", "held.txt" });
    defer alloc.free(displaced_held_path);
    const displaced_held = try openLockedInstaller(displaced_held_path);
    defer displaced_held.close(std.testing.io);
    try finalizePortableConfirmation(alloc, state_path);

    var loaded = try loadState(alloc, state_path);
    defer loaded.deinit(alloc);
    try std.testing.expect(loaded.portable_apply_phase == null);
    try std.testing.expect(loaded.staged_version == null);
    try std.testing.expect(loaded.staged_kind == null);
    try std.Io.Dir.accessAbsolute(std.testing.io, held_path, .{});
    try std.Io.Dir.accessAbsolute(std.testing.io, displaced_held_path, .{});
}

test "a portable copy moved while an update was pending or after it finished starts" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(root);
    const state_path = try std.fs.path.join(alloc, &.{ root, "update-state.json" });
    defer alloc.free(state_path);
    const old_state = try std.fs.path.join(alloc, &.{ root, "old", "update-state.json" });
    defer alloc.free(old_state);
    const old_stage = try std.fs.path.join(alloc, &.{ root, "old", "updates", "1.3.200" });
    defer alloc.free(old_stage);
    const name = try std.fmt.allocPrint(alloc, "noctty-1.3.200-windows-{s}-portable.zip", .{windowsInstallerArch()});
    defer alloc.free(name);
    for ([_]portable_apply.Phase{ .pending, .confirmed }) |phase| {
        var state: State = .{
            .staged_version = try alloc.dupe(u8, "1.3.200"),
            .staged_kind = .portable,
            .staged_portable_path = try std.fs.path.join(alloc, &.{ old_stage, name }),
            .staged_payload_path = try std.fs.path.join(alloc, &.{ old_stage, "payload", "noctty" }),
            .portable_apply_phase = phase,
            .portable_backup_path = try std.fs.path.join(alloc, &.{ old_stage, "backup" }),
        };
        defer state.deinit(alloc);
        // Only the move invalidates the previously usable paths.
        var valid = try portableStageLayout(alloc, old_state, &state);
        defer valid.deinit(alloc);
        try std.testing.expectError(error.InvalidPortableUpdatePath, portableStageLayout(alloc, state_path, &state));
        try saveState(state_path, &state);

        try std.testing.expect(!try preflightPortableUpdateStartupIn(alloc, "1.3.200", root, state_path));

        var loaded = try loadState(alloc, state_path);
        defer loaded.deinit(alloc);
        try std.testing.expect(loaded.portable_apply_phase == null);
        // The update that never ran is reported; the finished one is only
        // forgotten.
        const failure = try takePortableUpdateFailure(alloc);
        defer if (failure) |message| alloc.free(message);
        try std.testing.expectEqual(phase == .pending, failure != null);
        try std.testing.expectEqual(phase == .confirmed, loaded.staged_version == null);
    }
}

test "portable relaunch replays original argv" {
    const alloc = std.testing.allocator;
    const original = [_][]const u8{
        "-e",
        "C:\\Program Files\\Tool\\tool.exe",
        "argument with spaces",
        "--working-directory=C:\\work tree",
        "--window-width=120",
        "--config-file",
        "C:\\config files\\noctty.conf",
    };
    const argv = try buildInstalledNocttyArgv(alloc, "D:\\portable\\noctty.exe", &original);
    defer alloc.free(argv);
    try std.testing.expectEqual(@as(usize, original.len + 1), argv.len);
    try std.testing.expectEqualStrings("D:\\portable\\noctty.exe", argv[0]);
    for (original, 0..) |expected, index| {
        try std.testing.expectEqualStrings(expected, argv[index + 1]);
    }
}

test "authenticated portable manifest rejects mismatched non-PE resource" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "payload/share/shell-integration/powershell");
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "payload/share/shell-integration/powershell/integration.ps1",
        .data = "malicious replacement",
    });
    const payload_root = try tmp.dir.realPathFileAlloc(std.testing.io, "payload", alloc);
    defer alloc.free(payload_root);
    try std.testing.expectError(
        error.PortablePayloadManifestMismatch,
        verifyPortablePayloadAgainstManifest(
            alloc,
            payload_root,
            "0000000000000000000000000000000000000000000000000000000000000000 *share/shell-integration/powershell/integration.ps1\n",
        ),
    );
}

test "portable concurrent launch content identity verifies the installed managed file set" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "install/share/shell-integration/powershell");

    var manifest: std.ArrayList(u8) = .empty;
    defer manifest.deinit(alloc);
    for (portable_apply.managed_entries) |managed_entry| {
        if (std.mem.eql(u8, managed_entry, "share")) continue;
        const sub_path = try std.fs.path.join(alloc, &.{ "install", managed_entry });
        defer alloc.free(sub_path);
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = sub_path, .data = managed_entry });
        var digest: [Sha256.digest_length]u8 = undefined;
        Sha256.hash(managed_entry, &digest, .{});
        try manifest.print(alloc, "{s} *{s}\n", .{
            std.fmt.bytesToHex(digest, .lower),
            managed_entry,
        });
    }
    const integration_path = "share/shell-integration/powershell/integration.ps1";
    const integration_contents = "new integration content";
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "install/share/shell-integration/powershell/integration.ps1",
        .data = integration_contents,
    });
    var integration_digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(integration_contents, &integration_digest, .{});
    try manifest.print(alloc, "{s} *{s}\n", .{
        std.fmt.bytesToHex(integration_digest, .lower),
        integration_path,
    });

    // User-owned top-level data is outside the managed payload identity.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "install/config.ghostty", .data = "user config" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "install/user-data.txt", .data = "keep" });
    const install_root = try tmp.dir.realPathFileAlloc(std.testing.io, "install", alloc);
    defer alloc.free(install_root);
    try verifyInstalledPortablePayloadAgainstManifest(alloc, install_root, manifest.items);

    // A file present only in the new share tree makes the installed set differ.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "install/share/new-only.ps1", .data = "extra" });
    try std.testing.expectError(
        error.PortablePayloadManifestEntryMissing,
        verifyInstalledPortablePayloadAgainstManifest(alloc, install_root, manifest.items),
    );
    try tmp.dir.deleteFile(std.testing.io, "install/share/new-only.ps1");

    // Equal paths with different bytes are not content identity.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "install/noctty.com", .data = "tampered" });
    try std.testing.expectError(
        error.PortablePayloadManifestMismatch,
        verifyInstalledPortablePayloadAgainstManifest(alloc, install_root, manifest.items),
    );
}

test "portable payload and installed identity without a retired file" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "payload/share");
    try tmp.dir.createDirPath(std.testing.io, "install/share");

    // A payload of a release that no longer ships the retired files.
    var manifest: std.ArrayList(u8) = .empty;
    defer manifest.deinit(alloc);
    for (portable_apply.managed_entries) |managed_entry| {
        if (portable_apply.isRetiredEntry(managed_entry)) continue;
        const name = if (std.mem.eql(u8, managed_entry, "share")) "share/theme.txt" else managed_entry;
        for ([_][]const u8{ "payload", "install" }) |root| {
            const sub_path = try std.fs.path.join(alloc, &.{ root, name });
            defer alloc.free(sub_path);
            try tmp.dir.writeFile(std.testing.io, .{ .sub_path = sub_path, .data = name });
        }
        var digest: [Sha256.digest_length]u8 = undefined;
        Sha256.hash(name, &digest, .{});
        try manifest.print(alloc, "{s} *{s}\n", .{ std.fmt.bytesToHex(digest, .lower), name });
    }
    const payload_root = try tmp.dir.realPathFileAlloc(std.testing.io, "payload", alloc);
    defer alloc.free(payload_root);
    const install_root = try tmp.dir.realPathFileAlloc(std.testing.io, "install", alloc);
    defer alloc.free(install_root);

    // What staging checks after the manifest's signature.
    try portable_apply.requirePayloadEntries(alloc, payload_root);
    try verifyPortablePayloadAgainstManifest(alloc, payload_root, manifest.items);
    // What the new build checks to confirm the swap, with or without a
    // leftover copy that the target does not ship.
    try verifyInstalledPortablePayloadAgainstManifest(alloc, install_root, manifest.items);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "install/ghostty-vt.dll", .data = "leftover" });
    try verifyInstalledPortablePayloadAgainstManifest(alloc, install_root, manifest.items);

    // A target that ships it still has to match it.
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash("shipped", &digest, .{});
    try manifest.print(alloc, "{s} *ghostty-vt.dll\n", .{std.fmt.bytesToHex(digest, .lower)});
    try std.testing.expectError(
        error.PortablePayloadManifestMismatch,
        verifyInstalledPortablePayloadAgainstManifest(alloc, install_root, manifest.items),
    );
    try tmp.dir.deleteFile(std.testing.io, "install/ghostty-vt.dll");
    try std.testing.expectError(
        error.FileNotFound,
        verifyInstalledPortablePayloadAgainstManifest(alloc, install_root, manifest.items),
    );
    // And a payload that leaves out anything else is incomplete.
    try tmp.dir.deleteFile(std.testing.io, "payload/noctty.com");
    try std.testing.expectError(
        error.IncompletePortablePayload,
        portable_apply.requirePayloadEntries(alloc, payload_root),
    );
}

test "portable concurrent launch inside helper window uses content identity" {
    try std.testing.expect(!shouldDeferPortableStartupToHelper(
        .swapped,
        true,
        false,
        true,
    ));
    try std.testing.expect(shouldDeferPortableStartupToHelper(
        .swapped,
        true,
        false,
        false,
    ));
}

test "portable update validates PE machine from file bytes" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const PeFixture = struct {
        fn bytes(machine: u16) [pe_header_pointer_offset + 4 + 6]u8 {
            var result: [pe_header_pointer_offset + 4 + 6]u8 = @splat(0);
            @memcpy(result[0..2], "MZ");
            const pe_offset: u32 = pe_header_pointer_offset + 4;
            std.mem.writeInt(u32, result[pe_header_pointer_offset..][0..4], pe_offset, .little);
            @memcpy(result[pe_offset..][0..4], "PE\x00\x00");
            std.mem.writeInt(u16, result[pe_offset + 4 ..][0..2], machine, .little);
            return result;
        }
    };
    const matching = PeFixture.bytes(windows_asset_metadata.pe_machine);
    const mismatched_machine = switch (builtin.cpu.arch) {
        .x86_64 => pe_machine_arm64,
        .aarch64 => pe_machine_amd64,
        else => unreachable,
    };
    const mismatched = PeFixture.bytes(mismatched_machine);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "matching.exe", .data = &matching });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "mismatched.exe", .data = &mismatched });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "truncated.exe", .data = "MZ" });
    var out_of_bounds = matching;
    std.mem.writeInt(u32, out_of_bounds[pe_header_pointer_offset..][0..4], std.math.maxInt(u32), .little);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "out-of-bounds.exe", .data = &out_of_bounds });

    const matching_path = try tmp.dir.realPathFileAlloc(std.testing.io, "matching.exe", alloc);
    defer alloc.free(matching_path);
    const mismatched_path = try tmp.dir.realPathFileAlloc(std.testing.io, "mismatched.exe", alloc);
    defer alloc.free(mismatched_path);
    const truncated_path = try tmp.dir.realPathFileAlloc(std.testing.io, "truncated.exe", alloc);
    defer alloc.free(truncated_path);
    const out_of_bounds_path = try tmp.dir.realPathFileAlloc(std.testing.io, "out-of-bounds.exe", alloc);
    defer alloc.free(out_of_bounds_path);

    try verifyPortablePeMachine(matching_path);
    try std.testing.expectError(
        error.PortablePayloadArchitectureMismatch,
        verifyPortablePeMachine(mismatched_path),
    );
    try std.testing.expectError(
        error.InvalidPortableExecutable,
        verifyPortablePeMachine(truncated_path),
    );
    try std.testing.expectError(
        error.InvalidPortableExecutable,
        verifyPortablePeMachine(out_of_bounds_path),
    );
}

test "update staging transaction comparison uses content" {
    const alloc = std.testing.allocator;
    var baseline: State = .{
        .dismissed_version = try alloc.dupe(u8, "dismissed-before"),
        .staged_version = try alloc.dupe(u8, "1.3.199"),
        .staged_kind = .installer,
        .staged_installer_path = try alloc.dupe(u8, "C:\\stage\\old.exe"),
        .staged_sha256 = try alloc.dupe(u8, "old-digest"),
        .staged_at = 100,
        .apply_requested_at = 200,
    };
    defer baseline.deinit(alloc);
    var fresh: State = .{
        .dismissed_version = try alloc.dupe(u8, "dismissed-during-download"),
        .staged_version = try alloc.dupe(u8, "1.3.199"),
        .staged_kind = .installer,
        .staged_installer_path = try alloc.dupe(u8, "C:\\stage\\old.exe"),
        .staged_sha256 = try alloc.dupe(u8, "old-digest"),
        .staged_at = 100,
        .apply_requested_at = 200,
    };
    defer fresh.deinit(alloc);

    try std.testing.expect(stagedTransactionEqual(&baseline, &fresh));
    fresh.apply_requested_at += 1;
    try std.testing.expect(!stagedTransactionEqual(&baseline, &fresh));
    fresh.apply_requested_at = baseline.apply_requested_at;
    fresh.staged_version.?[fresh.staged_version.?.len - 1] = '8';
    try std.testing.expect(!stagedTransactionEqual(&baseline, &fresh));
}

test "update staging prunes only obsolete semantic version directories" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(root);
    const state_path = try std.fs.path.join(alloc, &.{ root, "update-state.json" });
    defer alloc.free(state_path);

    try tmp.dir.createDirPath(std.testing.io, "updates/1.3.198");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "updates/1.3.198/old.txt", .data = "old-198" });
    try tmp.dir.createDirPath(std.testing.io, "updates/1.3.199");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "updates/1.3.199/old.txt", .data = "old-199" });
    try tmp.dir.createDirPath(std.testing.io, "updates/1.3.200-BETA");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "updates/1.3.200-BETA/current.txt", .data = "current" });
    try tmp.dir.createDirPath(std.testing.io, "updates/manual");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "updates/manual/keep.txt", .data = "manual" });
    try tmp.dir.createDirPath(std.testing.io, "updates/1.3");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "updates/1.3/keep.txt", .data = "not-semver" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "updates/1.3.197", .data = "not-a-directory" });

    try pruneObsoleteStageDirectories(alloc, state_path, "1.3.200-beta");

    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "updates/1.3.198", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "updates/1.3.199", .{}));
    const current = try tmp.dir.readFileAlloc(std.testing.io, "updates/1.3.200-BETA/current.txt", alloc, .limited(32));
    defer alloc.free(current);
    try std.testing.expectEqualStrings("current", current);
    const manual = try tmp.dir.readFileAlloc(std.testing.io, "updates/manual/keep.txt", alloc, .limited(32));
    defer alloc.free(manual);
    try std.testing.expectEqualStrings("manual", manual);
    const non_semver = try tmp.dir.readFileAlloc(std.testing.io, "updates/1.3/keep.txt", alloc, .limited(32));
    defer alloc.free(non_semver);
    try std.testing.expectEqualStrings("not-semver", non_semver);
    const regular_file = try tmp.dir.readFileAlloc(std.testing.io, "updates/1.3.197", alloc, .limited(32));
    defer alloc.free(regular_file);
    try std.testing.expectEqualStrings("not-a-directory", regular_file);
}

test "update staging pruning rejects an updates directory reparse point" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "state");
    try tmp.dir.createDirPath(std.testing.io, "outside/1.3.198");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "outside/1.3.198/keep.txt", .data = "outside" });
    const state_root = try tmp.dir.realPathFileAlloc(std.testing.io, "state", alloc);
    defer alloc.free(state_root);
    const outside_root = try tmp.dir.realPathFileAlloc(std.testing.io, "outside", alloc);
    defer alloc.free(outside_root);
    const updates_path = try std.fs.path.join(alloc, &.{ state_root, "updates" });
    defer alloc.free(updates_path);
    std.Io.Dir.symLinkAbsolute(std.testing.io, outside_root, updates_path, .{ .is_directory = true }) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return error.SkipZigTest,
        else => return err,
    };
    const state_path = try std.fs.path.join(alloc, &.{ state_root, "update-state.json" });
    defer alloc.free(state_path);

    var release: Release = .{
        .version_text = try alloc.dupe(u8, "1.3.200"),
        .release_url = try alloc.dupe(u8, "https://example.invalid/release"),
        .windows_install = .{
            .installer_name = try alloc.dupe(u8, "setup.exe"),
            .installer_url = try alloc.dupe(u8, "https://example.invalid/setup.exe"),
            .checksums_url = try alloc.dupe(u8, "https://example.invalid/SHA256SUMS.txt"),
        },
    };
    defer release.deinit(alloc);
    const Fail = struct {
        fn download(_: Allocator, _: Feed, _: []const u8, _: []const u8) !void {
            return error.TestDownloadShouldNotRun;
        }
    };
    try std.testing.expectError(
        error.InvalidUpdateStageRoot,
        stageWindowsInstallWithDownloader(alloc, state_path, .{ .url = latest_stable_api_url }, &release, .installer, Fail.download),
    );
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "outside/staging-work.lock", .{}));
    try std.testing.expectError(
        error.InvalidUpdateStageRoot,
        pruneObsoleteStageDirectories(alloc, state_path, null),
    );
    const outside = try tmp.dir.readFileAlloc(std.testing.io, "outside/1.3.198/keep.txt", alloc, .limited(32));
    defer alloc.free(outside);
    try std.testing.expectEqualStrings("outside", outside);
}

test "update staging rejects a reparse-point state directory before creating updates" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "outside");
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(root);
    const outside_root = try tmp.dir.realPathFileAlloc(std.testing.io, "outside", alloc);
    defer alloc.free(outside_root);
    const state_root = try std.fs.path.join(alloc, &.{ root, "state" });
    defer alloc.free(state_root);
    std.Io.Dir.symLinkAbsolute(std.testing.io, outside_root, state_root, .{ .is_directory = true }) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return error.SkipZigTest,
        else => return err,
    };
    const state_path = try std.fs.path.join(alloc, &.{ state_root, "update-state.json" });
    defer alloc.free(state_path);
    var release: Release = .{
        .version_text = try alloc.dupe(u8, "1.3.200"),
        .release_url = try alloc.dupe(u8, "https://example.invalid/release"),
        .windows_install = .{
            .installer_name = try alloc.dupe(u8, "setup.exe"),
            .installer_url = try alloc.dupe(u8, "https://example.invalid/setup.exe"),
            .checksums_url = try alloc.dupe(u8, "https://example.invalid/SHA256SUMS.txt"),
        },
    };
    defer release.deinit(alloc);
    const Fail = struct {
        fn download(_: Allocator, _: Feed, _: []const u8, _: []const u8) !void {
            return error.TestDownloadShouldNotRun;
        }
    };

    try std.testing.expectError(
        error.InvalidUpdateStageRoot,
        stageWindowsInstallWithDownloader(alloc, state_path, .{ .url = latest_stable_api_url }, &release, .installer, Fail.download),
    );
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "outside/updates", .{}));
}

test "update state saves, locks and loads through a state folder that is a link to a directory" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "moved");
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(root);
    const moved_root = try tmp.dir.realPathFileAlloc(std.testing.io, "moved", alloc);
    defer alloc.free(moved_root);
    const state_root = try std.fs.path.join(alloc, &.{ root, "state" });
    defer alloc.free(state_root);
    std.Io.Dir.symLinkAbsolute(std.testing.io, moved_root, state_root, .{ .is_directory = true }) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return error.SkipZigTest,
        else => return err,
    };
    const state_path = try std.fs.path.join(alloc, &.{ state_root, "update-state.json" });
    defer alloc.free(state_path);

    // A state folder moved and linked back: an update check still saves and
    // reads its state through the link, as on 0.15 (makeDirPath; staging
    // refuses the link, the test above).
    var state: State = .{ .last_checked_at = 42 };
    defer state.deinit(alloc);
    try saveState(state_path, &state);
    const lock = try openStateLock(state_path);
    lock.close(std.testing.io);
    var loaded = try loadState(alloc, state_path);
    defer loaded.deinit(alloc);
    try std.testing.expectEqual(@as(i64, 42), loaded.last_checked_at);
    const saved = try tmp.dir.readFileAlloc(std.testing.io, "moved/update-state.json", alloc, .limited(16 * 1024));
    defer alloc.free(saved);
    try std.testing.expect(std.mem.indexOf(u8, saved, "42") != null);

    state.staged_kind = .installer;
    state.staged_version = try alloc.dupe(u8, "1.3.200");
    try saveState(state_path, &state);
    try std.testing.expectError(error.InvalidUpdateStageRoot, tryLockStaging(alloc, state_path));
    try expectMirrorCheckPreservesStage(alloc, state_path);
    try std.testing.expectError(error.InvalidUpdateStageRoot, tryLockStaging(alloc, state_path));
}

test "stage children are created only where they were named" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "stage");
    try tmp.dir.createDirPath(std.testing.io, "outside");
    const stage_root = try tmp.dir.realPathFileAlloc(std.testing.io, "stage", alloc);
    defer alloc.free(stage_root);
    const outside_root = try tmp.dir.realPathFileAlloc(std.testing.io, "outside", alloc);
    defer alloc.free(outside_root);

    var stage = try std.Io.Dir.openDirAbsolute(std.testing.io, stage_root, .{});
    defer stage.close(std.testing.io);

    // The ordinary path: the handle lands on the child we named and is not
    // a reparse point.
    {
        var file = try createStageChild(alloc, stage, stage_root, "setup.exe.part");
        defer file.close(std.testing.io);
        try std.testing.expect(!try handleIsReparsePoint(file.handle));
    }

    // A leaf that already exists is a collision, not a write. This is what
    // a planted hard link becomes, and it is why the download cannot be
    // redirected into an existing file the attacker chose.
    try std.testing.expectError(
        error.PathAlreadyExists,
        createStageChild(alloc, stage, stage_root, "setup.exe.part"),
    );

    // A leaf that resolves outside the directory is refused, so no response
    // byte is written through it.
    const link_path = try std.fs.path.join(alloc, &.{ stage_root, "escape.part" });
    defer alloc.free(link_path);
    const link_target = try std.fs.path.join(alloc, &.{ outside_root, "victim.bin" });
    defer alloc.free(link_target);
    std.Io.Dir.symLinkAbsolute(std.testing.io, link_target, link_path, .{}) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return error.SkipZigTest,
        else => return err,
    };
    try std.testing.expectError(
        error.InvalidUpdateStagePath,
        createStageChild(alloc, stage, stage_root, "escape.part"),
    );
}

test "download refuses a stage directory that is not the directory it named" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "outside");
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(root);
    const outside_root = try tmp.dir.realPathFileAlloc(std.testing.io, "outside", alloc);
    defer alloc.free(outside_root);
    const stage_link = try std.fs.path.join(alloc, &.{ root, "stage" });
    defer alloc.free(stage_link);
    std.Io.Dir.symLinkAbsolute(std.testing.io, outside_root, stage_link, .{ .is_directory = true }) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return error.SkipZigTest,
        else => return err,
    };
    const dest = try std.fs.path.join(alloc, &.{ stage_link, "setup.exe" });
    defer alloc.free(dest);

    // Fails on the directory identity check, before any request is made.
    try std.testing.expectError(
        error.InvalidUpdateStageRoot,
        downloadUrlToFile(alloc, .{ .url = latest_stable_api_url }, "https://example.invalid/setup.exe", dest),
    );
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "outside/setup.exe", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "outside/setup.exe.part", .{}));
}

test "installer staging rejects a reparse-point target before download" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "state/updates");
    try tmp.dir.createDirPath(std.testing.io, "outside");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "outside/keep.txt", .data = "outside-target" });
    const state_root = try tmp.dir.realPathFileAlloc(std.testing.io, "state", alloc);
    defer alloc.free(state_root);
    const outside_root = try tmp.dir.realPathFileAlloc(std.testing.io, "outside", alloc);
    defer alloc.free(outside_root);
    const target_stage = try std.fs.path.join(alloc, &.{ state_root, "updates", "1.3.200" });
    defer alloc.free(target_stage);
    std.Io.Dir.symLinkAbsolute(std.testing.io, outside_root, target_stage, .{ .is_directory = true }) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return error.SkipZigTest,
        else => return err,
    };
    const state_path = try std.fs.path.join(alloc, &.{ state_root, "update-state.json" });
    defer alloc.free(state_path);
    var state: State = .{
        .staged_version = try alloc.dupe(u8, "1.3.200"),
        .staged_kind = .installer,
        .staged_installer_path = try std.fs.path.join(alloc, &.{ target_stage, "setup.exe" }),
        .staged_sha256 = try alloc.dupe(u8, "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff"),
    };
    defer state.deinit(alloc);
    try saveState(state_path, &state);
    var release: Release = .{
        .version_text = try alloc.dupe(u8, "1.3.200"),
        .release_url = try alloc.dupe(u8, "https://example.invalid/release"),
        .windows_install = .{
            .installer_name = try alloc.dupe(u8, "setup.exe"),
            .installer_url = try alloc.dupe(u8, "https://example.invalid/setup.exe"),
            .checksums_url = try alloc.dupe(u8, "https://example.invalid/SHA256SUMS.txt"),
        },
    };
    defer release.deinit(alloc);
    const Fail = struct {
        fn download(_: Allocator, _: Feed, _: []const u8, _: []const u8) !void {
            return error.TestDownloadShouldNotRun;
        }
    };

    try std.testing.expectError(
        error.InvalidUpdateStageRoot,
        stageWindowsInstallWithDownloader(alloc, state_path, .{ .url = latest_stable_api_url }, &release, .installer, Fail.download),
    );
    const outside = try tmp.dir.readFileAlloc(std.testing.io, "outside/keep.txt", alloc, .limited(32));
    defer alloc.free(outside);
    try std.testing.expectEqualStrings("outside-target", outside);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "outside/setup.exe", .{}));
    const outside_checksums = try std.fs.path.join(alloc, &.{ "outside", windowsChecksumsAssetName() });
    defer alloc.free(outside_checksums);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, outside_checksums, .{}));
}

test "failed update staging removes attempts and preserves the prior staged version" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(root);
    const state_path = try std.fs.path.join(alloc, &.{ root, "update-state.json" });
    defer alloc.free(state_path);
    try tmp.dir.createDirPath(std.testing.io, "updates/1.3.100");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "updates/1.3.100/keep.txt", .data = "prior-stage" });
    try tmp.dir.createDirPath(std.testing.io, "updates/1.3.198");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "updates/1.3.198/orphan.txt", .data = "old-failure" });
    var state: State = .{
        .staged_version = try alloc.dupe(u8, "1.3.100"),
        .staged_kind = .installer,
        .staged_installer_path = try std.fs.path.join(alloc, &.{ root, "updates", "1.3.100", "setup.exe" }),
        .staged_sha256 = try alloc.dupe(u8, "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff"),
    };
    defer state.deinit(alloc);
    try saveState(state_path, &state);

    const Fail = struct {
        fn download(_: Allocator, _: Feed, _: []const u8, _: []const u8) !void {
            return error.TestDownloadStopped;
        }
    };
    for ([_][]const u8{ "1.3.199", "1.3.200" }) |version| {
        var release: Release = .{
            .version_text = try alloc.dupe(u8, version),
            .release_url = try alloc.dupe(u8, "https://example.invalid/release"),
            .windows_install = .{
                .installer_name = try alloc.dupe(u8, "setup.exe"),
                .installer_url = try alloc.dupe(u8, "https://example.invalid/setup.exe"),
                .checksums_url = try alloc.dupe(u8, "https://example.invalid/SHA256SUMS.txt"),
            },
        };
        defer release.deinit(alloc);
        try std.testing.expectError(
            error.TestDownloadStopped,
            stageWindowsInstallWithDownloader(alloc, state_path, .{ .url = latest_stable_api_url }, &release, .installer, Fail.download),
        );
        const failed_path = try std.fs.path.join(alloc, &.{ "updates", version });
        defer alloc.free(failed_path);
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, failed_path, .{}));
    }
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "updates/1.3.198", .{}));
    const prior = try tmp.dir.readFileAlloc(std.testing.io, "updates/1.3.100/keep.txt", alloc, .limited(32));
    defer alloc.free(prior);
    try std.testing.expectEqualStrings("prior-stage", prior);
}

/// Stand-ins for the two things `stageWindowsInstallReusing` reaches out for,
/// with counters, so the tests can say what was and was not touched.
const StageReuseFake = struct {
    var verify_ok = true;
    var verify_calls: usize = 0;
    var downloads: usize = 0;

    fn reset() void {
        verify_ok = true;
        verify_calls = 0;
        downloads = 0;
    }

    fn verify(alloc: Allocator, _: []const u8, _: []const u8, kind: portable_apply.StagedKind) !StagedWindowsInstall {
        verify_calls += 1;
        if (!verify_ok) return error.InstallerChecksumMismatch;
        return .{
            .kind = kind,
            .version_text = try alloc.dupe(u8, "1.3.200"),
            .artifact_path = try alloc.dupe(u8, "setup.exe"),
            .sha256_hex = try alloc.dupe(u8, "00"),
        };
    }

    fn download(_: Allocator, _: Feed, _: []const u8, _: []const u8) !void {
        downloads += 1;
        return error.TestDownloadStopped;
    }

    /// What the throttle cache hands back: no asset list.
    fn cached(alloc: Allocator) !Release {
        return .{
            .version_text = try alloc.dupe(u8, "1.3.200"),
            .release_url = try alloc.dupe(u8, "https://example.invalid/release"),
        };
    }

    fn withInstall(alloc: Allocator, version: []const u8) !Release {
        return .{
            .version_text = try alloc.dupe(u8, version),
            .release_url = try alloc.dupe(u8, "https://example.invalid/release"),
            .windows_install = .{
                .installer_name = try alloc.dupe(u8, "setup.exe"),
                .installer_url = try alloc.dupe(u8, "https://example.invalid/setup.exe"),
                .checksums_url = try alloc.dupe(u8, "https://example.invalid/SHA256SUMS.txt"),
            },
        };
    }

    /// Records `staged_version` as staged for the default feed.
    fn writeStaged(alloc: Allocator, state_path: []const u8, staged_version: []const u8, kind: portable_apply.StagedKind) !void {
        var state: State = .{
            .staged_version = try alloc.dupe(u8, staged_version),
            .staged_kind = kind,
            .staged_installer_path = try alloc.dupe(u8, "setup.exe"),
            .staged_sha256 = try alloc.dupe(u8, "00"),
        };
        defer state.deinit(alloc);
        try saveState(state_path, &state);
    }

    fn stage(alloc: Allocator, state_path: []const u8, release: *const Release, kind: portable_apply.StagedKind) !StagedWindowsInstall {
        return stageWindowsInstallReusing(alloc, state_path, .{ .url = latest_stable_api_url }, release, kind, verify, download);
    }
};

test "staging requires a matching checksum and accepts exactly the transport limit" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(root);
    const state_path = try std.fs.path.join(alloc, &.{ root, "update-state.json" });
    defer alloc.free(state_path);
    var release = try StageReuseFake.withInstall(alloc, "1.3.200");
    defer release.deinit(alloc);
    const Fake = struct {
        var size: usize = 0;
        fn download(a: Allocator, _: Feed, url: []const u8, path: []const u8) !void {
            if (std.mem.endsWith(u8, url, "/setup.exe")) return error.TestInstallerRequested;
            try std.testing.expect(std.mem.endsWith(u8, url, "/SHA256SUMS.txt"));
            const hash = "0000000000000000000000000000000000000000000000000000000000000000";
            const line = if (size == 0) hash ++ " *other.exe\n" else hash ++ " *setup.exe\n";
            const data = try a.alloc(u8, @max(line.len, size));
            defer a.free(data);
            @memcpy(data[0..line.len], line);
            @memset(data[line.len..], '\n');
            try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = data });
        }
    };
    const feed: Feed = .{ .url = "https://example.invalid/latest" };
    for ([_]usize{ 0, max_checksum_bytes, max_checksum_bytes + 1 }) |size| {
        Fake.size = size;
        try std.testing.expectError(
            switch (size) {
                0 => error.InstallerChecksumMissing,
                max_checksum_bytes => error.TestInstallerRequested,
                else => error.FileTooBig,
            },
            stageWindowsInstallWithDownloader(alloc, state_path, feed, &release, .installer, Fake.download),
        );
    }
}

test "a cached release stages as the verified install already on disk, without downloading" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(root);
    const state_path = try std.fs.path.join(alloc, &.{ root, "update-state.json" });
    defer alloc.free(state_path);
    try StageReuseFake.writeStaged(alloc, state_path, "1.3.200", .installer);

    // The throttle cache hands back a release with no asset list; a forced
    // check hands back one with it.
    for ([_]bool{ true, false }) |from_cache| {
        StageReuseFake.reset();
        var release = if (from_cache)
            try StageReuseFake.cached(alloc)
        else
            try StageReuseFake.withInstall(alloc, "1.3.200");
        defer release.deinit(alloc);

        var staged = try StageReuseFake.stage(alloc, state_path, &release, .installer);
        staged.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), StageReuseFake.verify_calls);
        try std.testing.expectEqual(@as(usize, 0), StageReuseFake.downloads);
    }
}

test "a staged install that does not match or no longer verifies is staged again, not reused" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(root);
    const state_path = try std.fs.path.join(alloc, &.{ root, "update-state.json" });
    defer alloc.free(state_path);

    // Nothing staged: only reading state, so no file is created to find out.
    StageReuseFake.reset();
    var release = try StageReuseFake.withInstall(alloc, "1.3.200");
    defer release.deinit(alloc);
    try std.testing.expectError(error.TestDownloadStopped, StageReuseFake.stage(alloc, state_path, &release, .installer));
    try std.testing.expectEqual(@as(usize, 0), StageReuseFake.verify_calls);
    try std.testing.expectEqual(@as(usize, 1), StageReuseFake.downloads);

    // Staged but no longer verifying, staged for another version, staged for
    // another kind. Only the first is even handed to the verifier.
    const stale = [_]struct { version: []const u8, kind: portable_apply.StagedKind, verified: bool, ok: bool }{
        .{ .version = "1.3.200", .kind = .installer, .verified = true, .ok = false },
        .{ .version = "1.3.199", .kind = .installer, .verified = false, .ok = true },
        .{ .version = "1.3.200", .kind = .portable, .verified = false, .ok = true },
    };
    for (stale) |case| {
        StageReuseFake.reset();
        StageReuseFake.verify_ok = case.ok;
        try StageReuseFake.writeStaged(alloc, state_path, case.version, case.kind);
        try std.testing.expectError(error.TestDownloadStopped, StageReuseFake.stage(alloc, state_path, &release, .installer));
        try std.testing.expectEqual(@as(usize, if (case.verified) 1 else 0), StageReuseFake.verify_calls);
        try std.testing.expectEqual(@as(usize, 1), StageReuseFake.downloads);
    }
}

test "a cached release with nothing to reuse is not staged and costs no download" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(root);
    const state_path = try std.fs.path.join(alloc, &.{ root, "update-state.json" });
    defer alloc.free(state_path);

    var release = try StageReuseFake.cached(alloc);
    defer release.deinit(alloc);
    release.cached_downloads.installer = true;
    try std.testing.expect(release.offersDownload(.installer));
    // Nothing staged, and a staged install that fails to verify: either way
    // the cached release has no assets to stage from.
    for ([_]bool{ false, true }) |staged| {
        StageReuseFake.reset();
        StageReuseFake.verify_ok = false;
        if (staged) try StageReuseFake.writeStaged(alloc, state_path, "1.3.200", .installer);
        try std.testing.expectError(error.WindowsInstallNotEligible, StageReuseFake.stage(alloc, state_path, &release, .installer));
        try std.testing.expectEqual(@as(usize, if (staged) 1 else 0), StageReuseFake.verify_calls);
        try std.testing.expectEqual(@as(usize, 0), StageReuseFake.downloads);
    }
}

test "reusing a staged install still refuses an active portable apply" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(root);
    const state_path = try std.fs.path.join(alloc, &.{ root, "update-state.json" });
    defer alloc.free(state_path);

    var release = try StageReuseFake.cached(alloc);
    defer release.deinit(alloc);
    for (std.enums.values(portable_apply.Phase)) |phase| {
        StageReuseFake.reset();
        var state: State = .{
            .staged_version = try alloc.dupe(u8, "1.3.200"),
            .staged_kind = .installer,
            .staged_installer_path = try alloc.dupe(u8, "setup.exe"),
            .staged_sha256 = try alloc.dupe(u8, "00"),
            .portable_apply_phase = phase,
        };
        defer state.deinit(alloc);
        try saveState(state_path, &state);
        try std.testing.expectError(
            error.PortableUpdateTransactionActive,
            StageReuseFake.stage(alloc, state_path, &release, .installer),
        );
        try std.testing.expectEqual(@as(usize, 0), StageReuseFake.verify_calls);
    }
}

test "update staging refuses a new target when obsolete pruning is blocked" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "updates/1.3.198");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "updates/1.3.198/locked.txt", .data = "locked-old-stage" });
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(root);
    const state_path = try std.fs.path.join(alloc, &.{ root, "update-state.json" });
    defer alloc.free(state_path);
    const locked_path = try std.fs.path.join(alloc, &.{ root, "updates", "1.3.198", "locked.txt" });
    defer alloc.free(locked_path);
    const locked_path_w = try std.unicode.utf8ToUtf16LeAllocZ(alloc, locked_path);
    defer alloc.free(locked_path_w);
    const held = win32_sys.CreateFileW(
        locked_path_w.ptr,
        win32_types.GENERIC_READ,
        0,
        null,
        win32_types.OPEN_EXISTING,
        win32_types.FILE_ATTRIBUTE_NORMAL,
        null,
    );
    if (held == std.os.windows.INVALID_HANDLE_VALUE) {
        return std.os.windows.unexpectedError(std.os.windows.GetLastError());
    }
    defer std.os.windows.CloseHandle(held);

    var release: Release = .{
        .version_text = try alloc.dupe(u8, "1.3.200"),
        .release_url = try alloc.dupe(u8, "https://example.invalid/release"),
        .windows_install = .{
            .installer_name = try alloc.dupe(u8, "setup.exe"),
            .installer_url = try alloc.dupe(u8, "https://example.invalid/setup.exe"),
            .checksums_url = try alloc.dupe(u8, "https://example.invalid/SHA256SUMS.txt"),
        },
    };
    defer release.deinit(alloc);
    const Guarded = struct {
        var called = false;

        fn download(_: Allocator, _: Feed, _: []const u8, _: []const u8) !void {
            called = true;
            return error.TestDownloadShouldNotRun;
        }
    };
    Guarded.called = false;

    try std.testing.expectError(
        error.FileBusy,
        stageWindowsInstallWithDownloader(alloc, state_path, .{ .url = latest_stable_api_url }, &release, .installer, Guarded.download),
    );
    try std.testing.expect(!Guarded.called);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "updates/1.3.200", .{}));
}

test "state JSON writer escapes ASCII control characters" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(tmp_path);
    const state_path = try std.fs.path.join(alloc, &.{ tmp_path, "noctty-test", "update-state.json" });
    defer alloc.free(state_path);

    var state: State = .{
        .last_seen_version = try alloc.dupe(u8, "1.3.101"),
        .staged_installer_path = try alloc.dupe(u8, "a\x00b\x08c\x0Bd\x0Ce\x1Ff"),
    };
    defer state.deinit(alloc);

    try saveState(state_path, &state);
    const contents = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, state_path, alloc, .limited(16 * 1024));
    defer alloc.free(contents);
    try std.testing.expect(std.mem.indexOf(u8, contents, "\\u0000") != null);
    try std.testing.expect(std.mem.indexOf(u8, contents, "\\b") != null);
    try std.testing.expect(std.mem.indexOf(u8, contents, "\\u000b") != null);
    try std.testing.expect(std.mem.indexOf(u8, contents, "\\f") != null);
    try std.testing.expect(std.mem.indexOf(u8, contents, "\\u001f") != null);

    var loaded = try loadState(alloc, state_path);
    defer loaded.deinit(alloc);
    try std.testing.expectEqualStrings(state.staged_installer_path.?, loaded.staged_installer_path.?);
}

test "checksum parser accepts sha256 star filename lines" {
    const digest = try parseExpectedSha256(
        \\d00df00dd00df00dd00df00dd00df00dd00df00dd00df00dd00df00dd00df00d *noctty-1.3.100-windows-x64-setup.exe
        \\00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff *other.exe
    ,
        "noctty-1.3.100-windows-x64-setup.exe",
    );
    try std.testing.expectEqualStrings(
        "d00df00dd00df00dd00df00dd00df00dd00df00dd00df00dd00df00dd00df00d",
        &std.fmt.bytesToHex(digest, .lower),
    );
}

test "checksum parser preserves spaces in manifest paths" {
    const digest = try parseExpectedSha256(
        "d00df00dd00df00dd00df00dd00df00dd00df00dd00df00dd00df00dd00df00d *share/ghostty/themes/12-bit Rainbow\n",
        "share/ghostty/themes/12-bit Rainbow",
    );
    try std.testing.expectEqualStrings(
        "d00df00dd00df00dd00df00dd00df00dd00df00dd00df00dd00df00dd00df00d",
        &std.fmt.bytesToHex(digest, .lower),
    );
}

test "checksum parser rejects missing installer entry" {
    try std.testing.expectError(
        error.InstallerChecksumMissing,
        parseExpectedSha256(
            "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff *other.exe",
            "noctty-1.3.100-windows-x64-setup.exe",
        ),
    );
}

test "checksum parser rejects duplicate installer entries" {
    try std.testing.expectError(
        error.InstallerChecksumDuplicate,
        parseExpectedSha256(
            \\00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff *noctty-1.3.100-windows-x64-setup.exe
            \\ffeeddccbbaa99887766554433221100ffeeddccbbaa99887766554433221100 *noctty-1.3.100-windows-x64-setup.exe
        ,
            "noctty-1.3.100-windows-x64-setup.exe",
        ),
    );
}

test "checksum parser ignores the symbols zip entry beside the installer and portable zip" {
    // From v1.3.133 each architecture's checksum file, and the x64 legacy
    // SHA256SUMS.txt copy older clients read, also lists the symbols zip.
    const checksums =
        \\1111111111111111111111111111111111111111111111111111111111111111 *noctty-1.3.133-windows-x64-portable.zip
        \\2222222222222222222222222222222222222222222222222222222222222222 *noctty-1.3.133-windows-x64-setup.exe
        \\3333333333333333333333333333333333333333333333333333333333333333 *noctty-1.3.133-windows-x64-symbols.zip
    ;
    const installer = try parseExpectedSha256(checksums, "noctty-1.3.133-windows-x64-setup.exe");
    try std.testing.expectEqualStrings(
        "2222222222222222222222222222222222222222222222222222222222222222",
        &std.fmt.bytesToHex(installer, .lower),
    );
    const portable = try parseExpectedSha256(checksums, "noctty-1.3.133-windows-x64-portable.zip");
    try std.testing.expectEqualStrings(
        "1111111111111111111111111111111111111111111111111111111111111111",
        &std.fmt.bytesToHex(portable, .lower),
    );
}

test "http status mapping distinguishes update response failures" {
    try requireOkHttpStatus("test", "https://example.invalid/ok", 0, .ok);
    try std.testing.expectError(
        error.UpdateHttpUnauthorized,
        requireOkHttpStatus("test", "https://example.invalid/unauthorized", 0, .unauthorized),
    );
    try std.testing.expectError(
        error.UpdateHttpForbidden,
        requireOkHttpStatus("test", "https://example.invalid/forbidden", 0, .forbidden),
    );
    try std.testing.expectError(
        error.UpdateHttpNotFound,
        requireOkHttpStatus("test", "https://example.invalid/not-found", 0, .not_found),
    );
    try std.testing.expectError(
        error.UpdateHttpRateLimited,
        requireOkHttpStatus("test", "https://example.invalid/rate-limit", 0, .too_many_requests),
    );
    try std.testing.expectError(
        error.UnexpectedHttpStatus,
        requireOkHttpStatus("test", "https://example.invalid/server-error", 0, .service_unavailable),
    );
    try std.testing.expectError(
        error.UnexpectedHttpStatus,
        requireOkHttpStatus("test", "https://example.invalid/client-error", 0, .bad_request),
    );
}

test "a failed update request logs which request, its status and host, never the rest of its URL" {
    var buf: [512]u8 = undefined;
    // A redirect's target, as a CDN signs it.
    const signed = "https://user:hunter2@objects.example.com:8443/releases/asset.zip?X-Amz-Signature=deadbeef&token=t0k#frag";
    const line = httpFailureLine(&buf, "download", signed, 1, .forbidden);
    try std.testing.expectEqualStrings(
        "download HTTP request failed status=403 phrase=Forbidden host=objects.example.com redirects=1",
        line,
    );
    for ([_][]const u8{ "user", "hunter2", "8443", "releases", "asset", "Signature", "deadbeef", "t0k", "frag" }) |secret| {
        try std.testing.expect(std.mem.indexOf(u8, line, secret) == null);
    }

    // The feed, asked directly.
    try std.testing.expectEqualStrings(
        "release metadata HTTP request failed status=404 phrase=Not Found host=api.github.com redirects=0",
        httpFailureLine(&buf, "release metadata", "https://api.github.com/repos/o/r/releases?per_page=10", 0, .not_found),
    );

    // A host that is not plain text, or no URL at all, is not printed.
    try std.testing.expectEqualStrings("?", logHost("https://exa%0Ample.com/x"));
    try std.testing.expectEqualStrings("?", logHost("https://exa\nmple.com/x"));
    try std.testing.expectEqualStrings("?", logHost("not a url"));
    try std.testing.expectEqualStrings("?", logHost("file:///C:/x"));

    // A line too long for the buffer falls back to words with no URL.
    var small: [16]u8 = undefined;
    try std.testing.expectEqualStrings("update HTTP request failed", httpFailureLine(&small, "download", signed, 0, .forbidden));
}

test "update redirect target resolution accepts absolute HTTPS URL" {
    const alloc = std.testing.allocator;
    const resolved = try resolveRedirectTarget(
        alloc,
        "https://updates.example/releases/latest",
        "https://cdn.example/noctty/latest.json",
    );
    defer alloc.free(resolved);
    try std.testing.expectEqualStrings("https://cdn.example/noctty/latest.json", resolved);
}

test "update redirect target resolution resolves a relative URL" {
    const alloc = std.testing.allocator;
    const resolved = try resolveRedirectTarget(
        alloc,
        "https://updates.example/releases/stable/latest.json",
        "../next.json",
    );
    defer alloc.free(resolved);
    try std.testing.expectEqualStrings("https://updates.example/releases/next.json", resolved);
}

test "update redirect target resolution refuses plaintext HTTP" {
    try std.testing.expectError(
        error.InvalidUpdateUrl,
        resolveRedirectTarget(
            std.testing.allocator,
            "https://updates.example/releases/latest",
            "http://updates.example/releases/latest",
        ),
    );
}

test "update redirect target resolution refuses garbage target" {
    try std.testing.expectError(
        error.InvalidUpdateUrl,
        resolveRedirectTarget(
            std.testing.allocator,
            "https://updates.example/releases/latest",
            "//[",
        ),
    );
}

test "update state stays readable with long mirror URLs and rejects oversized replacements" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(path);
    const state_path = try std.fs.path.join(alloc, &.{ path, "update-state.json" });
    defer alloc.free(state_path);
    const long = try alloc.alloc(u8, max_state_bytes);
    defer alloc.free(long);
    @memset(long, 'a');
    const prefix = "https://mirror.example/";
    @memcpy(long[0..prefix.len], prefix);
    var state: State = .{ .release_feed_url = long[0..8192], .staged_feed_url = long[0..8192], .release_url = long[0..8192] };
    try saveState(state_path, &state);
    state.release_url = long;
    try std.testing.expectError(error.FileTooBig, saveState(state_path, &state));
    var loaded = try loadState(alloc, state_path);
    defer loaded.deinit(alloc);
    try std.testing.expectEqualStrings(long[0..8192], loaded.release_url.?);
}

const test_mirror_options: CheckOptions = .{
    .current_version = .{ .major = 1, .minor = 0, .patch = 0 },
    .release_feed_url = "https://mirror.invalid/latest",
};

fn expectMirrorCheckPreservesStage(alloc: Allocator, path: []const u8) !void {
    const Fake = struct {
        fn fetch(a: Allocator, feed: Feed) !Release {
            return parseFeedResponse(a, feed,
                \\{"tag_name":"v2.0.0","html_url":"https://mirror.invalid/notes"}
            );
        }
    };
    var before = try loadState(alloc, path);
    defer before.deinit(alloc);
    var outcome = try checkLatestStableReleaseWithFetch(alloc, path, test_mirror_options, Fake.fetch);
    defer outcome.deinit(alloc);
    try std.testing.expect(outcome.result == .update_available);
    var after = try loadState(alloc, path);
    defer after.deinit(alloc);
    try std.testing.expectEqualStrings(test_mirror_options.release_feed_url, after.release_feed_url.?);
    try std.testing.expectEqualStrings("2.0.0", after.last_seen_version.?);
    try std.testing.expect(stagedTransactionEqual(&before, &after));
    try std.testing.expectError(error.StagedInstallFeedMismatch, verifyStagedWindowsInstall(alloc, path, test_mirror_options.release_feed_url, .installer));
}

test "a file blocking staging does not prevent checking a new mirror" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "updates", .data = "keep" });
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(root);
    const path = try std.fs.path.join(alloc, &.{ root, "update-state.json" });
    defer alloc.free(path);
    try saveState(path, &.{
        .staged_kind = .installer,
        .staged_version = @constCast("1.3.200"),
        .staged_feed_url = @constCast("https://old.invalid/latest"),
    });
    try std.testing.expectError(error.NotDir, tryLockStaging(alloc, path));
    try expectMirrorCheckPreservesStage(alloc, path);
    try std.testing.expectError(error.NotDir, tryLockStaging(alloc, path));
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("keep", try tmp.dir.readFile(std.testing.io, "updates", &buf));
}

test "update staging, reuse and a feed switch respect a competing installer handoff" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(root);
    const path = try std.fs.path.join(alloc, &.{ root, "update-state.json" });
    defer alloc.free(path);
    const feed: Feed = .{ .url = latest_stable_api_url };
    var release = try StageReuseFake.withInstall(alloc, "1.3.200");
    defer release.deinit(alloc);
    StageReuseFake.reset();
    const installer_path = try std.fs.path.join(alloc, &.{ root, "setup.exe" });
    defer alloc.free(installer_path);
    try saveState(path, &.{
        .staged_version = release.version_text,
        .staged_kind = .installer,
        .staged_installer_path = installer_path,
        .staged_sha256 = @constCast("00"),
    });
    const other = test_mirror_options;
    {
        // The first process is inside ShellExecuteW. The second must
        // return while the lock is still held, including on a cache hit.
        var first = try tryLockStaging(alloc, path);
        defer first.close();
        try std.testing.expectError(error.UpdateStagingBusy, StageReuseFake.stage(alloc, path, &release, .installer));
        try std.testing.expectError(error.UpdateStagingBusy, stageWindowsInstallWithDownloader(alloc, path, feed, &release, .installer, StageReuseFake.download));
        try std.testing.expectError(error.UpdateStagingBusy, expectMirrorCheckPreservesStage(alloc, path));
        try recordStagedApplyRequested(alloc, path, 1234);
    }
    // The work lock is now free, but the next startup still needs the
    // record to decide whether the launched Setup succeeded.
    try expectMirrorCheckPreservesStage(alloc, path);
    try std.testing.expectError(error.InstallerApplyPending, StageReuseFake.stage(alloc, path, &release, .installer));
    try std.testing.expectError(error.InstallerApplyPending, stageWindowsInstallWithDownloader(alloc, path, feed, &release, .installer, StageReuseFake.download));
    try std.testing.expectError(error.InstallerApplyPending, verifyStagedWindowsInstall(alloc, path, feed.url, .installer));
    try std.testing.expectEqual(@as(usize, 0), StageReuseFake.downloads);
    try std.testing.expectEqual(@as(usize, 0), StageReuseFake.verify_calls);
    const failure = (try takeFailedInstallerApply(alloc, path, other.current_version)).?;
    defer alloc.free(failure);
    try std.testing.expect(std.mem.indexOf(u8, failure, release.version_text) != null);
    var state = try loadState(alloc, path);
    defer state.deinit(alloc);
    try state.requireIdleStage();
    try std.testing.expectEqualStrings(other.release_feed_url, state.release_feed_url.?);
    try std.testing.expectEqualStrings(feed.url, state.stagedFeedUrl());

    // Switching back after failed Setup recovery keeps A's stage, even
    // when A is unavailable and B's cached release must be dropped.
    const Offline = struct {
        fn fetch(_: Allocator, _: Feed) !Release {
            return error.TestFeedUnavailable;
        }
    };
    try std.testing.expectError(error.TestFeedUnavailable, checkLatestStableReleaseWithFetch(alloc, path, .{
        .current_version = other.current_version,
        .release_feed_url = feed.url,
    }, Offline.fetch));
    var returned = try loadState(alloc, path);
    defer returned.deinit(alloc);
    try std.testing.expect(stagedTransactionEqual(&state, &returned));
    try std.testing.expect(returned.release_url == null and returned.last_seen_version == null);
}

test "update staging leaves state lock available during stalled download" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(root);
    const state_path = try std.fs.path.join(alloc, &.{ root, "update-state.json" });
    defer alloc.free(state_path);

    var release: Release = .{
        .version_text = try alloc.dupe(u8, "1.3.200"),
        .release_url = try alloc.dupe(u8, "https://example.invalid/releases/1.3.200"),
        .windows_install = .{
            .installer_name = try alloc.dupe(u8, "noctty-1.3.200-windows-x64-setup.exe"),
            .installer_url = try alloc.dupe(u8, "https://example.invalid/stalled-setup.exe"),
            .checksums_url = try alloc.dupe(u8, "https://example.invalid/stalled-checksums.txt"),
        },
    };
    defer release.deinit(alloc);
    try saveState(state_path, &.{
        .last_seen_version = release.version_text,
        .release_feed_url = @constCast(latest_stable_api_url),
    });

    const Stall = struct {
        var entered: std.Io.Event = .unset;
        var continue_event: std.Io.Event = .unset;

        fn download(_: Allocator, _: Feed, _: []const u8, _: []const u8) !void {
            entered.set(std.testing.io);
            continue_event.waitUncancelable(std.testing.io);
            return error.TestDownloadStopped;
        }
    };
    Stall.entered.reset();
    Stall.continue_event.reset();
    const StageContext = struct {
        state_path: []const u8,
        release: *const Release,
        unexpected_error: ?anyerror = null,

        fn run(self: *@This()) void {
            var staged = stageWindowsInstallWithDownloader(
                std.heap.page_allocator,
                self.state_path,
                .{ .url = latest_stable_api_url },
                self.release,
                .installer,
                Stall.download,
            ) catch |err| {
                if (err != error.TestDownloadStopped) {
                    self.unexpected_error = err;
                    Stall.entered.set(std.testing.io);
                }
                return;
            };
            staged.deinit(std.heap.page_allocator);
        }
    };
    var context: StageContext = .{ .state_path = state_path, .release = &release };
    const stage_thread = try std.Thread.spawn(.{}, StageContext.run, .{&context});
    defer {
        Stall.continue_event.set(std.testing.io);
        stage_thread.join();
    }
    Stall.entered.waitUncancelable(std.testing.io);
    if (context.unexpected_error) |err| return err;

    var lock_path_buf: [std.fs.max_path_bytes + ".lock".len]u8 = undefined;
    const lock_path = try std.fmt.bufPrint(&lock_path_buf, "{s}.lock", .{state_path});
    const competing_lock = std.Io.Dir.createFileAbsolute(std.testing.io, lock_path, .{
        .read = true,
        .truncate = false,
        .lock = .exclusive,
        .lock_nonblocking = true,
    }) catch |err| switch (err) {
        error.WouldBlock => null,
        else => return err,
    };
    const state_lock_available = competing_lock != null;
    if (competing_lock) |file| {
        file.close(std.testing.io);
        try recordDismissal(alloc, state_path, "1.3.200", latest_stable_api_url);
    }

    try std.testing.expect(state_lock_available);
    var loaded = try loadState(alloc, state_path);
    defer loaded.deinit(alloc);
    try std.testing.expectEqualStrings("1.3.200", loaded.dismissed_version.?);
}

test "windows install staging rejects relative state path before download" {
    const alloc = std.testing.allocator;
    var release: Release = .{
        .version_text = try alloc.dupe(u8, "1.3.100"),
        .release_url = try alloc.dupe(u8, "https://example.invalid/release"),
        .windows_install = .{
            .installer_name = try alloc.dupe(u8, "noctty-1.3.100-windows-x64-setup.exe"),
            .installer_url = try alloc.dupe(u8, "https://example.invalid/noctty-1.3.100-windows-x64-setup.exe"),
            .checksums_url = try alloc.dupe(u8, "https://example.invalid/SHA256SUMS.txt"),
        },
    };
    defer release.deinit(alloc);

    try std.testing.expectError(
        error.InvalidStatePath,
        stageWindowsInstall(alloc, "relative-update-state.json", .{ .url = latest_stable_api_url }, &release, .installer),
    );
}

test "portable staging fails closed before download without signed manifest asset" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(root);
    const state_path = try std.fs.path.join(alloc, &.{ root, "update-state.json" });
    defer alloc.free(state_path);
    var release: Release = .{
        .version_text = try alloc.dupe(u8, "1.3.200"),
        .release_url = try alloc.dupe(u8, "https://example.invalid/release"),
        .windows_install = .{
            .installer_name = try alloc.dupe(u8, "setup.exe"),
            .installer_url = try alloc.dupe(u8, "https://example.invalid/setup.exe"),
            .portable_name = try alloc.dupe(u8, "noctty-1.3.200-windows-x64-portable.zip"),
            .portable_url = try alloc.dupe(u8, "https://example.invalid/portable.zip"),
            .checksums_url = try alloc.dupe(u8, "https://example.invalid/SHA256SUMS.txt"),
        },
    };
    defer release.deinit(alloc);

    try std.testing.expectError(
        error.PortablePayloadManifestUnavailable,
        stageWindowsInstall(alloc, state_path, .{ .url = latest_stable_api_url }, &release, .portable),
    );
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "updates", .{}));
}

test "portable staging refuses every active apply phase" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(root);
    const state_path = try std.fs.path.join(alloc, &.{ root, "update-state.json" });
    defer alloc.free(state_path);
    var release: Release = .{
        .version_text = try alloc.dupe(u8, "1.3.200"),
        .release_url = try alloc.dupe(u8, "https://example.invalid/release"),
        .windows_install = .{
            .installer_name = try alloc.dupe(u8, "setup.exe"),
            .installer_url = try alloc.dupe(u8, "https://example.invalid/setup.exe"),
            .checksums_url = try alloc.dupe(u8, "https://example.invalid/SHA256SUMS.txt"),
        },
    };
    defer release.deinit(alloc);

    for (std.enums.values(portable_apply.Phase)) |phase| {
        var state: State = .{ .portable_apply_phase = phase };
        try saveState(state_path, &state);
        try std.testing.expectError(
            error.PortableUpdateTransactionActive,
            stageWindowsInstall(alloc, state_path, .{ .url = latest_stable_api_url }, &release, .installer),
        );
    }
}

test "release parser does not invent a portable payload manifest" {
    const alloc = std.testing.allocator;
    const installer_name = try std.fmt.allocPrint(
        alloc,
        "noctty-1.3.100-windows-{s}-setup.exe",
        .{windowsInstallerArch()},
    );
    defer alloc.free(installer_name);
    const portable_name = try std.fmt.allocPrint(
        alloc,
        "noctty-1.3.100-windows-{s}-portable.zip",
        .{windowsInstallerArch()},
    );
    defer alloc.free(portable_name);
    const checksum_name = windowsChecksumsAssetName();
    const body = try std.fmt.allocPrint(
        alloc,
        \\{{
        \\  "tag_name": "v1.3.100",
        \\  "html_url": "https://github.com/amanthanvi/noctty/releases/tag/v1.3.100",
        \\  "assets": [
        \\    {{
        \\      "name": "{s}",
        \\      "browser_download_url": "https://example.invalid/{s}"
        \\    }},
        \\    {{
        \\      "name": "{s}",
        \\      "browser_download_url": "https://example.invalid/{s}"
        \\    }},
        \\    {{
        \\      "name": "{s}",
        \\      "browser_download_url": "https://example.invalid/{s}"
        \\    }}
        \\  ]
        \\}}
    ,
        .{ installer_name, installer_name, portable_name, portable_name, checksum_name, checksum_name },
    );
    defer alloc.free(body);

    var release = try parseLatestStableReleaseResponse(alloc, body);
    defer release.deinit(alloc);

    try std.testing.expect(release.windows_install != null);
    try std.testing.expectEqualStrings(portable_name, release.windows_install.?.portable_name.?);
    const portable_url = try std.fmt.allocPrint(alloc, "https://example.invalid/{s}", .{portable_name});
    defer alloc.free(portable_url);
    try std.testing.expectEqualStrings(portable_url, release.windows_install.?.portable_url.?);
    try std.testing.expect(release.windows_install.?.portable_manifest_name == null);
    try std.testing.expect(release.windows_install.?.portable_manifest_url == null);
}

test "release parser rejects non-HTTPS release URL" {
    try std.testing.expectError(
        error.InvalidUpdateUrl,
        parseLatestStableReleaseResponse(
            std.testing.allocator,
            \\{
            \\  "tag_name": "v1.3.100",
            \\  "html_url": "http://updates.example/releases/1.3.100",
            \\  "assets": []
            \\}
            ,
        ),
    );
}

test "release parser rejects non-HTTPS Windows asset URLs" {
    const alloc = std.testing.allocator;
    const installer_name = try std.fmt.allocPrint(
        alloc,
        "noctty-1.3.100-windows-{s}-setup.exe",
        .{windowsInstallerArch()},
    );
    defer alloc.free(installer_name);
    const checksum_name = windowsChecksumsAssetName();

    const cases = [_]struct {
        installer_scheme: []const u8,
        checksums_scheme: []const u8,
    }{
        .{ .installer_scheme = "http", .checksums_scheme = "https" },
        .{ .installer_scheme = "https", .checksums_scheme = "http" },
    };

    for (cases) |case| {
        const body = try std.fmt.allocPrint(
            alloc,
            \\{{
            \\  "tag_name": "v1.3.100",
            \\  "html_url": "https://updates.example/releases/1.3.100",
            \\  "assets": [
            \\    {{
            \\      "name": "{s}",
            \\      "browser_download_url": "{s}://updates.example/{s}"
            \\    }},
            \\    {{
            \\      "name": "{s}",
            \\      "browser_download_url": "{s}://updates.example/{s}"
            \\    }}
            \\  ]
            \\}}
        ,
            .{
                installer_name,
                case.installer_scheme,
                installer_name,
                checksum_name,
                case.checksums_scheme,
                checksum_name,
            },
        );
        defer alloc.free(body);

        try std.testing.expectError(
            error.InvalidUpdateUrl,
            parseLatestStableReleaseResponse(alloc, body),
        );
    }
}

test "release parser selects windows install candidate when checksum metadata is present" {
    const alloc = std.testing.allocator;
    const installer_name = try std.fmt.allocPrint(
        alloc,
        "noctty-1.3.100-windows-{s}-setup.exe",
        .{windowsInstallerArch()},
    );
    defer alloc.free(installer_name);
    const checksum_name = windowsChecksumsAssetName();
    const body = try std.fmt.allocPrint(
        alloc,
        \\{{
        \\  "tag_name": "v1.3.100",
        \\  "html_url": "https://github.com/amanthanvi/noctty/releases/tag/v1.3.100",
        \\  "assets": [
        \\    {{
        \\      "name": "{s}",
        \\      "browser_download_url": "https://example.invalid/{s}"
        \\    }},
        \\    {{
        \\      "name": "{s}",
        \\      "browser_download_url": "https://example.invalid/{s}"
        \\    }}
        \\  ]
        \\}}
    ,
        .{ installer_name, installer_name, checksum_name, checksum_name },
    );
    defer alloc.free(body);

    var release = try parseLatestStableReleaseResponse(alloc, body);
    defer release.deinit(alloc);

    try std.testing.expect(release.windows_install != null);
    const windows_install = release.windows_install.?;
    try std.testing.expectEqualStrings(installer_name, windows_install.installer_name);
    const installer_url = try std.fmt.allocPrint(alloc, "https://example.invalid/{s}", .{installer_name});
    defer alloc.free(installer_url);
    try std.testing.expectEqualStrings(installer_url, windows_install.installer_url.?);
    const checksum_url = try std.fmt.allocPrint(alloc, "https://example.invalid/{s}", .{checksum_name});
    defer alloc.free(checksum_url);
    try std.testing.expectEqualStrings(checksum_url, windows_install.checksums_url);
}

test "release parser ignores the symbols zip among the release assets" {
    const alloc = std.testing.allocator;
    const installer_name = try std.fmt.allocPrint(
        alloc,
        "noctty-1.3.133-windows-{s}-setup.exe",
        .{windowsInstallerArch()},
    );
    defer alloc.free(installer_name);
    const symbols_name = try std.fmt.allocPrint(
        alloc,
        "noctty-1.3.133-windows-{s}-symbols.zip",
        .{windowsInstallerArch()},
    );
    defer alloc.free(symbols_name);
    const checksum_name = windowsChecksumsAssetName();
    const body = try std.fmt.allocPrint(
        alloc,
        \\{{
        \\  "tag_name": "v1.3.133",
        \\  "html_url": "https://github.com/amanthanvi/noctty/releases/tag/v1.3.133",
        \\  "assets": [
        \\    {{
        \\      "name": "{s}",
        \\      "browser_download_url": "https://example.invalid/symbols.zip"
        \\    }},
        \\    {{
        \\      "name": "{s}",
        \\      "browser_download_url": "https://example.invalid/setup.exe"
        \\    }},
        \\    {{
        \\      "name": "{s}",
        \\      "browser_download_url": "https://example.invalid/checksums.txt"
        \\    }}
        \\  ]
        \\}}
    ,
        .{ symbols_name, installer_name, checksum_name },
    );
    defer alloc.free(body);

    var release = try parseLatestStableReleaseResponse(alloc, body);
    defer release.deinit(alloc);

    try std.testing.expect(release.windows_install != null);
    const windows_install = release.windows_install.?;
    try std.testing.expectEqualStrings("https://example.invalid/setup.exe", windows_install.installer_url.?);
    try std.testing.expectEqualStrings("https://example.invalid/checksums.txt", windows_install.checksums_url);
    try std.testing.expect(windows_install.portable_url == null);
}

test "release parser prefers architecture checksum metadata over legacy x64 metadata" {
    const alloc = std.testing.allocator;
    const installer_name = try std.fmt.allocPrint(
        alloc,
        "noctty-1.3.100-windows-{s}-setup.exe",
        .{windowsInstallerArch()},
    );
    defer alloc.free(installer_name);
    const checksum_name = windowsChecksumsAssetName();
    const body = try std.fmt.allocPrint(
        alloc,
        \\{{
        \\  "tag_name": "v1.3.100",
        \\  "html_url": "https://github.com/amanthanvi/noctty/releases/tag/v1.3.100",
        \\  "assets": [
        \\    {{
        \\      "name": "{s}",
        \\      "browser_download_url": "https://example.invalid/{s}"
        \\    }},
        \\    {{
        \\      "name": "{s}",
        \\      "browser_download_url": "https://example.invalid/arch-checksums.txt"
        \\    }},
        \\    {{
        \\      "name": "{s}",
        \\      "browser_download_url": "https://example.invalid/legacy-checksums.txt"
        \\    }}
        \\  ]
        \\}}
    ,
        .{ installer_name, installer_name, checksum_name, windows_checksums_asset_name_legacy },
    );
    defer alloc.free(body);

    var release = try parseLatestStableReleaseResponse(alloc, body);
    defer release.deinit(alloc);

    try std.testing.expect(release.windows_install != null);
    try std.testing.expectEqualStrings(
        "https://example.invalid/arch-checksums.txt",
        release.windows_install.?.checksums_url,
    );
}

test "release parser accepts legacy checksum metadata for x64 install candidate" {
    if (!std.mem.eql(u8, windowsInstallerArch(), "x64")) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    const installer_name = try std.fmt.allocPrint(
        alloc,
        "noctty-1.3.100-windows-{s}-setup.exe",
        .{windowsInstallerArch()},
    );
    defer alloc.free(installer_name);
    const body = try std.fmt.allocPrint(
        alloc,
        \\{{
        \\  "tag_name": "v1.3.100",
        \\  "html_url": "https://github.com/amanthanvi/noctty/releases/tag/v1.3.100",
        \\  "assets": [
        \\    {{
        \\      "name": "{s}",
        \\      "browser_download_url": "https://example.invalid/{s}"
        \\    }},
        \\    {{
        \\      "name": "{s}",
        \\      "browser_download_url": "https://example.invalid/legacy-checksums.txt"
        \\    }}
        \\  ]
        \\}}
    ,
        .{ installer_name, installer_name, windows_checksums_asset_name_legacy },
    );
    defer alloc.free(body);

    var release = try parseLatestStableReleaseResponse(alloc, body);
    defer release.deinit(alloc);

    try std.testing.expect(release.windows_install != null);
    try std.testing.expectEqualStrings(
        "https://example.invalid/legacy-checksums.txt",
        release.windows_install.?.checksums_url,
    );
}

test "release parser accepts long semver tags for windows install candidate" {
    const alloc = std.testing.allocator;

    var version_text_buf: std.ArrayList(u8) = .empty;
    defer version_text_buf.deinit(alloc);
    try version_text_buf.appendSlice(alloc, "1.3.100-");
    try version_text_buf.appendNTimes(alloc, 'a', 128);
    const version_text = try version_text_buf.toOwnedSlice(alloc);
    defer alloc.free(version_text);

    const installer_name = try std.fmt.allocPrint(
        alloc,
        "noctty-{s}-windows-{s}-setup.exe",
        .{ version_text, windowsInstallerArch() },
    );
    defer alloc.free(installer_name);
    const checksum_name = windowsChecksumsAssetName();

    const body = try std.fmt.allocPrint(
        alloc,
        \\{{
        \\  "tag_name": "v{s}",
        \\  "html_url": "https://github.com/amanthanvi/noctty/releases/tag/v{s}",
        \\  "assets": [
        \\    {{
        \\      "name": "{s}",
        \\      "browser_download_url": "https://example.invalid/{s}"
        \\    }},
        \\    {{
        \\      "name": "{s}",
        \\      "browser_download_url": "https://example.invalid/{s}"
        \\    }}
        \\  ]
        \\}}
    ,
        .{ version_text, version_text, installer_name, installer_name, checksum_name, checksum_name },
    );
    defer alloc.free(body);

    var release = try parseLatestStableReleaseResponse(alloc, body);
    defer release.deinit(alloc);

    try std.testing.expect(release.windows_install != null);
    try std.testing.expectEqualStrings(installer_name, release.windows_install.?.installer_name);
}

test "locked staged installer rejects replacement until launch handoff" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "installer.exe", .{});
    try file.writeStreamingAll(std.testing.io, "test installer bytes");
    file.close(std.testing.io);

    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "installer.exe", std.testing.allocator);
    defer std.testing.allocator.free(path);
    const stage_dir = std.fs.path.dirname(path) orelse return error.InvalidStagedInstallerPath;
    const path_w = try std.unicode.utf8ToUtf16LeAllocZ(std.testing.allocator, path);
    defer std.testing.allocator.free(path_w);

    var locked_stage_dir = try openLockedStageDirectory(stage_dir);
    var locked_stage_dir_open = true;
    defer if (locked_stage_dir_open) locked_stage_dir.close(std.testing.io);

    var locked = try openLockedInstaller(path);
    var locked_open = true;
    defer if (locked_open) locked.close(std.testing.io);

    const renamed_stage_dir = try std.fmt.allocPrint(std.testing.allocator, "{s}.renamed", .{stage_dir});
    defer std.testing.allocator.free(renamed_stage_dir);
    // The held folder shares no delete, so its rename is a sharing violation,
    // which Zig 0.17 retries for about four seconds and reports as `FileBusy`
    // (0.15's `MoveFileExW` gave `Unexpected`; ZIG017-SHARING-BUSY-01).
    try std.testing.expectError(
        error.FileBusy,
        std.Io.Dir.renameAbsolute(stage_dir, renamed_stage_dir, std.testing.io),
    );

    const replacement = win32_sys.CreateFileW(
        path_w.ptr,
        win32_types.GENERIC_WRITE,
        win32_types.FILE_SHARE_READ |
            win32_types.FILE_SHARE_WRITE |
            win32_types.FILE_SHARE_DELETE,
        null,
        win32_types.OPEN_EXISTING,
        win32_types.FILE_ATTRIBUTE_NORMAL,
        null,
    );
    try std.testing.expectEqual(std.os.windows.INVALID_HANDLE_VALUE, replacement);
    try std.testing.expectEqual(
        std.os.windows.Win32Error.SHARING_VIOLATION,
        std.os.windows.GetLastError(),
    );

    locked.close(std.testing.io);
    locked_open = false;
    locked_stage_dir.close(std.testing.io);
    locked_stage_dir_open = false;
    const after_release = win32_sys.CreateFileW(
        path_w.ptr,
        win32_types.GENERIC_WRITE,
        win32_types.FILE_SHARE_READ |
            win32_types.FILE_SHARE_WRITE |
            win32_types.FILE_SHARE_DELETE,
        null,
        win32_types.OPEN_EXISTING,
        win32_types.FILE_ATTRIBUTE_NORMAL,
        null,
    );
    try std.testing.expect(after_release != std.os.windows.INVALID_HANDLE_VALUE);
    _ = std.os.windows.CloseHandle(after_release);
}

test "windows updater publisher SPKI pin allowlist is fail closed" {
    var allowed = pinned_publisher_spki_sha256[0];
    try std.testing.expect(spkiHashInPinSet(&pinned_publisher_spki_sha256, &allowed));

    var rejected = allowed;
    rejected[0] ^= 0xff;
    try std.testing.expect(!spkiHashInPinSet(&pinned_publisher_spki_sha256, &rejected));
}

test "windows updater publisher SPKI pin allowlist accepts every rotation pin" {
    // ADR-0005 rotation ships the next publisher key as a second pin before
    // release signing moves to it, so both entries must be accepted at once.
    var pins = [_][Sha256.digest_length]u8{
        pinned_publisher_spki_sha256[0],
        pinned_publisher_spki_sha256[0],
    };
    pins[1][0] ^= 0xff;
    try std.testing.expect(!std.mem.eql(u8, &pins[0], &pins[1]));

    for (&pins) |*pin| {
        try std.testing.expect(spkiHashInPinSet(&pins, pin));
    }

    var outsider = pins[0];
    outsider[Sha256.digest_length - 1] ^= 0xff;
    try std.testing.expect(!spkiHashInPinSet(&pins, &outsider));

    // Retiring the old pin must stop accepting it, and an empty allowlist
    // must accept nothing.
    try std.testing.expect(spkiHashInPinSet(pins[1..], &pins[1]));
    try std.testing.expect(!spkiHashInPinSet(pins[1..], &pins[0]));
    const empty: []const [Sha256.digest_length]u8 = &.{};
    try std.testing.expect(!spkiHashInPinSet(empty, &pins[0]));
}

test "WinTrust certificate chain entry matches SDK ABI" {
    const expected_size: usize = if (@sizeOf(usize) == 8) 88 else 60;
    const expected_cert_offset: usize = if (@sizeOf(usize) == 8) 8 else 4;
    const expected_chain_offset: usize = if (@sizeOf(usize) == 8) 80 else 56;

    try std.testing.expectEqual(expected_size, @sizeOf(CryptProviderCert));
    try std.testing.expectEqual(expected_cert_offset, @offsetOf(CryptProviderCert, "pCert"));
    try std.testing.expectEqual(expected_chain_offset, @offsetOf(CryptProviderCert, "pChainElement"));
    // wintrust.h uses pshpack8. Both x64 and arm64 index this array at
    // 88-byte intervals, with pasCertChain at offset 16 of the signer.
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(CryptProviderSgnr, "pasCertChain"));
    try std.testing.expectEqual(@as(usize, 12), @offsetOf(CryptProviderSgnr, "csCertChain"));
    try std.testing.expectEqual(@as(usize, if (@sizeOf(usize) == 8) 64 else 44), @sizeOf(CryptProviderSgnr));
    try std.testing.expectEqual(@as(usize, if (@sizeOf(usize) == 8) 40 else 20), @sizeOf(CertContext));
    try std.testing.expectEqual(@sizeOf(usize), @offsetOf(CertContext, "pbCertEncoded"));
    try std.testing.expectEqual(2 * @sizeOf(usize), @offsetOf(CertContext, "cbCertEncoded"));
}

/// Minimal DER envelopes for the identity check after WinVerifyTrust. No
/// private keys, certificate store access or dependency on today's validity.
const PublisherFixture = struct {
    const signing = "\x06\x08\x2b\x06\x01\x05\x05\x07\x03\x03";
    const generic = &[_]u8{ 0x06, 0x0a, 0x2b, 0x06, 0x01, 0x04, 0x01, 0x82, 0x37, 0x61, 0x01, 0x00 };
    const profile = &[_]u8{ 0x06, 0x0e, 0x2b, 0x06, 0x01, 0x04, 0x01, 0x82, 0x37, 0x61, 0x81, 0x00, 0x81, 0x01, 0x03, 0x04 };
    const other = profile[0 .. profile.len - 1] ++ "\x05";
    const eku_id = &[_]u8{ 0x06, 0x03, 0x55, 0x1d, 0x25 };
    const usages = signing ++ generic ++ profile;
    const pins = PublisherPins{
        // SHA-256 of the fixture's key 5 SPKI and key 3 TBSCertificate,
        // calculated independently of the updater's DER reader.
        .spki_sha256 = &.{parseSha256Hex("8004968cce0a6192d87a93466904512c380d534926f97d434351952e5c7846d8") catch unreachable},
        .ekus = &.{ "1.3.6.1.4.1.311.97.8.7.6.5", "1.3.6.1.4.1.311.97.128.129.3.4" },
        .pca_tbs_sha256 = &.{"fb1e14d50b2eeee764ac954111afa4be1c89c195f427fc5401853fff5e599fb7"},
    };

    fn tlv(comptime tag: u8, comptime value: []const u8) []const u8 {
        const header = if (value.len < 128)
            [_]u8{ tag, value.len }
        else
            [_]u8{ tag, 0x81, value.len };
        return header ++ value;
    }

    fn extension(comptime id: []const u8, comptime oids: []const u8) []const u8 {
        return tlv(0x30, id ++ tlv(0x04, tlv(0x30, oids)));
    }

    fn cert(comptime key: u8, comptime extensions: []const u8) CertContext {
        const fields = &[_]u8{ 0xa0, 0x03, 0x02, 0x01, 0x02, 0x02, 0x01, 0x01, 0x30, 0x00, 0x30, 0x00, 0x30, 0x00, 0x30, 0x00 } ++
            &[_]u8{ 0x30, 0x08, 0x30, 0x00, 0x03, 0x04, 0x00, 0xaa, 0xbb } ++ [_]u8{key};
        const ext = if (extensions.len == 0) "" else tlv(0xa3, tlv(0x30, extensions));
        const bytes = tlv(0x30, tlv(0x30, fields ++ ext) ++ &[_]u8{ 0x30, 0x00, 0x03, 0x02, 0x00, 0x01 });
        return .{
            .dwCertEncodingType = 1,
            .pbCertEncoded = bytes.ptr,
            .cbCertEncoded = bytes.len,
            .pCertInfo = null,
            .hCertStore = null,
        };
    }

    fn entry(ctx: *const CertContext) CryptProviderCert {
        var result = std.mem.zeroes(CryptProviderCert);
        result.cbStruct = @sizeOf(CryptProviderCert);
        result.pCert = ctx;
        return result;
    }
};

test "windows updater binds the signer profile to a trusted intermediate PCA across leaf rotation" {
    const F = PublisherFixture;
    const expectError = std.testing.expectError;
    const leaf = comptime F.cert(1, F.extension(F.eku_id, F.usages));
    const renewed = comptime F.cert(2, F.extension(F.eku_id ++ "\x01\x01\xff", F.usages));
    const pca = comptime F.cert(3, "");
    const other = comptime F.cert(4, "");
    const wrong_profile = comptime F.cert(1, F.extension(F.eku_id, F.signing ++ F.generic ++ F.other));
    var chain = [_]CryptProviderCert{ F.entry(&leaf), F.entry(&other), F.entry(&pca), F.entry(&other) };
    try verifyPinnedPublisherChain(0, &chain, F.pins);
    chain[0] = F.entry(&renewed);
    try verifyPinnedPublisherChain(0, &chain, F.pins);
    const bad_digest: i32 = @bitCast(@as(u32, 0x80096010));
    try expectError(error.InvalidAuthenticodeSignature, verifyPinnedPublisherChain(bad_digest, &chain, F.pins));
    try expectError(error.UntrustedUpdatePublisher, verifyPinnedPublisherChain(cert_e_untrusted_root, &chain, F.pins));
    try expectError(error.UntrustedUpdatePublisher, verifyPinnedPublisherChain(0, chain[0..3], F.pins)); // PCA as root
    try expectError(error.UntrustedUpdatePublisher, verifyPinnedPublisherChain(0, chain[0..2], F.pins));
    chain[0] = F.entry(&wrong_profile);
    try expectError(error.UntrustedUpdatePublisher, verifyPinnedPublisherChain(0, &chain, F.pins));
    chain[0] = F.entry(&leaf);
    chain[2] = F.entry(&other);
    try expectError(error.UntrustedUpdatePublisher, verifyPinnedPublisherChain(0, &chain, F.pins));
    chain[1] = F.entry(&pca);
    try verifyPinnedPublisherChain(0, &chain, F.pins);
    chain[2] = F.entry(&pca);
    try expectError(error.UntrustedUpdatePublisher, verifyPinnedPublisherChain(0, &chain, F.pins));
    chain[1].cbStruct -= 1;
    try expectError(error.UpdatePublisherIdentityUnavailable, verifyPinnedPublisherChain(0, &chain, F.pins));
}

test "windows updater requires explicit signed code signing and one subscriber EKU" {
    const F = PublisherFixture;
    const valid = comptime F.extension(F.eku_id, F.usages);
    const bad = comptime [_][]const u8{
        "",
        F.extension(F.eku_id, F.signing ++ F.generic),
        F.extension(F.eku_id, F.profile),
        F.extension("\x06\x03\x55\x1d\x24", F.usages),
        F.extension(F.eku_id ++ "\x01\x01\x00", F.usages),
        F.extension(F.eku_id, F.signing ++ "\x06\x0c\x2b\x06\x01\x04\x01\x82\x37\x61\x00\x00\x00\x00"),
        F.extension(F.eku_id, F.usages ++ F.other),
        valid ++ valid,
        valid ++ "\x30\x02\x06",
        F.extension(F.eku_id, F.usages ++ "\x06\x01\x81"),
        F.extension(F.eku_id, F.usages ++ "\x06\x02\x80\x01"),
        F.extension(F.eku_id, F.usages ++ "\x06\x81\x01\x01"),
        F.extension(F.eku_id, F.usages ++ "\x05\x00"),
        F.tlv(0x30, F.eku_id ++ F.tlv(0x04, F.tlv(0x30, F.usages) ++ "\x00")),
    };
    inline for (bad) |extensions| {
        const leaf = comptime F.cert(1, extensions);
        const der = try F.entry(&leaf).der();
        try std.testing.expect((certificateSubscriberEku(der) catch null) == null);
    }
}

test "windows updater rejects truncated and trailing issuer certificate data" {
    const F = PublisherFixture;
    const pca = comptime F.cert(3, "");
    const der = try F.entry(&pca).der();
    for (0..der.len) |len| {
        try std.testing.expectError(error.InvalidDer, certificateTbs(der[0..len]));
    }
    var trailing: [pca.cbCertEncoded + 1]u8 = undefined;
    @memcpy(trailing[0..der.len], der);
    trailing[der.len] = 0;
    try std.testing.expectError(error.InvalidDer, certificateTbs(&trailing));
}

test "windows updater still allows only the pinned legacy key to anchor an untrusted root" {
    const F = PublisherFixture;
    const legacy = comptime F.cert(5, "");
    const other = comptime F.cert(4, "");
    const chain = [_]CryptProviderCert{F.entry(&legacy)};
    try verifyPinnedPublisherChain(0, &chain, F.pins);
    try verifyPinnedPublisherChain(cert_e_untrusted_root, &chain, F.pins);
    try std.testing.expectError(error.InvalidAuthenticodeSignature, verifyPinnedPublisherChain(-1, &chain, F.pins));
    try std.testing.expectError(error.UntrustedUpdatePublisher, verifyPinnedPublisherChain(cert_e_untrusted_root, &.{F.entry(&other)}, F.pins));
    try std.testing.expectError(error.UpdatePublisherIdentityUnavailable, verifyPinnedPublisherChain(0, &.{}, F.pins));
}

test "windows updater publisher pin only overrides untrusted root" {
    try std.testing.expect(authenticodeStatusAllowsPinnedPublisherCheck(0));
    try std.testing.expect(authenticodeStatusAllowsPinnedPublisherCheck(cert_e_untrusted_root));
    try std.testing.expect(!authenticodeStatusAllowsPinnedPublisherCheck(@bitCast(@as(u32, 0x800B0100))));
}

test "windows updater extracts SPKI hash from certificate DER" {
    const cert_der = [_]u8{
        0x30, 0x1d,
        0x30, 0x15,
        0x02, 0x01,
        0x01, 0x30,
        0x00, 0x30,
        0x00, 0x30,
        0x00, 0x30,
        0x00, 0x30,
        0x08, 0x30,
        0x00, 0x03,
        0x04, 0x00,
        0xaa, 0xbb,
        0xcc, 0x30,
        0x00, 0x03,
        0x02, 0x00,
        0x00,
    };
    const spki_der = cert_der[15..25];

    var hasher = Sha256.init(.{});
    hasher.update(spki_der);
    var expected: [Sha256.digest_length]u8 = undefined;
    hasher.final(&expected);

    const actual = try certificateSpkiSha256(&cert_der);
    try std.testing.expectEqualSlices(u8, &expected, &actual);
}

test "DER element rejects overflowing offsets and lengths" {
    const short = [_]u8{ der_tag_sequence, 0 };
    try std.testing.expectError(error.InvalidDer, readDerElement(&short, std.math.maxInt(usize)));

    const maximal_length = [_]u8{
        der_tag_sequence, 0x88,
        0xff,             0xff,
        0xff,             0xff,
        0xff,             0xff,
        0xff,             0xff,
    };
    try std.testing.expectError(error.InvalidDer, readDerElement(&maximal_length, 0));
}

test "portable payload PEs are publisher-pinned except the bundled ConPTY pair" {
    // The pair Microsoft signs, verified against conpty-redist.json instead.
    for (conpty_redist.entries) |expected| {
        switch (portableBinaryTrust(expected.payload_relative_path)) {
            .pinned_conpty => |pin| try std.testing.expectEqualSlices(
                u8,
                &expected.sha256,
                &pin.sha256,
            ),
            .pinned_publisher => return error.TestUnexpectedResult,
        }
    }

    // Everything noctty builds and signs, plus anything unexpected, keeps the
    // publisher pin. This list mirrors Get-WindowsSignedRuntimePayloads in
    // scripts/common.ps1 with the portable-ZIP "noctty/" prefix removed.
    for ([_][]const u8{
        "noctty.exe",
        "noctty.com",
        "noctty-terminal-handoff-proxy.dll",
        "share/conpty.dll",
        "attacker.dll",
    }) |relative| {
        switch (portableBinaryTrust(relative)) {
            .pinned_publisher => {},
            .pinned_conpty => return error.TestUnexpectedResult,
        }
    }
}

test "portable managed entries cover every pinned ConPTY file" {
    // A pinned file the payload verifier does not treat as managed would be
    // rejected as an unmanaged payload file before its pin is ever checked.
    for (conpty_redist.entries) |entry| {
        try std.testing.expect(
            portable_apply.isManagedRelativePath(entry.payload_relative_path),
        );
    }
}

test "portable ConPTY pin rejects bytes that are not the pinned redistributable" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const contents = "not the Microsoft ConPTY redistributable";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "conpty.dll", .data = contents });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "conpty.dll", alloc);
    defer alloc.free(path);

    const pinned = conpty_redist.find("conpty.dll").?;
    try std.testing.expectError(
        error.UntrustedConPtyRedistributable,
        verifyPinnedConPtyHash(path, &pinned.sha256),
    );

    // The same comparison accepts the bytes the pin actually names.
    var matching: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(contents, &matching, .{});
    try verifyPinnedConPtyHash(path, &matching);
}
