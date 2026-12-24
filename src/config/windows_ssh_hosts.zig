const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const global = @import("../global.zig");
const redact = @import("../os/redact.zig");
const win = @import("../os/windows.zig");
const win32_sys = @import("../apprt/win32/sys.zig");
const windows_ext = @import("../os/windows_ext.zig");
const thread_role = @import("../sync/thread_role.zig");
const log = std.log.scoped(.windows_ssh_hosts);

pub const max_hosts: usize = 256;
pub const max_file_size: usize = 1024 * 1024;
pub const max_alias_len: usize = 255;
pub const max_include_files: usize = 16;
/// Wall-clock budget for one discovery's config reads. Tests read small
/// local files on a machine that may be busy compiling, where 50 ms can pass
/// before the reader thread runs; the bounded-read tests pass their own.
const ssh_config_read_budget_ns: u64 = if (builtin.is_test)
    10 * std.time.ns_per_s
else
    50 * std.time.ns_per_ms;

var read_warning_mutex: std.Io.Mutex = .init;
var read_warning_logged = false;
var ssh_config_read_in_progress: std.atomic.Value(bool) = .init(false);

pub const Host = struct {
    alias: []const u8,

    pub fn deinit(self: *Host, alloc: Allocator) void {
        alloc.free(self.alias);
    }
};

pub fn deinitHosts(alloc: Allocator, hosts: []Host) void {
    for (hosts) |*host| host.deinit(alloc);
    alloc.free(hosts);
}

pub fn parse(alloc: Allocator, contents: []const u8) ![]Host {
    var hosts: std.ArrayList(Host) = .empty;
    errdefer deinitHostList(alloc, &hosts);
    try parseInto(alloc, &hosts, contents, null, 0);
    return try hosts.toOwnedSlice(alloc);
}

/// Resolves the directory `ssh` itself expands `~` to on Windows: `%USERPROFILE%`,
/// falling back to the profile known folder.
///
/// Deliberately NOT `homedir.home`, which prefers `HOMEDRIVE`+`HOMEPATH`. On a
/// domain-joined machine with a redirected home those point at a network share,
/// so we would parse a different config than Win32-OpenSSH reads and list
/// aliases `ssh` cannot resolve.
pub fn userProfileDir(buf: []u8) !?[]const u8 {
    if (global.environ().getWindows(std.unicode.utf8ToUtf16LeStringLiteral("USERPROFILE"))) |value| {
        if (value.len > 0) {
            if (std.unicode.calcWtf8Len(value) > buf.len) return error.BufferTooSmall;
            return buf[0..std.unicode.wtf16LeToWtf8(buf, value)];
        }
    }
    return try windows_ext.knownFolderPathUtf8(&windows_ext.FOLDERID_Profile, buf);
}

/// `complete`, when given, is set false when the read budget ran out with a
/// config file unread: the hosts returned are real, and some may be missing.
/// A file that is absent or cannot be read is a whole answer.
pub fn load(alloc: Allocator, complete: ?*bool) ![]Host {
    var home_buf: [std.fs.max_path_bytes]u8 = undefined;
    const home_dir = (userProfileDir(&home_buf) catch null) orelse
        return try alloc.alloc(Host, 0);
    return try loadFromHome(alloc, home_dir, complete);
}

fn loadFromHome(alloc: Allocator, home_dir: []const u8, complete: ?*bool) ![]Host {
    const ssh_dir = try std.fs.path.join(alloc, &.{ home_dir, ".ssh" });
    defer alloc.free(ssh_dir);
    const config_path = try std.fs.path.join(alloc, &.{ ssh_dir, "config" });
    defer alloc.free(config_path);

    var hosts: std.ArrayList(Host) = .empty;
    errdefer deinitHostList(alloc, &hosts);
    var load_context: LoadContext = .{
        .alloc = alloc,
        .home_dir = home_dir,
        .ssh_dir = ssh_dir,
        .hosts = &hosts,
        .ssh_config_read_started_ns = std.Io.Timestamp.now(global.io(), .real).toNanoseconds(),
        .complete = complete,
    };
    try load_context.parseFile(config_path, 0);
    // Another discovery was reading a config file at the same moment, so
    // this list may be missing hosts. Say so instead of returning it as
    // the whole answer; the caller marks its discovery incomplete.
    if (load_context.busy) return error.SshConfigReadBusy;
    return try hosts.toOwnedSlice(alloc);
}

const LoadContext = struct {
    const ReadResult = union(enum) {
        contents: []u8,
        missing,
        skipped,
        budget_exhausted,
    };

    alloc: Allocator,
    home_dir: []const u8,
    ssh_dir: []const u8,
    hosts: *std.ArrayList(Host),
    includes_read: usize = 0,
    ssh_config_read_started_ns: i128,
    /// A file was skipped because another read was in progress.
    busy: bool = false,
    /// Set false when the budget ran out with a file unread.
    complete: ?*bool = null,

    fn parseFile(self: *LoadContext, path: []const u8, depth: u8) Allocator.Error!void {
        const contents = switch (try self.readFileWithinBudget(path)) {
            .contents => |value| value,
            .missing, .skipped, .budget_exhausted => return,
        };
        defer self.alloc.free(contents);
        try parseInto(self.alloc, self.hosts, contents, self, depth);
    }

    fn readFileWithinBudget(self: *LoadContext, path: []const u8) Allocator.Error!ReadResult {
        const elapsed_ns = @max(std.Io.Timestamp.now(global.io(), .real).toNanoseconds() - self.ssh_config_read_started_ns, 0);
        if (elapsed_ns >= ssh_config_read_budget_ns) return self.outOfBudget();
        const remaining_ns: u64 = @intCast(ssh_config_read_budget_ns - elapsed_ns);
        const contents = readSshConfigFileBounded(
            self.alloc,
            path,
            remaining_ns,
            readFile,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.FileNotFound => return .missing,
            error.SshConfigReadBusy => {
                self.busy = true;
                return .skipped;
            },
            else => {
                warnReadOnce(path, err);
                return .skipped;
            },
        } orelse {
            warnReadOnce(path, error.SshConfigReadTimedOut);
            return self.outOfBudget();
        };
        return .{ .contents = contents };
    }

    /// A slow file may still hold hosts, so the list is not the whole
    /// answer and the caller's discovery is tried again.
    fn outOfBudget(self: *LoadContext) ReadResult {
        if (self.complete) |value| value.* = false;
        return .budget_exhausted;
    }

    fn parseIncludes(self: *LoadContext, value: []const u8, depth: u8) Allocator.Error!void {
        if (depth >= 1) return;

        var paths: SshArgIterator = .{ .value = value };
        while (try paths.next(self.alloc)) |raw_path| {
            defer self.alloc.free(raw_path);
            if (raw_path.len == 0) continue;
            if (hasGlobMetacharacter(raw_path)) {
                warnReadOnce(raw_path, error.GlobIncludeUnsupported);
                continue;
            }
            // Reject known remote/device paths before the bounded worker opens
            // them. An uncapped include count would still multiply worker and
            // filesystem overhead on every profile refresh.
            if (isUnsupportedIncludePath(raw_path)) {
                warnReadOnce(raw_path, error.UnsupportedIncludePath);
                continue;
            }
            if (self.includes_read >= max_include_files) return;
            self.includes_read += 1;

            const path = if (std.mem.startsWith(u8, raw_path, "~/") or
                std.mem.startsWith(u8, raw_path, "~\\"))
                try std.fs.path.join(self.alloc, &.{ self.home_dir, raw_path[2..] })
            else if (std.fs.path.isAbsolute(raw_path))
                try self.alloc.dupe(u8, raw_path)
            else
                try std.fs.path.join(self.alloc, &.{ self.ssh_dir, raw_path });
            defer self.alloc.free(path);

            const contents = switch (try self.readFileWithinBudget(path)) {
                .contents => |contents| contents,
                .missing, .skipped => continue,
                .budget_exhausted => return,
            };
            defer self.alloc.free(contents);
            try parseInto(self.alloc, self.hosts, contents, self, depth + 1);
            if (self.hosts.items.len >= max_hosts) return;
        }
    }
};

const Directive = struct {
    keyword: []const u8,
    value: []const u8,
};

/// Tokenizes the argument portion of an OpenSSH configuration directive.
/// Double quotes may begin anywhere in an argument, are removed, and group
/// whitespace until the matching quote. An unterminated quote consumes the
/// remainder, matching OpenSSH's `strdelim` behavior. Backslashes and single
/// quotes remain literal so Windows paths are not corrupted.
const SshArgIterator = struct {
    value: []const u8,
    index: usize = 0,
    backslash_escape: bool = false,

    fn next(self: *SshArgIterator, alloc: Allocator) Allocator.Error!?[]u8 {
        while (self.index < self.value.len and
            (self.value[self.index] == ' ' or self.value[self.index] == '\t')) : (self.index += 1)
        {}
        if (self.index >= self.value.len) return null;

        var token: std.ArrayList(u8) = .empty;
        errdefer token.deinit(alloc);
        var quoted = false;
        while (self.index < self.value.len) {
            const c = self.value[self.index];
            if (self.backslash_escape and c == '\\' and self.index + 1 < self.value.len) {
                try token.append(alloc, self.value[self.index + 1]);
                self.index += 2;
                continue;
            }
            if (c == '"') {
                quoted = !quoted;
                self.index += 1;
                continue;
            }
            if (!quoted and (c == ' ' or c == '\t')) break;
            try token.append(alloc, c);
            self.index += 1;
        }
        return try token.toOwnedSlice(alloc);
    }
};

fn parseInto(
    alloc: Allocator,
    hosts: *std.ArrayList(Host),
    raw_contents: []const u8,
    load_context: ?*LoadContext,
    depth: u8,
) Allocator.Error!void {
    const contents = if (std.mem.startsWith(u8, raw_contents, "\xEF\xBB\xBF"))
        raw_contents[3..]
    else
        raw_contents;
    var in_conditional_block = false;
    var lines = std.mem.splitScalar(u8, contents, '\n');
    while (lines.next()) |raw_line| {
        const directive = parseDirective(raw_line) orelse continue;
        if (std.ascii.eqlIgnoreCase(directive.keyword, "match")) {
            in_conditional_block = true;
            continue;
        }
        if (std.ascii.eqlIgnoreCase(directive.keyword, "include")) {
            // Includes inside Host or Match blocks are conditional on runtime
            // state we do not evaluate, so they are skipped rather than
            // exposing aliases that `ssh <alias>` may not actually resolve.
            if (!in_conditional_block) {
                if (load_context) |context| try context.parseIncludes(directive.value, depth);
            }
            continue;
        }
        if (!std.ascii.eqlIgnoreCase(directive.keyword, "host")) continue;

        in_conditional_block = true;
        var aliases: SshArgIterator = .{ .value = directive.value, .backslash_escape = true };
        while (try aliases.next(alloc)) |alias| {
            defer alloc.free(alias);
            if (hosts.items.len >= max_hosts) break;
            if (!isConnectableAlias(alias)) continue;
            // Repeated stanzas for one alias are legal ssh_config, but a
            // second entry would collide on the palette's stable id and
            // could exhaust `max_hosts` ahead of later unique aliases.
            if (containsAlias(hosts.items, alias)) continue;
            try hosts.ensureUnusedCapacity(alloc, 1);
            hosts.appendAssumeCapacity(.{ .alias = try alloc.dupe(u8, alias) });
        }
    }
}

fn parseDirective(raw_line: []const u8) ?Directive {
    var line = std.mem.trim(u8, raw_line, " \t\r");
    if (line.len == 0 or line[0] == '#') return null;
    if (sshCommentStart(line)) |comment_start| {
        line = std.mem.trimEnd(u8, line[0..comment_start], " \t\r");
    }
    if (line.len == 0) return null;

    var keyword_end: usize = 0;
    while (keyword_end < line.len and
        line[keyword_end] != '=' and
        line[keyword_end] != ' ' and
        line[keyword_end] != '\t') : (keyword_end += 1)
    {}
    if (keyword_end == 0) return null;

    var value_start = keyword_end;
    while (value_start < line.len and
        (line[value_start] == ' ' or line[value_start] == '\t')) : (value_start += 1)
    {}
    if (value_start < line.len and line[value_start] == '=') value_start += 1;
    while (value_start < line.len and
        (line[value_start] == ' ' or line[value_start] == '\t')) : (value_start += 1)
    {}

    return .{
        .keyword = line[0..keyword_end],
        .value = std.mem.trimEnd(u8, line[value_start..], " \t\r"),
    };
}

fn sshCommentStart(line: []const u8) ?usize {
    var quoted = false;
    for (line, 0..) |c, i| {
        if (c == '"') {
            quoted = !quoted;
            continue;
        }
        if (c == '#' and !quoted and
            (i == 0 or line[i - 1] == ' ' or line[i - 1] == '\t'))
        {
            return i;
        }
    }
    return null;
}

fn containsAlias(hosts: []const Host, alias: []const u8) bool {
    for (hosts) |host| {
        if (std.mem.eql(u8, host.alias, alias)) return true;
    }
    return false;
}

/// An accepted alias is passed to `ssh.exe` as one literal argv element, so a
/// leading `-` (which would become an ssh option) is refused. The shell
/// metacharacters are refused as well: an explicit `shell-integration` mode can
/// still rewrite a direct argv into a `cmd.exe /C` string elsewhere in the
/// launch path, where `&` or `|` would separate commands.
fn isConnectableAlias(alias: []const u8) bool {
    if (alias.len == 0 or alias.len > max_alias_len) return false;
    if (alias[0] == '-') return false;
    for (alias) |c| {
        if (std.mem.indexOfScalar(u8, "*?!'\"&|<>^%();,$`", c) != null) return false;
        if (std.ascii.isWhitespace(c) or std.ascii.isControl(c)) return false;
        // `std.ascii.isControl` stops at 0x7F, so 0x80-0xFF would otherwise
        // pass through into display strings that are converted to UTF-16.
        if (c >= 0x80) return false;
    }
    return true;
}

const DRIVE_REMOTE: u32 = 4;

extern "kernel32" fn GetDriveTypeW(root_path: ?[*:0]const u16) callconv(.winapi) u32;

/// Every include path we refuse to open from the UI thread.
fn isUnsupportedIncludePath(path: []const u8) bool {
    return isRemoteOrDevicePath(path) or isRemoteDriveLetter(path);
}

/// UNC (`\\server\share`) and device (`\\?\`, `\\.\`) namespaces, in either
/// slash spelling.
fn isRemoteOrDevicePath(path: []const u8) bool {
    if (path.len < 2) return false;
    const a = path[0];
    const b = path[1];
    return (a == '\\' or a == '/') and (b == '\\' or b == '/');
}

/// The `X` of an `X:\` or `X:/` absolute path, uppercased. Null for anything
/// else, including a bare `X:` relative-to-current-directory spelling, which
/// `std.fs.path.isAbsolute` also rejects.
fn driveLetter(path: []const u8) ?u8 {
    if (path.len < 3) return null;
    if (!std.ascii.isAlphabetic(path[0])) return null;
    if (path[1] != ':') return null;
    if (path[2] != '\\' and path[2] != '/') return null;
    return std.ascii.toUpper(path[0]);
}

/// A mapped network drive (`Z:\ssh\hosts.conf`) is syntactically a plain local
/// absolute path, so `isRemoteOrDevicePath` cannot see it. Opening one whose
/// SMB server is gone blocks the UI thread for a full network timeout.
///
/// `GetDriveTypeW` answers from the process's local mount table and does not
/// contact the server, so it cannot itself block on a dead mapping.
///
/// This does NOT cover a directory junction or a `subst` alias whose target is
/// remote: those report the drive type of the letter, not of the target.
fn isRemoteDriveLetter(path: []const u8) bool {
    if (comptime builtin.os.tag != .windows) {
        return false;
    } else {
        const letter = driveLetter(path) orelse return false;
        const root = [_]u16{ letter, ':', '\\', 0 };
        return GetDriveTypeW(root[0..3 :0]) == DRIVE_REMOTE;
    }
}

fn hasGlobMetacharacter(path: []const u8) bool {
    return std.mem.indexOfAny(u8, path, "*?[]") != null;
}

/// The Io of the SSH config read and its wait. The reader thread is detached
/// and can outlive its caller, and the global state at exit (`global.deinit`
/// tears its Io down), so both sides take std's blocking process-lifetime
/// instance rather than `global.io()`; 0.15's mutex, condition and file calls
/// needed no Io. Tests take `std.testing.io`.
fn readerIo() std.Io {
    if (builtin.is_test) return std.testing.io;
    return std.Io.Threaded.global_single_threaded.io();
}

fn readFile(alloc: Allocator, path: []const u8) ![]u8 {
    const io = readerIo();
    const file = try std.Io.Dir.openFileAbsolute(io, path, .{ .allow_directory = false });
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.size > max_file_size) return error.FileTooBig;
    var reader = file.reader(io, &.{});
    return reader.interface.allocRemaining(alloc, .limited(max_file_size)) catch |err| switch (err) {
        error.ReadFailed => return reader.err.?,
        error.StreamTooLong => return error.FileTooBig,
        error.OutOfMemory => return error.OutOfMemory,
    };
}

const ReadFileFn = *const fn (Allocator, []const u8) anyerror![]u8;

const AsyncSshConfigRead = struct {
    refs: std.atomic.Value(u32) = .init(2),
    mutex: std.Io.Mutex = .init,
    done_cond: std.Io.Condition = .init,
    done: bool = false,
    path: []u8,
    read_fn: ReadFileFn,
    data: ?[]u8 = null,
    err: ?anyerror = null,

    fn release(self: *@This()) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        const alloc = std.heap.page_allocator;
        alloc.free(self.path);
        if (self.data) |data| alloc.free(data);
        alloc.destroy(self);
    }

    fn run(self: *@This()) void {
        const role_scope = thread_role.enter(.{ .worker = "ssh-config" });
        defer role_scope.exit();
        const alloc = std.heap.page_allocator;
        const result = self.read_fn(alloc, self.path);

        const io = readerIo();
        self.mutex.lockUncancelable(io);
        if (result) |data| {
            self.data = data;
        } else |err| {
            self.err = err;
        }
        ssh_config_read_in_progress.store(false, .release);
        self.done = true;
        self.done_cond.broadcast(io);
        self.mutex.unlock(io);

        self.release();
    }
};

/// Runs an SSH config open away from the caller and waits only for the
/// remaining per-refresh budget. A timed-out worker owns all of its memory
/// until it finishes. Only one may exist at a time, so a dead network mapping cannot
/// create an unbounded thread or allocation leak across picker refreshes.
fn readSshConfigFileBounded(
    alloc: Allocator,
    path: []const u8,
    timeout_ns: u64,
    read_fn: ReadFileFn,
) !?[]u8 {
    if (timeout_ns == 0) return null;
    if (ssh_config_read_in_progress.cmpxchgStrong(false, true, .acq_rel, .acquire) != null) {
        return error.SshConfigReadBusy;
    }

    const worker_alloc = std.heap.page_allocator;
    const owned_path = worker_alloc.dupe(u8, path) catch |err| {
        ssh_config_read_in_progress.store(false, .release);
        return err;
    };
    const request = worker_alloc.create(AsyncSshConfigRead) catch |err| {
        worker_alloc.free(owned_path);
        ssh_config_read_in_progress.store(false, .release);
        return err;
    };
    request.* = .{ .path = owned_path, .read_fn = read_fn };

    const thread = std.Thread.spawn(.{}, AsyncSshConfigRead.run, .{request}) catch |err| {
        request.refs.store(1, .monotonic);
        ssh_config_read_in_progress.store(false, .release);
        request.release();
        return err;
    };
    thread.detach();
    defer request.release();

    const io = readerIo();
    request.mutex.lockUncancelable(io);
    if (!request.done) {
        request.done_cond.waitTimeout(io, &request.mutex, .{ .duration = .{
            .raw = .fromNanoseconds(timeout_ns),
            .clock = .awake,
        } }) catch {
            request.mutex.unlock(io);
            return null;
        };
    }
    if (!request.done) {
        request.mutex.unlock(io);
        return null;
    }
    const data = request.data;
    request.data = null;
    const read_err = request.err;
    request.mutex.unlock(io);

    if (read_err) |err| return err;
    const worker_data = data orelse return error.UnexpectedEmptyRead;
    defer worker_alloc.free(worker_data);
    return try alloc.dupe(u8, worker_data);
}

fn warnReadOnce(path: []const u8, err: anyerror) void {
    read_warning_mutex.lockUncancelable(global.io());
    defer read_warning_mutex.unlock(global.io());
    if (read_warning_logged) return;
    read_warning_logged = true;
    var buf: [128]u8 = undefined;
    log.warn("{s}", .{readWarning(&buf, path, err)});
}

/// What the log says of a config file that was not read. Its path names the
/// user's folders, so the line says how long the path is.
fn readWarning(buf: []u8, path: []const u8, err: anyerror) []const u8 {
    return std.fmt.bufPrint(buf, "SSH config unreadable path={f} err={}", .{ redact.bytes(path), err }) catch "SSH config unreadable";
}

fn deinitHostList(alloc: Allocator, hosts: *std.ArrayList(Host)) void {
    for (hosts.items) |*host| host.deinit(alloc);
    hosts.deinit(alloc);
}

test "ssh config parses concrete aliases and ignores non-Host directives" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const hosts = try parse(
        alloc,
        "\xEF\xBB\xBF# comment\r\n" ++
            "  hOsT alpha beta *.example !blocked ?single -oProxyCommand=calc \"quoted\" bad\x01alias # trailing\r\n" ++
            "HostName=server.example.com\r\n" ++
            "USER alice\r\n" ++
            "pOrT = 2222\r\n" ++
            "IdentityFile ignored\r\n" ++
            "Host gamma\r\n" ++
            "HostName gamma.example.com\r\n" ++
            "Match host gamma\r\n" ++
            "User must-not-leak\r\n" ++
            "Host delta epsilon\r\n" ++
            "Port 2200\r\n",
    );
    defer deinitHosts(alloc, hosts);

    try testing.expectEqual(@as(usize, 6), hosts.len);
    try testing.expectEqualStrings("alpha", hosts[0].alias);
    try testing.expectEqualStrings("beta", hosts[1].alias);
    try testing.expectEqualStrings("quoted", hosts[2].alias);
    try testing.expectEqualStrings("gamma", hosts[3].alias);
    try testing.expectEqualStrings("delta", hosts[4].alias);
    try testing.expectEqualStrings("epsilon", hosts[5].alias);
}

test "ssh config rejects non-ascii aliases that would reach a UTF-16 conversion" {
    const testing = std.testing;
    const alloc = testing.allocator;
    // 0xFF is neither ASCII control nor ASCII whitespace, and a lone 0xFF is
    // not valid UTF-8, so this must not survive into a display string.
    const hosts = try parse(alloc, "Host prod\xff latin\xe9 safe\n");
    defer deinitHosts(alloc, hosts);

    try testing.expectEqual(@as(usize, 1), hosts.len);
    try testing.expectEqualStrings("safe", hosts[0].alias);
    for (hosts) |host| try testing.expect(std.unicode.utf8ValidateSlice(host.alias));
}

test "ssh config rejects option-shaped quoted and control aliases" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const hosts = try parse(
        alloc,
        "Host -oProxyCommand=calc -p2222 \"quoted alias\" 'single quoted' escaped\\ alias control\x7falias safe\n",
    );
    defer deinitHosts(alloc, hosts);

    try testing.expectEqual(@as(usize, 1), hosts.len);
    try testing.expectEqualStrings("safe", hosts[0].alias);
}

test "ssh config rejects shell metacharacter and overlong aliases" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const long = try alloc.alloc(u8, max_alias_len + 1);
    defer alloc.free(long);
    @memset(long, 'a');
    const source = try std.fmt.allocPrint(
        alloc,
        "Host safe&calc.exe piped|calc redirect>out sub$(calc) semi;calc {s} safe\n",
        .{long},
    );
    defer alloc.free(source);

    const hosts = try parse(alloc, source);
    defer deinitHosts(alloc, hosts);

    try testing.expectEqual(@as(usize, 1), hosts.len);
    try testing.expectEqualStrings("safe", hosts[0].alias);
}

test "ssh config preserves case-distinct aliases and deduplicates exact repeats" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const hosts = try parse(
        alloc,
        "Host prod\nHostName one.example.com\nHost PROD staging\nHostName two.example.com\nHost prod\n",
    );
    defer deinitHosts(alloc, hosts);

    try testing.expectEqual(@as(usize, 3), hosts.len);
    try testing.expectEqualStrings("prod", hosts[0].alias);
    try testing.expectEqualStrings("PROD", hosts[1].alias);
    try testing.expectEqualStrings("staging", hosts[2].alias);
}

test "ssh config caps total concrete aliases" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(alloc);
    for (0..max_hosts + 32) |index| {
        const line = try std.fmt.allocPrint(alloc, "Host host-{d}\n", .{index});
        defer alloc.free(line);
        try source.appendSlice(alloc, line);
    }

    const hosts = try parse(alloc, source.items);
    defer deinitHosts(alloc, hosts);
    try testing.expectEqual(max_hosts, hosts.len);
}

test "ssh config parser cleans up every allocation failure" {
    const testing = std.testing;
    const run = struct {
        fn parseFixture(alloc: Allocator, contents: []const u8) !void {
            const hosts = try parse(alloc, contents);
            defer deinitHosts(alloc, hosts);
        }
    }.parseFixture;

    try testing.checkAllAllocationFailures(
        testing.allocator,
        run,
        .{"Host alpha beta\nHostName server.example.com\nUser deploy\nPort 2222\n"},
    );
}

test "ssh config loads one include level and resolves supported paths" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, ".ssh");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".ssh/relative.conf", .data = "Include nested.conf\nHost relative\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".ssh/nested.conf", .data = "Host nested\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".ssh/tilde.conf", .data = "Host tilde\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".ssh/absolute.conf", .data = "Host absolute\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".ssh/globbed.conf", .data = "Host globbed\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".ssh/matched.conf", .data = "Host matched\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".ssh/host-scoped.conf", .data = "Host leaked\n" });

    const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(home);
    const absolute = try tmp.dir.realPathFileAlloc(std.testing.io, ".ssh/absolute.conf", alloc);
    defer alloc.free(absolute);
    const root = try std.fmt.allocPrint(
        alloc,
        "Include relative.conf\nInclude ~/.ssh/tilde.conf\nInclude {s}\nInclude *.conf\nHost scoped\nInclude host-scoped.conf\nMatch all\nInclude matched.conf\nHost root\n",
        .{absolute},
    );
    defer alloc.free(root);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".ssh/config", .data = root });

    const hosts = try loadFromHome(alloc, home, null);
    defer deinitHosts(alloc, hosts);
    try testing.expectEqual(@as(usize, 5), hosts.len);
    try testing.expectEqualStrings("relative", hosts[0].alias);
    try testing.expectEqualStrings("tilde", hosts[1].alias);
    try testing.expectEqualStrings("absolute", hosts[2].alias);
    try testing.expectEqualStrings("scoped", hosts[3].alias);
    try testing.expectEqualStrings("root", hosts[4].alias);
}

test "ssh config argument tokenizer follows OpenSSH quote boundaries" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var quoted: SshArgIterator = .{ .value = "\"C:\\Users\\Jane Doe\\.ssh\\work hosts\" plain.conf" };
    const quoted_path = (try quoted.next(alloc)).?;
    defer alloc.free(quoted_path);
    try testing.expectEqualStrings("C:\\Users\\Jane Doe\\.ssh\\work hosts", quoted_path);
    const plain_path = (try quoted.next(alloc)).?;
    defer alloc.free(plain_path);
    try testing.expectEqualStrings("plain.conf", plain_path);
    try testing.expect((try quoted.next(alloc)) == null);

    // Backslashes stay verbatim: they are path separators, not escapes.
    var backslashes: SshArgIterator = .{ .value = "C:\\Bob's\\config  ~/.ssh/x.conf" };
    const first_backslash = (try backslashes.next(alloc)).?;
    defer alloc.free(first_backslash);
    try testing.expectEqualStrings("C:\\Bob's\\config", first_backslash);
    const second_backslash = (try backslashes.next(alloc)).?;
    defer alloc.free(second_backslash);
    try testing.expectEqualStrings("~/.ssh/x.conf", second_backslash);
    try testing.expect((try backslashes.next(alloc)) == null);

    var embedded: SshArgIterator = .{ .value = "C:\\base\" dir\\hosts.conf\"" };
    const embedded_path = (try embedded.next(alloc)).?;
    defer alloc.free(embedded_path);
    try testing.expectEqualStrings("C:\\base dir\\hosts.conf", embedded_path);

    var unterminated: SshArgIterator = .{ .value = "\"C:\\never closed" };
    const unterminated_path = (try unterminated.next(alloc)).?;
    defer alloc.free(unterminated_path);
    try testing.expectEqualStrings("C:\\never closed", unterminated_path);

    var empty: SshArgIterator = .{ .value = "   \t " };
    try testing.expect((try empty.next(alloc)) == null);
}

test "ssh config preserves hashes and unquotes host aliases" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const hosts = try parse(
        alloc,
        "Host prod#bastion \"production\" # trailing comment\n",
    );
    defer deinitHosts(alloc, hosts);

    try testing.expectEqual(@as(usize, 2), hosts.len);
    try testing.expectEqualStrings("prod#bastion", hosts[0].alias);
    try testing.expectEqualStrings("production", hosts[1].alias);
}

test "ssh config loads a quoted include whose filename contains spaces" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, ".ssh");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".ssh/work hosts.conf", .data = "Host spaced\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".ssh/plain.conf", .data = "Host plain\n" });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = ".ssh/config",
        .data = "Include \"work hosts.conf\" plain.conf\nHost root\n",
    });

    const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(home);
    const hosts = try loadFromHome(alloc, home, null);
    defer deinitHosts(alloc, hosts);

    try testing.expectEqual(@as(usize, 3), hosts.len);
    try testing.expectEqualStrings("spaced", hosts[0].alias);
    try testing.expectEqualStrings("plain", hosts[1].alias);
    try testing.expectEqualStrings("root", hosts[2].alias);
}

test "ssh config continues after a missing include argument" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, ".ssh");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".ssh/valid.conf", .data = "Host valid\n" });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = ".ssh/config",
        .data = "Include missing.conf valid.conf\nHost root\n",
    });

    const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(home);
    const hosts = try loadFromHome(alloc, home, null);
    defer deinitHosts(alloc, hosts);

    try testing.expectEqual(@as(usize, 2), hosts.len);
    try testing.expectEqualStrings("valid", hosts[0].alias);
    try testing.expectEqualStrings("root", hosts[1].alias);
}

test "ssh config loads a quoted include whose filename contains a hash" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, ".ssh");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".ssh/work#hosts.conf", .data = "Host hashed\n" });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = ".ssh/config",
        .data = "Include \"work#hosts.conf\" # trailing comment\nHost root\n",
    });

    const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(home);
    const hosts = try loadFromHome(alloc, home, null);
    defer deinitHosts(alloc, hosts);

    try testing.expectEqual(@as(usize, 2), hosts.len);
    try testing.expectEqualStrings("hashed", hosts[0].alias);
    try testing.expectEqualStrings("root", hosts[1].alias);
}

test "ssh config recognizes drive-letter roots for the remote-drive check" {
    const testing = std.testing;

    try testing.expectEqual(@as(?u8, 'Z'), driveLetter("Z:\\ssh\\hosts.conf"));
    try testing.expectEqual(@as(?u8, 'Z'), driveLetter("z:/ssh/hosts.conf"));
    try testing.expectEqual(@as(?u8, 'C'), driveLetter("C:\\"));
    // Not drive-letter roots: relative, UNC, and the `X:name` spelling that
    // resolves against the drive's current directory.
    try testing.expectEqual(@as(?u8, null), driveLetter("hosts.conf"));
    try testing.expectEqual(@as(?u8, null), driveLetter("Z:hosts.conf"));
    try testing.expectEqual(@as(?u8, null), driveLetter("\\\\server\\share\\x"));
    try testing.expectEqual(@as(?u8, null), driveLetter("~/.ssh/x.conf"));

    // The local system drive must never be misread as remote, or every
    // ordinary absolute include would be dropped.
    try testing.expect(!isRemoteDriveLetter("C:\\Users\\me\\.ssh\\hosts.conf"));
    try testing.expect(!isRemoteDriveLetter("hosts.conf"));
    try testing.expect(!isUnsupportedIncludePath("C:\\Users\\me\\.ssh\\hosts.conf"));
    try testing.expect(isUnsupportedIncludePath("\\\\10.0.0.1\\share\\hosts.conf"));
}

test "ssh config skips remote and device include paths without opening them" {
    const testing = std.testing;

    try testing.expect(isRemoteOrDevicePath("\\\\10.0.0.1\\x\\c"));
    try testing.expect(isRemoteOrDevicePath("//10.0.0.1/x/c"));
    try testing.expect(isRemoteOrDevicePath("\\\\?\\C:\\hosts.conf"));
    try testing.expect(isRemoteOrDevicePath("\\\\.\\pipe\\x"));
    try testing.expect(!isRemoteOrDevicePath("C:\\Users\\me\\.ssh\\hosts.conf"));
    try testing.expect(!isRemoteOrDevicePath("hosts.conf"));

    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, ".ssh");
    // A blocking SMB open here would hang the picker, so the path must be
    // rejected before `openFileAbsolute` is reached.
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = ".ssh/config",
        .data = "Include \\\\10.0.0.1\\share\\hosts.conf\nInclude \\\\?\\C:\\hosts.conf\nHost root\n",
    });
    const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(home);

    const hosts = try loadFromHome(alloc, home, null);
    defer deinitHosts(alloc, hosts);
    try testing.expectEqual(@as(usize, 1), hosts.len);
    try testing.expectEqualStrings("root", hosts[0].alias);
}

test "ssh config caps the number of include files read" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, ".ssh");

    var root: std.ArrayList(u8) = .empty;
    defer root.deinit(alloc);
    for (0..max_include_files + 8) |index| {
        const name = try std.fmt.allocPrint(alloc, "inc-{d}.conf", .{index});
        defer alloc.free(name);
        const sub_path = try std.fmt.allocPrint(alloc, ".ssh/{s}", .{name});
        defer alloc.free(sub_path);
        const body = try std.fmt.allocPrint(alloc, "Host inc-{d}\n", .{index});
        defer alloc.free(body);
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = sub_path, .data = body });
        const line = try std.fmt.allocPrint(alloc, "Include {s}\n", .{name});
        defer alloc.free(line);
        try root.appendSlice(alloc, line);
    }
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".ssh/config", .data = root.items });
    const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(home);

    const hosts = try loadFromHome(alloc, home, null);
    defer deinitHosts(alloc, hosts);
    try testing.expectEqual(max_include_files, hosts.len);
}

test "ssh config bounds file opens away from the caller" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "include.conf", .data = "Host bounded\n" });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "include.conf", alloc);
    defer alloc.free(path);

    const contents = (try readSshConfigFileBounded(
        alloc,
        path,
        std.time.ns_per_s,
        readFile,
    )).?;
    defer alloc.free(contents);
    try testing.expectEqualStrings("Host bounded\n", contents);

    const slowRead = struct {
        fn run(worker_alloc: Allocator, ignored_path: []const u8) ![]u8 {
            _ = ignored_path;
            try std.Io.sleep(std.testing.io, .fromMilliseconds(25), .awake);
            return try worker_alloc.dupe(u8, "late");
        }
    }.run;
    try testing.expect((try readSshConfigFileBounded(
        alloc,
        path,
        std.time.ns_per_ms,
        slowRead,
    )) == null);

    const wait_started = std.Io.Timestamp.now(std.testing.io, .real).toNanoseconds();
    while (ssh_config_read_in_progress.load(.acquire)) {
        if (std.Io.Timestamp.now(std.testing.io, .real).toNanoseconds() - wait_started > std.time.ns_per_s) {
            return error.TestUnexpectedResult;
        }
        try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
    }
}

test "ssh config load reports a read skipped for a concurrent one" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, ".ssh");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".ssh/config", .data = "Host alpha\n" });
    const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(home);

    // Another discovery's read holds the single slot.
    try testing.expect(ssh_config_read_in_progress.cmpxchgStrong(false, true, .acq_rel, .acquire) == null);
    defer ssh_config_read_in_progress.store(false, .release);
    const config_path = try std.fs.path.join(alloc, &.{ home, ".ssh", "config" });
    defer alloc.free(config_path);
    try testing.expectError(error.SshConfigReadBusy, readSshConfigFileBounded(alloc, config_path, std.time.ns_per_s, readFile));
    try testing.expectError(error.SshConfigReadBusy, loadFromHome(alloc, home, null));
}

test "ssh config missing unreadable and oversized roots produce empty lists" {
    const testing = std.testing;
    const alloc = testing.allocator;
    // Each is a whole answer: asking again would read the same thing.
    var complete = true;

    var missing = testing.tmpDir(.{});
    defer missing.cleanup();
    const missing_home = try missing.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(missing_home);
    const missing_hosts = try loadFromHome(alloc, missing_home, &complete);
    defer deinitHosts(alloc, missing_hosts);
    try testing.expectEqual(@as(usize, 0), missing_hosts.len);
    try testing.expect(complete);

    var unreadable = testing.tmpDir(.{});
    defer unreadable.cleanup();
    try unreadable.dir.createDirPath(std.testing.io, ".ssh/config");
    const unreadable_home = try unreadable.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(unreadable_home);
    const unreadable_hosts = try loadFromHome(alloc, unreadable_home, &complete);
    defer deinitHosts(alloc, unreadable_hosts);
    try testing.expectEqual(@as(usize, 0), unreadable_hosts.len);
    try testing.expect(complete);

    var oversized = testing.tmpDir(.{});
    defer oversized.cleanup();
    try oversized.dir.createDirPath(std.testing.io, ".ssh");
    const data = try alloc.alloc(u8, max_file_size + 1);
    defer alloc.free(data);
    @memset(data, '#');
    try oversized.dir.writeFile(std.testing.io, .{ .sub_path = ".ssh/config", .data = data });
    const oversized_home = try oversized.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(oversized_home);
    const oversized_hosts = try loadFromHome(alloc, oversized_home, &complete);
    defer deinitHosts(alloc, oversized_hosts);
    try testing.expectEqual(@as(usize, 0), oversized_hosts.len);
    try testing.expect(complete);
}

test "ssh config load says when the budget ran out with an Include unread" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, ".ssh");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".ssh/inc.conf", .data = "Host included\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".ssh/config", .data = "Include inc.conf missing.conf\nHost root\n" });
    const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(home);
    const ssh_dir = try std.fs.path.join(alloc, &.{ home, ".ssh" });
    defer alloc.free(ssh_dir);

    // The root file has been read and the budget is spent when its Include
    // comes up: the root's hosts are listed, and the list is not complete.
    {
        var complete = true;
        var hosts: std.ArrayList(Host) = .empty;
        defer deinitHostList(alloc, &hosts);
        var context: LoadContext = .{
            .alloc = alloc,
            .home_dir = home,
            .ssh_dir = ssh_dir,
            .hosts = &hosts,
            .ssh_config_read_started_ns = std.Io.Timestamp.now(global.io(), .real).toNanoseconds() - ssh_config_read_budget_ns,
            .complete = &complete,
        };
        try parseInto(alloc, &hosts, "Include inc.conf\nHost root\n", &context, 0);
        try testing.expectEqual(@as(usize, 1), hosts.items.len);
        try testing.expectEqualStrings("root", hosts.items[0].alias);
        try testing.expect(!complete);
    }

    // Unhurried, the same files are a complete list: an Include that does
    // not exist is a whole answer.
    var complete = true;
    const hosts = try loadFromHome(alloc, home, &complete);
    defer deinitHosts(alloc, hosts);
    try testing.expectEqual(@as(usize, 2), hosts.len);
    try testing.expect(complete);
}

test "held file: an SSH Include whose open outlasts the budget leaves the list incomplete" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, ".ssh");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".ssh/inc.conf", .data = "Host included\n" });
    const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(home);
    const ssh_dir = try std.fs.path.join(alloc, &.{ home, ".ssh" });
    defer alloc.free(ssh_dir);
    const include_path = try std.fs.path.join(alloc, &.{ ssh_dir, "inc.conf" });
    defer alloc.free(include_path);

    // The reader's open keeps std's retry of a sharing violation, about
    // four seconds; 100 ms of the budget are left.
    const held = try win32_sys.HeldFile.hold(include_path, .deny_read);
    var complete = true;
    var hosts: std.ArrayList(Host) = .empty;
    defer deinitHostList(alloc, &hosts);
    var context: LoadContext = .{
        .alloc = alloc,
        .home_dir = home,
        .ssh_dir = ssh_dir,
        .hosts = &hosts,
        .ssh_config_read_started_ns = std.Io.Timestamp.now(global.io(), .real).toNanoseconds() -
            (ssh_config_read_budget_ns - 100 * std.time.ns_per_ms),
        .complete = &complete,
    };
    const read = context.parseIncludes("inc.conf", 0);
    held.release();
    // The reader ends once the file is free; later tests need its slot.
    const wait_started = win32_sys.HeldFile.now();
    while (ssh_config_read_in_progress.load(.acquire)) {
        if (win32_sys.HeldFile.msSince(wait_started) > 10 * std.time.ms_per_s) return error.TestUnexpectedResult;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
    }
    try read;
    try testing.expectEqual(@as(usize, 0), hosts.items.len);
    try testing.expect(!complete);
}

test "ssh config read warning says how long the path is, not what it is" {
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings(
        "SSH config unreadable path=<31 bytes> err=error.SshConfigReadTimedOut",
        readWarning(&buf, "C:\\Users\\someone\\.ssh\\work.conf", error.SshConfigReadTimedOut),
    );
}
