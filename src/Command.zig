//! Command launches sub-processes. This is an alternate implementation to the
//! Zig std.process.Child since at the time of authoring this, std.process.Child
//! didn't support the options necessary to spawn a shell attached to a pty.
//!
//! Consequently, I didn't implement a lot of features that std.process.Child
//! supports because we didn't need them. Cross-platform subprocessing is not
//! a trivial thing to implement (I've done it in three separate languages now)
//! so if we want to replatform onto std.process.Child I'd love to do that.
//! This was just the fastest way to get something built.
//!
//! Issues with std.process.Child:
//!
//!   * No pre_exec callback for logic after fork but before exec.
//!   * posix_spawn is used for Mac, but doesn't support the necessary
//!     features for tty setup.
//!
//!
//! TODO: This may have changed a lot now with the new I/O implementations in
//! >= 0.16.0, so this might warrant a recheck.
const Command = @This();

const std = @import("std");
const builtin = @import("builtin");
const configpkg = @import("config.zig");
const global = @import("global.zig");
const internal_os = @import("os/main.zig");
const windows = internal_os.windows;
const windows_ext = internal_os.windows_ext;
const TempDir = internal_os.TempDir;
const mem = std.mem;
const linux = std.os.linux;
const posix = std.posix;
const debug = std.debug;
const testing = std.testing;
const Allocator = std.mem.Allocator;
const File = std.Io.File;
const EnvMap = std.process.Environ.Map;
const apprt = @import("apprt.zig");
const log = std.log.scoped(.command);

/// Function prototype for a function executed /in the child process/ after the
/// fork, but before exec'ing the command. If the function returns a u8, the
/// child process will be exited with that error code.
const PreExecFn = fn (*Command) ?u8;

/// Allowable set of errors that can be returned by a post fork function. Any
/// errors will result in the failure to create the surface.
pub const PostForkError = error{PostForkError};

/// Function prototype for a function executed /in the parent process/
/// after the fork.
const PostForkFn = fn (*Command) PostForkError!void;

/// Path to the command to run. This doesn't have to be an absolute path,
/// because use exec functions that search the PATH, if necessary.
///
/// This field is null-terminated to avoid a copy for the sake of
/// adding a null terminator since POSIX systems are so common.
path: [:0]const u8,

/// Command-line arguments. The caller must set args[0] to a non-empty command.
args: []const [:0]const u8,

/// On Windows, the final argument is a raw cmd.exe `/C` command string.
/// It must bypass argv quoting because cmd.exe uses its own quote rules.
windows_cmd_shell: bool = false,

/// Start an auxiliary Windows command without allocating a console window.
windows_create_no_window: bool = false,

/// On Windows, the command line to pass to CreateProcess as it is, instead of
/// one built by quoting `args`. A user profile's line goes here, because
/// re-quoting its argv changes what cmd.exe runs (`/k ""a b" "c""`, a quoted
/// `&`). The caller must have checked that the line splits to exactly `args`
/// (`windows_shell.verbatimCommandLine`). Ignored with `windows_cmd_shell`.
windows_command_line: ?[]const u8 = null,

/// Environment variables for the child process. If this is null, inherits
/// the environment variables from this process. These are the exact
/// environment variables to set; these are /not/ merged.
env: ?*const EnvMap = null,

/// Working directory to change to in the child process. If not set, the
/// working directory of the calling process is preserved.
cwd: ?[:0]const u8 = null,

/// The file handle to set for stdin/out/err. If this isn't set, we do
/// nothing explicitly so it is up to the behavior of the operating system.
stdin: ?File = null,
stdout: ?File = null,
stderr: ?File = null,

/// If set, this will be executed /in the child process/ after fork but
/// before exec. This is useful to setup some state in the child before the
/// exec process takes over, such as signal handlers, setsid, setuid, etc.
os_pre_exec: ?*const PreExecFn,

/// If set, this will be executed /in the child process/ after fork but
/// before exec. This is useful to setup some state in the child before the
/// exec process takes over, such as signal handlers, setsid, setuid, etc.
rt_pre_exec: ?*const PreExecFn,

/// Configuration information needed by the apprt pre exec function. Note
/// that this should be a trivially copyable struct and not require any
/// allocation/deallocation.
rt_pre_exec_info: RtPreExecInfo,

/// If set, this will be executed in the /in the parent process/ after the fork.
rt_post_fork: ?*const PostForkFn,

/// Configuration information needed by the apprt post fork function. Note
/// that this should be a trivially copyable struct and not require any
/// allocation/deallocation.
rt_post_fork_info: RtPostForkInfo,

/// If set, then the process will be created attached to this pseudo console.
/// `stdin`, `stdout`, and `stderr` will be ignored if set.
pseudo_console: if (builtin.target.os.tag == .windows) ?windows.HPCON else void =
    if (builtin.target.os.tag == .windows) null else {},

/// User data that is sent to the callback. Set with setData and getData
/// for a more user-friendly API.
data: ?*anyopaque = null,

/// Process ID is set after start is called.
pid: ?posix.system.pid_t = null,

/// Optional Windows Job Object plan and live handle. Inert on non-Windows
/// builds.
windows_job_object_plan: if (builtin.os.tag == .windows) apprt.win32_job_object.Plan else void =
    if (builtin.os.tag == .windows) .{ .mode = .never } else {},
windows_job_object_handle: if (builtin.os.tag == .windows) ?windows.HANDLE else void =
    if (builtin.os.tag == .windows) null else {},

/// Whether `CreateProcessW` returned successfully. That is the whole
/// meaning: it says a process was created, and says nothing about whether
/// one still exists.
///
/// Set immediately after `CreateProcessW` returns and before any of the
/// post-creation launch setup (job object attach, exit-code probe, initial
/// thread resume) that can still fail. Those failures unwind through an
/// errdefer that *attempts* to terminate the child — `TerminateProcess`'s
/// result is discarded, and in the exit-code-probe case the child had
/// already exited on its own. So do not read `true` as "the child is gone";
/// read it only as "the command did launch", which is what distinguishes a
/// failure that needs the no-child report from one that does not. Inert on
/// non-Windows, where a failed `start` always means no child exists.
windows_process_created: if (builtin.os.tag == .windows) bool else void =
    if (builtin.os.tag == .windows) false else {},

/// The various methods a process may exit.
pub const Exit = if (builtin.target.os.tag == .windows) union(enum) {
    Exited: u32,
} else union(enum) {
    /// Exited by normal exit call, value is exit status
    Exited: u8,

    /// Exited by a signal, value is the signal
    Signal: u32,

    /// Exited by a stop signal, value is signal
    Stopped: u32,

    /// Unknown exit reason, value is the status from waitpid
    Unknown: u32,

    pub fn init(status: u32) Exit {
        return if (posix.W.IFEXITED(status))
            Exit{ .Exited = posix.W.EXITSTATUS(status) }
        else if (posix.W.IFSIGNALED(status))
            Exit{ .Signal = @backingInt(posix.W.TERMSIG(status)) }
        else if (posix.W.IFSTOPPED(status))
            Exit{ .Stopped = @backingInt(posix.W.STOPSIG(status)) }
        else
            Exit{ .Unknown = status };
    }
};

/// Configuration information needed by the apprt pre exec function. Note
/// that this should be a trivially copyable struct and not require any
/// allocation/deallocation.
pub const RtPreExecInfo = if (@hasDecl(apprt.runtime, "pre_exec")) apprt.runtime.pre_exec.PreExecInfo else struct {
    pub inline fn init(_: *const configpkg.Config) @This() {
        return .{};
    }
};

/// Configuration information needed by the apprt post fork function. Note
/// that this should be a trivially copyable struct and not require any
/// allocation/deallocation.
pub const RtPostForkInfo = if (@hasDecl(apprt.runtime, "post_fork")) apprt.runtime.post_fork.PostForkInfo else struct {
    pub inline fn init(_: *const configpkg.Config) @This() {
        return .{};
    }
};

/// Start the subprocess. This returns immediately once the child is started.
///
/// After this is successful, self.pid is available.
pub fn start(self: *Command, alloc: Allocator) !void {
    // Use an arena allocator for the temporary allocations we need in this func.
    // IMPORTANT: do all allocation prior to the fork(). I believe it is undefined
    // behavior if you malloc between fork and exec. The source of the Zig
    // stdlib seems to verify this as well as Go.
    var arena_allocator = std.heap.ArenaAllocator.init(alloc);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();

    switch (builtin.target.os.tag) {
        .windows => try self.startWindows(arena),
        else => try self.startPosix(arena),
    }
}

fn startPosix(self: *Command, arena: Allocator) !void {
    // Null-terminate all our arguments
    const argsZ = try arena.allocSentinel(?[*:0]const u8, self.args.len, null);
    for (self.args, 0..) |arg, i| argsZ[i] = arg.ptr;

    // Determine our env vars
    const envp = if (self.env) |env_map|
        (try createNullDelimitedEnvMap(arena, env_map)).ptr
    else if (builtin.link_libc)
        std.c.environ
    else
        @compileError("missing env vars");

    // Fork.
    const pid = try fork();

    if (pid != 0) {
        // Parent, return immediately.
        self.pid = @intCast(pid);
        if (self.rt_post_fork) |f| try f(self);
        return;
    }

    // We are the child.

    // Setup our file descriptors for std streams.
    if (self.stdin) |f| setupFd(f.handle, posix.STDIN_FILENO) catch
        return error.ExecFailedInChild;
    if (self.stdout) |f| setupFd(f.handle, posix.STDOUT_FILENO) catch
        return error.ExecFailedInChild;
    if (self.stderr) |f| setupFd(f.handle, posix.STDERR_FILENO) catch
        return error.ExecFailedInChild;

    // Setup our working directory.
    //
    // NOTE: this can fail if we don't have permission to go to this directory
    // or if due to race conditions it doesn't exist or any various other
    // reasons. We don't want to crash the entire process if this fails so we
    // ignore it. We don't log because that'll show up in the output.
    if (self.cwd) |cwd| _ = posix.system.chdir(cwd);

    // Restore any rlimits that were set by Ghostty. This might fail but
    // any failures are ignored (its best effort).
    global.rlimits().restore();

    // If there are pre exec callbacks, call them now.
    if (self.os_pre_exec) |f| if (f(self)) |exitcode| posix.system.exit(exitcode);
    if (self.rt_pre_exec) |f| if (f(self)) |exitcode| posix.system.exit(exitcode);

    const err: posix.E = execve: {
        // This functionality has been taken from Zig stdlib, a simplified
        // version of the exec bits with PATH search so that we can just
        // offload to execve below.
        const file_slice = std.mem.sliceTo(self.path, 0);
        if (std.mem.findScalar(u8, file_slice, '/') != null) {
            break :execve posix.errno(posix.system.execve(self.path, argsZ, envp));
        }

        var path_expanded_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const PATH = global.environ().getPosix("PATH") orelse "/usr/local/bin:/bin/:/usr/bin";
        var it = std.mem.tokenizeScalar(u8, PATH, ':');
        var err: posix.system.E = .NOENT;
        var seen_eacces = false;

        while (it.next()) |search_path| {
            const path_len = search_path.len + file_slice.len + 1;
            if (path_expanded_buf.len < path_len + 1) break :execve .NAMETOOLONG;
            @memcpy(path_expanded_buf[0..search_path.len], search_path);
            path_expanded_buf[search_path.len] = '/';
            @memcpy(path_expanded_buf[search_path.len + 1 ..][0..file_slice.len], file_slice);
            path_expanded_buf[path_len] = 0;
            const full_path = path_expanded_buf[0..path_len :0].ptr;
            // Replace here, switch on error (any error means that replace
            // failed, but we might need to retry).
            err = posix.errno(posix.system.execve(full_path, argsZ, envp));
            switch (err) {
                .ACCES => seen_eacces = true,
                .NOENT, .NOTDIR => {},
                else => break :execve err,
            }
        }

        if (seen_eacces) break :execve .ACCES;
        break :execve err;
    };

    // If we are executing this code, the exec failed. We're in the
    // child process so there isn't much we can do. We try to output
    // something reasonable. Its important to note we MUST NOT return
    // any other error condition from here on out.
    var stderr_buf: [1024]u8 = undefined;
    var stderr_writer = std.Io.File.stderr().writer(global.io(), &stderr_buf);
    const stderr = &stderr_writer.interface;
    switch (err) {
        posix.system.E.NOENT => stderr.print(
            \\Requested executable not found. Please verify the command is on
            \\the PATH and try again.
            \\
        ,
            .{},
        ) catch {},

        else => |e| stderr.print(
            \\exec syscall failed with unexpected error: E{s}
            \\
        ,
            .{@tagName(e)},
        ) catch {},
    }
    stderr.flush() catch {};

    // We return a very specific error that can be detected to determine
    // we're in the child.
    return error.ExecFailedInChild;
}

/// Wrapper for the raw fork syscall. This preserves the error handling from
/// the std.posix wrapper that was removed in Zig 0.16.
fn fork() !posix.pid_t {
    const rc = posix.system.fork();
    switch (posix.errno(rc)) {
        .SUCCESS => return @intCast(rc),
        .AGAIN, .NOMEM => return error.SystemResources,
        else => |err| return posix.unexpectedErrno(err),
    }
}

fn startWindows(self: *Command, arena: Allocator) !void {
    if (self.args.len == 0 or self.args[0].len == 0) return error.InvalidExe;

    const application_name_w: ?[*:0]u16 = if (windowsShouldSearchPath(self.path))
        null
    else
        (try std.unicode.utf8ToUtf16LeAllocZ(arena, try windowsApplicationName(arena, self.path))).ptr;
    const cwd = try safeWindowsCurrentDirectory(arena, self.path, self.cwd);
    const cwd_w = if (cwd) |v| try std.unicode.utf8ToUtf16LeAllocZ(arena, v) else null;
    const command_line_w = if (self.windows_command_line != null and !self.windows_cmd_shell)
        try std.unicode.wtf8ToWtf16LeAllocZ(arena, self.windows_command_line.?)
    else if (self.args.len > 0) b: {
        const command_line = try windowsCreateCommandLine(
            arena,
            self.args,
            self.windows_cmd_shell,
        );
        break :b try std.unicode.utf8ToUtf16LeAllocZ(arena, command_line);
    } else null;
    const env_w = if (self.env) |env_map| try createWindowsEnvBlock(arena, env_map) else null;

    const any_null_fd = self.stdin == null or self.stdout == null or self.stderr == null;
    const null_fd = if (any_null_fd) null_fd: {
        // path = "\Device\Null"
        const path = [_]u16{ '\\', 'D', 'e', 'v', 'i', 'c', 'e', '\\', 'N', 'u', 'l', 'l' };
        var path_unicode_string: windows.UNICODE_STRING = .init(&path);
        var attrs: windows.OBJECT_ATTRIBUTES = .{ .ObjectName = &path_unicode_string };

        var fd: windows.HANDLE = undefined;
        var io_status: windows.IO_STATUS_BLOCK = undefined; // unused
        const result = windows.exp.ntdll.NtCreateFile(
            &fd,
            .{ .GENERIC = .{ .READ = true }, .STANDARD = .{ .SYNCHRONIZE = true } },
            &attrs,
            &io_status,
            null,
            windows.FILE_ATTRIBUTE_NORMAL,
            windows.FILE_SHARE_READ,
            windows.OPEN_EXISTING,
            windows.FILE_NON_DIRECTORY_FILE,
            null,
            0,
        );

        if (result != .SUCCESS) {
            return windows.unexpectedStatus(result);
        }

        break :null_fd fd;
    } else null;
    defer {
        if (null_fd) |fd| _ = windows.exp.kernel32.CloseHandle(fd);
    }

    // TODO: In the case of having FDs instead of pty, need to set up
    // attributes such that the child process only inherits these handles,
    // then set bInheritsHandles below.

    const attribute_list, const stdin, const stdout, const stderr = if (self.pseudo_console) |pseudo_console| b: {
        var attribute_list_size: usize = undefined;
        _ = windows.exp.kernel32.InitializeProcThreadAttributeList(
            null,
            1,
            0,
            &attribute_list_size,
        );

        const attribute_list_buf = try arena.alloc(u8, attribute_list_size);
        if (windows.exp.kernel32.InitializeProcThreadAttributeList(
            attribute_list_buf.ptr,
            1,
            0,
            &attribute_list_size,
        ) == windows.FALSE) return windows.unexpectedError(windows.GetLastError());

        if (windows.exp.kernel32.UpdateProcThreadAttribute(
            attribute_list_buf.ptr,
            0,
            windows.PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE,
            pseudo_console,
            @sizeOf(windows.HPCON),
            null,
            null,
        ) == windows.FALSE) return windows.unexpectedError(windows.GetLastError());

        break :b .{ attribute_list_buf.ptr, null, null, null };
    } else b: {
        const stdin = if (self.stdin) |f| f.handle else null_fd.?;
        const stdout = if (self.stdout) |f| f.handle else null_fd.?;
        const stderr = if (self.stderr) |f| f.handle else null_fd.?;
        break :b .{ null, stdin, stdout, stderr };
    };

    var startup_info_ex = windows.STARTUPINFOEX{
        .StartupInfo = .{
            .cb = if (attribute_list != null) @sizeOf(windows.STARTUPINFOEX) else @sizeOf(windows.STARTUPINFOW),
            .hStdError = stderr,
            .hStdOutput = stdout,
            .hStdInput = stdin,
            .dwFlags = windows.STARTF_USESTDHANDLES,
            .lpReserved = null,
            .lpDesktop = null,
            .lpTitle = null,
            .dwX = 0,
            .dwY = 0,
            .dwXSize = 0,
            .dwYSize = 0,
            .dwXCountChars = 0,
            .dwYCountChars = 0,
            .dwFillAttribute = 0,
            .wShowWindow = 0,
            .cbReserved2 = 0,
            .lpReserved2 = null,
        },
        .lpAttributeList = attribute_list,
    };

    var job_handle = try self.createWindowsJobObjectForLaunch();
    errdefer {
        if (job_handle) |handle| _ = windows_ext.CloseHandle(handle);
    }

    const flags: std.os.windows.CreateProcessFlags = .{
        .create_unicode_environment = true,
        .create_no_window = self.windows_create_no_window,
        .extended_startupinfo_present = attribute_list != null,
        .create_suspended = job_handle != null,
    };

    var process_information: windows.PROCESS_INFORMATION = undefined;
    {
        windows_ext.inheritable_spawn_lock.lockUncancelable(global.io());
        defer windows_ext.inheritable_spawn_lock.unlock(global.io());
        try windows_ext.createProcessW(
            application_name_w,
            if (command_line_w) |w| w.ptr else null,
            null,
            null,
            windows_ext.TRUE,
            flags,
            if (env_w) |w| w.ptr else null,
            if (cwd_w) |w| w.ptr else null,
            @ptrCast(&startup_info_ex.StartupInfo),
            &process_information,
        );
    }
    // Past this point a child was created. Everything below can still fail
    // and unwind through the errdefer below, which attempts to terminate it
    // — but whatever the outcome of that attempt, "no child process was
    // created" is no longer a true statement about the failure.
    self.windows_process_created = true;
    errdefer {
        _ = windows_ext.kernel32.TerminateProcess(process_information.hProcess, 1);
        _ = windows_ext.CloseHandle(process_information.hThread);
        _ = windows_ext.CloseHandle(process_information.hProcess);
    }

    if (job_handle) |handle| {
        if (apprt.win32_job_object.AssignProcessToJobObject(handle, process_information.hProcess) == 0) {
            const last_error = windows_ext.kernel32.GetLastError();
            if (self.windows_job_object_plan.attach_policy == .hard_fail) {
                return windows.unexpectedError(last_error);
            }

            log.warn("windows job object attach failed; continuing without limits err={}", .{last_error});
            _ = windows_ext.CloseHandle(handle);
            job_handle = null;

            var exit_code: windows.DWORD = undefined;
            if (windows_ext.kernel32.GetExitCodeProcess(process_information.hProcess, &exit_code) == windows.FALSE) {
                return windows.unexpectedError(windows_ext.kernel32.GetLastError());
            }
            if (exit_code != windows_ext.STILL_ACTIVE) {
                // This branch is the one post-creation failure where the
                // child exited on its own and its exit code is known. Log it
                // rather than discarding it: the launch still fails, so the
                // code never reaches the normal child-exit reporting path.
                log.warn(
                    "windows job object attach target already exited exit_code={d}",
                    .{exit_code},
                );
                return error.WindowsJobObjectAttachExitedChild;
            }
        }

        if (windows_ext.ResumeThread(process_information.hThread) == std.math.maxInt(windows.DWORD)) {
            return windows.unexpectedError(windows_ext.kernel32.GetLastError());
        }
    }

    _ = windows_ext.CloseHandle(process_information.hThread);

    self.pid = process_information.hProcess;
    self.windows_job_object_handle = job_handle;
}

fn createWindowsJobObjectForLaunch(self: *Command) !?windows.HANDLE {
    const plan = self.windows_job_object_plan;
    switch (apprt.win32_job_object.attachTarget(plan, self.path)) {
        .disabled => return null,
        .unsupported_wsl => {
            if (plan.attach_policy == .hard_fail) return error.UnsupportedJobObjectTarget;
            log.warn("windows job object limits are not applied to WSL launches path={s}", .{self.path});
            return null;
        },
        .attach => {},
    }

    const handle = apprt.win32_job_object.CreateJobObjectW(null, null) orelse {
        const last_error = windows_ext.kernel32.GetLastError();
        if (plan.attach_policy == .hard_fail) return windows.unexpectedError(last_error);
        log.warn("windows job object creation failed; continuing without limits err={}", .{last_error});
        return null;
    };
    errdefer _ = windows_ext.CloseHandle(handle);

    if (plan.extendedLimitInformation()) |limits| {
        if (apprt.win32_job_object.SetInformationJobObject(
            handle,
            .extended_limit_information,
            &limits,
            @sizeOf(apprt.win32_job_object.JOBOBJECT_EXTENDED_LIMIT_INFORMATION),
        ) == 0) {
            const last_error = windows_ext.kernel32.GetLastError();
            if (plan.attach_policy == .hard_fail) return windows.unexpectedError(last_error);
            log.warn("windows job object limit setup failed; continuing without limits err={}", .{last_error});
            _ = windows_ext.CloseHandle(handle);
            return null;
        }
    }

    return handle;
}

pub fn closeWindowsJobObject(self: *Command) void {
    if (comptime builtin.os.tag != .windows) return;
    if (self.windows_job_object_handle) |handle| {
        _ = windows_ext.CloseHandle(handle);
        self.windows_job_object_handle = null;
    }
}

/// Close the process handle that `start` keeps in `pid` on Windows, once
/// nothing will wait on or terminate the process through it again.
pub fn closeWindowsProcess(self: *Command) void {
    if (comptime builtin.os.tag != .windows) return;
    if (self.pid) |handle| {
        _ = windows_ext.CloseHandle(handle);
        self.pid = null;
    }
}

fn safeWindowsCurrentDirectory(
    arena: Allocator,
    path: []const u8,
    cwd: ?[]const u8,
) !?[]const u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const fallback_home = try windows_ext.knownFolderPathUtf8(&windows_ext.FOLDERID_Profile, &buf);
    const resolved = safeWindowsCurrentDirectoryWithHome(path, cwd, fallback_home);

    if (resolved) |v| {
        if (cwd) |existing| {
            if (mem.eql(u8, v, existing)) return existing;
        }
        return try arena.dupe(u8, v);
    }

    return null;
}

fn safeWindowsCurrentDirectoryWithHome(
    path: []const u8,
    cwd: ?[]const u8,
    fallback_home: ?[]const u8,
) ?[]const u8 {
    const is_wsl = isWindowsWslExecutable(path);

    if (cwd) |v| {
        if (isWindowsDriveAbsolutePath(v)) return v;
        if (isObviouslyInvalidWindowsCurrentDirectory(v)) return fallback_home orelse cwd;
        if (!is_wsl) return cwd;
    }

    if (is_wsl) return fallback_home orelse cwd;
    return cwd;
}

fn isWindowsWslExecutable(path: []const u8) bool {
    const base = windowsPathBasename(path);
    return std.ascii.eqlIgnoreCase(base, "wsl.exe") or
        std.ascii.eqlIgnoreCase(base, "wsl");
}

fn windowsShouldSearchPath(path: []const u8) bool {
    if (path.len == 0) return false;
    if (isWindowsDriveAbsolutePath(path)) return false;
    if (path.len >= 2 and path[1] == ':') return false;
    if (std.mem.startsWith(u8, path, "\\\\")) return false;
    if (path[0] == '\\' or path[0] == '/') return false;
    return windowsPathBasename(path).len == path.len;
}

/// The `lpApplicationName` for an explicit path. `CreateProcessW` takes that
/// parameter as an exact file name, without the `.exe` it adds to a program
/// named on the command line. A folder can have the name without it
/// (`C:\msys64\mingw64` beside `mingw64.exe`).
fn windowsApplicationName(arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
    const base = windowsPathBasename(path);
    if (base.len == 0 or mem.findScalar(u8, base, '.') != null) return path;
    // The std lookups below convert a path into a buffer of this many units
    // without checking that it fits.
    if (path.len > std.os.windows.PATH_MAX_WIDE) return path;
    const io = global.io();
    const cwd = std.Io.Dir.cwd();
    if (cwd.openDir(io, path, .{})) |folder| {
        folder.close(io);
    } else |_| if (cwd.access(io, path, .{})) |_| {
        return path;
    } else |err| if (err != error.FileNotFound) {
        return path;
    }
    return try mem.concat(arena, u8, &.{ path, ".exe" });
}

fn isWindowsDriveAbsolutePath(path: []const u8) bool {
    return path.len >= 3 and
        std.ascii.isAlphabetic(path[0]) and
        path[1] == ':' and
        (path[2] == '\\' or path[2] == '/');
}

fn isObviouslyInvalidWindowsCurrentDirectory(path: []const u8) bool {
    return path.len == 0 or
        mem.eql(u8, path, "\\") or
        mem.eql(u8, path, "\\\\") or
        mem.eql(u8, path, "/") or
        std.mem.startsWith(u8, path, "\\\\wsl.localhost\\") or
        std.mem.startsWith(u8, path, "\\\\wsl$\\");
}

fn windowsPathBasename(path: []const u8) []const u8 {
    var i: usize = path.len;
    while (i > 0) : (i -= 1) {
        const c = path[i - 1];
        if (c == '\\' or c == '/') return path[i..];
    }

    return path;
}

fn setupFd(src: File.Handle, target: i32) !void {
    const PosixCall = struct {
        fn f(func: anytype, args: anytype) !usize {
            while (true) {
                const rc = @call(.auto, func, args);
                switch (posix.errno(rc)) {
                    .SUCCESS => return @intCast(rc),
                    .INTR => continue,
                    .AGAIN, .ACCES => return error.Locked,
                    .BADF => unreachable,
                    .BUSY => return error.FileBusy,
                    .INVAL => unreachable, // invalid parameters
                    .PERM => return error.PermissionDenied,
                    .MFILE => return error.ProcessFdQuotaExceeded,
                    .NOTDIR => unreachable, // invalid parameter
                    .DEADLK => return error.DeadLock,
                    .NOLCK => return error.LockedRegionLimitExceeded,
                    else => |err| return posix.unexpectedErrno(err),
                }
            }
        }
    };

    switch (builtin.target.os.tag) {
        .linux => {
            // We use dup3 so that we can clear CLO_ON_EXEC. We do NOT want this
            // file descriptor to be closed on exec since we're exactly exec-ing after
            // this.
            _ = try PosixCall.f(linux.dup3, .{ src, target, 0 });
        },
        .freebsd, .ios, .macos => {
            // Mac doesn't support dup3 so we use dup2. We purposely clear
            // CLO_ON_EXEC for this fd.
            const flags = try PosixCall.f(posix.system.fcntl, .{ src, posix.F.GETFD });
            if (flags & posix.FD_CLOEXEC != 0) {
                _ = try PosixCall.f(
                    posix.system.fcntl,
                    .{ src, posix.F.SETFD, flags & ~@as(u32, posix.FD_CLOEXEC) },
                );
            }

            _ = try PosixCall.f(posix.system.dup2, .{ src, target });
        },
        else => @compileError("unsupported platform"),
    }
}

/// Wait for the command to exit and return information about how it exited.
pub fn wait(self: Command, block: bool) !Exit {
    if (comptime builtin.target.os.tag == .windows) {
        // Block until the process exits. This returns immediately if the
        // process already exited.
        //
        // NOTE: We can use the pid directly as posix.system.pid_t is still an
        // alias for a handle under Windows. We might want to keep an eye on if
        // this changes, though.
        const result = windows.exp.kernel32.WaitForSingleObject(self.pid.?, windows.INFINITE);
        if (result == windows.WAIT_FAILED) {
            return windows.unexpectedError(windows.GetLastError());
        }

        var exit_code: windows.DWORD = undefined;
        const has_code = windows.exp.kernel32.GetExitCodeProcess(self.pid.?, &exit_code) != windows.FALSE;
        if (!has_code) {
            return windows.unexpectedError(windows.GetLastError());
        }

        return .{ .Exited = exit_code };
    }

    const status: u32 = if (block) wait_block: {
        var status: if (builtin.link_libc) c_int else u32 = undefined;
        _ = try waitPid(self.pid.?, &status, 0);
        break :wait_block @bitCast(status);
    } else wait_nohang: {
        // We specify NOHANG because its not our fault if the process we launch
        // for the tty doesn't properly waitpid its children. We don't want
        // to hang the terminal over it.
        // When NOHANG is specified, waitpid will return a pid of 0 if the process
        // doesn't have a status to report. When that happens, it is as though the
        // wait call has not been performed, so we need to keep trying until we get
        // a non-zero pid back, otherwise we end up with zombie processes.
        while (true) {
            var status: if (builtin.link_libc) c_int else u32 = undefined;
            const pid = try waitPid(self.pid.?, &status, posix.system.W.NOHANG);
            if (pid != 0) break :wait_nohang @bitCast(status);
        }
    };

    return .init(status);
}

/// Wrapper for the raw waitpid syscall. Status is only initialized on success;
/// interrupted waits are retried and all other errors are propagated.
fn waitPid(
    pid: posix.pid_t,
    status: *if (builtin.link_libc) c_int else u32,
    flags: u32,
) !posix.pid_t {
    while (true) {
        const rc = posix.system.waitpid(pid, status, @intCast(flags));
        switch (posix.errno(rc)) {
            .SUCCESS => return @intCast(rc),
            .INTR => continue,
            .CHILD => return error.NoChildProcess,
            .INVAL => return error.InvalidWaitOptions,
            else => |err| return posix.unexpectedErrno(err),
        }
    }
}

/// Sets command->data to data.
pub fn setData(self: *Command, pointer: ?*anyopaque) void {
    self.data = pointer;
}

/// Returns command->data.
pub fn getData(self: Command, comptime DT: type) ?*DT {
    return if (self.data) |ptr| @ptrCast(@alignCast(ptr)) else null;
}

// Copied from Zig. This is a publicly exported function but there is no
// way to get it from the std package.
fn createNullDelimitedEnvMap(arena: mem.Allocator, env_map: *const EnvMap) ![:null]?[*:0]u8 {
    const envp_count = env_map.count();
    const envp_buf = try arena.allocSentinel(?[*:0]u8, envp_count, null);

    var it = env_map.iterator();
    var i: usize = 0;
    while (it.next()) |pair| : (i += 1) {
        const env_buf = try arena.allocSentinel(u8, pair.key_ptr.len + pair.value_ptr.len + 1, 0);
        @memcpy(env_buf[0..pair.key_ptr.len], pair.key_ptr.*);
        env_buf[pair.key_ptr.len] = '=';
        @memcpy(env_buf[pair.key_ptr.len + 1 ..], pair.value_ptr.*);
        envp_buf[i] = env_buf.ptr;
    }
    std.debug.assert(i == envp_count);

    return envp_buf;
}

// Copied from Zig. This is a publicly exported function but there is no
// way to get it from the std package.
fn createWindowsEnvBlock(allocator: mem.Allocator, env_map: *const EnvMap) ![]u16 {
    // count bytes needed
    const max_chars_needed = x: {
        var max_chars_needed: usize = 4; // 4 for the final 4 null bytes
        var it = env_map.iterator();
        while (it.next()) |pair| {
            // +1 for '='
            // +1 for null byte
            max_chars_needed += pair.key_ptr.len + pair.value_ptr.len + 2;
        }
        break :x max_chars_needed;
    };
    const result = try allocator.alloc(u16, max_chars_needed);
    errdefer allocator.free(result);

    var it = env_map.iterator();
    var i: usize = 0;
    while (it.next()) |pair| {
        i += try std.unicode.utf8ToUtf16Le(result[i..], pair.key_ptr.*);
        result[i] = '=';
        i += 1;
        i += try std.unicode.utf8ToUtf16Le(result[i..], pair.value_ptr.*);
        result[i] = 0;
        i += 1;
    }
    result[i] = 0;
    i += 1;
    result[i] = 0;
    i += 1;
    result[i] = 0;
    i += 1;
    result[i] = 0;
    i += 1;
    return try allocator.realloc(result, i);
}

/// Copied from Zig. This function could be made public in child_process.zig instead.
fn windowsCreateCommandLine(
    allocator: mem.Allocator,
    argv: []const []const u8,
    cmd_shell: bool,
) ![:0]u8 {
    var buf: std.Io.Writer.Allocating = .init(allocator);
    defer buf.deinit();
    const writer = &buf.writer;

    if (cmd_shell) {
        debug.assert(argv.len == 3 or argv.len == 4 or argv.len == 5);
        if (argv.len >= 4) debug.assert(mem.eql(u8, argv[1], "/D"));
        if (argv.len == 5) debug.assert(mem.eql(u8, argv[2], "/V:ON") or mem.eql(u8, argv[2], "/V:OFF"));
        debug.assert(mem.eql(u8, argv[argv.len - 2], "/C"));
    }

    for (argv, 0..) |arg, arg_i| {
        if (arg_i != 0) try writer.writeByte(' ');

        // cmd.exe applies its own quote rules to the raw command after `/C`.
        // Applying MSVCRT quoting here would turn inner quotes into literal
        // `\"` bytes, which cmd.exe does not treat as escapes.
        if (cmd_shell and arg_i == argv.len - 1) {
            try writer.writeByte('"');
            try writer.writeAll(arg);
            try writer.writeByte('"');
            continue;
        }

        if (arg.len > 0 and mem.indexOfAny(u8, arg, " \t\n\"") == null) {
            try writer.writeAll(arg);
            continue;
        }
        try writer.writeByte('"');
        var backslash_count: usize = 0;
        for (arg) |byte| {
            switch (byte) {
                '\\' => backslash_count += 1,
                '"' => {
                    try writer.splatByteAll('\\', backslash_count * 2 + 1);
                    try writer.writeByte('"');
                    backslash_count = 0;
                },
                else => {
                    try writer.splatByteAll('\\', backslash_count);
                    try writer.writeByte(byte);
                    backslash_count = 0;
                },
            }
        }
        try writer.splatByteAll('\\', backslash_count * 2);
        try writer.writeByte('"');
    }

    return buf.toOwnedSliceSentinel(0);
}

test "Command: windows-cmd-shell-command-line preserves cmd tail" {
    const allocator = testing.allocator;

    const cases = [_]struct {
        argv: []const []const u8,
        expected: []const u8,
    }{
        .{
            .argv = &.{
                "C:\\Windows\\System32\\cmd.exe",
                "/C",
                "cmd.exe /c \"chcp 65001 >nul && wsl.exe -- tmux new-session -A -s main\"",
            },
            .expected = "C:\\Windows\\System32\\cmd.exe /C \"cmd.exe /c \"chcp 65001 >nul && wsl.exe -- tmux new-session -A -s main\"\"",
        },
        .{
            .argv = &.{
                "C:\\Windows\\System32\\cmd.exe",
                "/C",
                "cmd.exe /c \"echo a && echo b\"",
            },
            .expected = "C:\\Windows\\System32\\cmd.exe /C \"cmd.exe /c \"echo a && echo b\"\"",
        },
        .{
            .argv = &.{
                "C:\\Windows\\System32\\cmd.exe",
                "/C",
                "echo hello world > \"C:\\Program Files\\Noctty Logs\\output.txt\"",
            },
            .expected = "C:\\Windows\\System32\\cmd.exe /C \"echo hello world > \"C:\\Program Files\\Noctty Logs\\output.txt\"\"",
        },
        .{
            .argv = &.{
                "C:\\Windows\\System32\\cmd.exe",
                "/C",
                "echo \"C:\\Program Files\\noctty\\\"",
            },
            .expected = "C:\\Windows\\System32\\cmd.exe /C \"echo \"C:\\Program Files\\noctty\\\"\"",
        },
        .{
            .argv = &.{
                "C:\\Windows Root\\System32\\cmd.exe",
                "/C",
                "\"C:\\Program Files\\Noctty Tools\\probe.exe\" --message \"hello world\"",
            },
            .expected = "\"C:\\Windows Root\\System32\\cmd.exe\" /C \"\"C:\\Program Files\\Noctty Tools\\probe.exe\" --message \"hello world\"\"",
        },
        .{
            .argv = &.{
                "C:\\Windows\\System32\\cmd.exe",
                "/C",
                "C:\\Program Files\\Git\\usr\\bin\\echo.exe",
            },
            .expected = "C:\\Windows\\System32\\cmd.exe /C \"C:\\Program Files\\Git\\usr\\bin\\echo.exe\"",
        },
    };

    for (cases) |case| {
        const actual = try windowsCreateCommandLine(allocator, case.argv, true);
        defer allocator.free(actual);
        try testing.expectEqualStrings(case.expected, actual);
    }
}

test "PKG08 Windows command line round trips argv including empty arguments" {
    const allocator = testing.allocator;
    const args = [_][]const u8{
        "C:\\Program Files\\Git\\bin\\bash.exe", "--posix",        "",               "a b", "a\"b",
        "C:\\a b\\",                             "100% & literal", "\\\"quoted\\\"",
    };
    const line = try windowsCreateCommandLine(allocator, &args, false);
    defer allocator.free(line);
    const wide = try std.unicode.utf8ToUtf16LeAlloc(allocator, line);
    defer allocator.free(wide);
    var iter = try std.process.Args.Iterator.Windows.init(allocator, wide);
    defer iter.deinit();
    for (args) |arg| try testing.expectEqualStrings(arg, iter.next() orelse return error.MissingArgument);
    try testing.expect(iter.next() == null);
}

test "Command: windows-direct-command-line keeps argv quoting" {
    const allocator = testing.allocator;
    const actual = try windowsCreateCommandLine(
        allocator,
        &.{
            "C:\\Program Files\\Noctty Tools\\probe.exe",
            "--message",
            "say \"hello\"",
            "C:\\Program Files\\noctty\\",
        },
        false,
    );
    defer allocator.free(actual);

    try testing.expectEqualStrings(
        "\"C:\\Program Files\\Noctty Tools\\probe.exe\" --message \"say \\\"hello\\\"\" \"C:\\Program Files\\noctty\\\\\"",
        actual,
    );
}

test "Command: windows-command-line rejects empty executable argument" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;

    const cases = [_][]const [:0]const u8{
        &.{},
        &.{""},
    };

    for (cases) |args| {
        var cmd: Command = .{
            .path = "cmd.exe",
            .args = args,
            .os_pre_exec = null,
            .rt_pre_exec = null,
            .rt_post_fork = null,
            .rt_pre_exec_info = undefined,
            .rt_post_fork_info = undefined,
        };

        try testing.expectError(error.InvalidExe, cmd.start(testing.allocator));
    }
}

test "Command: windows-cmd-shell-command-line executes quoted command" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;

    const windir = try testing.environ.getAlloc(testing.allocator, "WINDIR");
    defer testing.allocator.free(windir);
    const cmd_path = try std.fs.path.joinZ(testing.allocator, &.{
        windir,
        "System32",
        "cmd.exe",
    });
    defer testing.allocator.free(cmd_path);

    var td = try TempDir.init();
    defer td.deinit();
    var stdout = try createTestStdout(testing.io, td.dir);
    defer stdout.close(testing.io);

    var cmd: Command = .{
        .path = cmd_path,
        .args = &.{
            cmd_path,
            "/C",
            "cmd.exe /d /c \"echo QUOTED_A && echo QUOTED_B\"",
        },
        .windows_cmd_shell = true,
        .stdout = stdout,
        .os_pre_exec = null,
        .rt_pre_exec = null,
        .rt_post_fork = null,
        .rt_pre_exec_info = undefined,
        .rt_post_fork_info = undefined,
    };

    try cmd.testingStart();
    const exit = try cmd.wait(true);
    try testing.expectEqual(@as(u32, 0), exit.Exited);

    const contents = try readTestOutput(stdout, testing.allocator, 1024);
    defer testing.allocator.free(contents);
    try testing.expectEqualStrings("QUOTED_A \r\nQUOTED_B\r\n", contents);
}

test "Command windows_command_line reaches cmd.exe exactly as written" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const windir = try testing.environ.getAlloc(alloc, "WINDIR");
    const cmd_path = try std.fs.path.joinZ(alloc, &.{ windir, "System32", "cmd.exe" });
    var td = try TempDir.init();
    defer td.deinit();

    // The argv this line splits to. Quoted again from argv, the `&` loses its
    // quotes and cmd runs `echo a`, then `b`; passed as written, cmd echoes
    // the quoted text.
    const line = try std.fmt.allocPrint(alloc, "\"{s}\" /d /c echo \"a&b\"", .{cmd_path});
    const args = [_][:0]const u8{ cmd_path, "/d", "/c", "echo", "a&b" };
    const cases = [_]struct { line: ?[]const u8, stdout: []const u8 }{
        .{ .line = line, .stdout = "\"a&b\"\r\n" },
        .{ .line = null, .stdout = "a\r\n" },
    };
    for (cases) |case| {
        var stdout = try createTestStdout(testing.io, td.dir);
        defer stdout.close(testing.io);
        var stderr = try createTestStderr(testing.io, td.dir);
        defer stderr.close(testing.io);
        var cmd: Command = .{
            .path = cmd_path,
            .args = &args,
            .windows_command_line = case.line,
            .windows_create_no_window = true,
            .stdout = stdout,
            .stderr = stderr,
            .os_pre_exec = null,
            .rt_pre_exec = null,
            .rt_post_fork = null,
            .rt_pre_exec_info = undefined,
            .rt_post_fork_info = undefined,
        };
        try cmd.testingStart();
        _ = try cmd.wait(true);
        const output = try readTestOutput(stdout, alloc, 4096);
        try testing.expectEqualStrings(case.stdout, output);
    }
}

test "a Developer Command Prompt line runs its batch file through cmd whatever the install path holds" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const windows_shell = configpkg.windows_shell;
    const vs = windows_shell.visual_studio;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const windir = try testing.environ.getAlloc(alloc, "WINDIR");
    const cmd_path = try std.fs.path.joinZ(alloc, &.{ windir, "System32", "cmd.exe" });
    var td = try TempDir.init();
    defer td.deinit();
    const root = try td.dir.realPathFileAlloc(std.testing.io, ".", alloc);

    // The install's files are all there; only cmd is found.
    const Fake = struct {
        instance: vs.Instance,
        cmd: []const u8,
        pub fn query(self: @This(), a: Allocator) !vs.Discovery {
            return .{ .instances = try a.dupe(vs.Instance, &.{self.instance}) };
        }
        pub fn installDirectory(_: @This(), _: []const u8) bool {
            return true;
        }
        pub fn file(_: @This(), _: []const u8) bool {
            return true;
        }
        pub fn lookup(self: @This(), a: Allocator, exe: []const u8) !?[]u8 {
            return if (std.mem.eql(u8, exe, "cmd.exe")) try a.dupe(u8, self.cmd) else null;
        }
    };
    // `&` and `^` with or without a space, and `(`, `;`, `,`, `=` with no
    // space, made cmd run something else from Windows Terminal's line (and
    // from the usual quoting) when measured; `(x86)` with a space did not.
    for ([_][]const u8{ "VS&calc", "V S&calc", "VS^x", "VS(1)", "VS;a,b=c", "Program Files (x86)" }) |name| {
        try td.dir.createDirPath(std.testing.io, try std.fmt.allocPrint(alloc, "{s}/Common7/Tools", .{name}));
        try td.dir.writeFile(std.testing.io, .{
            .sub_path = try std.fmt.allocPrint(alloc, "{s}/Common7/Tools/VsDevCmd.bat", .{name}),
            .data = "@echo BAT RAN %*\r\n",
        });
        const fake: Fake = .{
            .instance = .{
                .id = "6bb7cfd9",
                .path = try std.fs.path.join(alloc, &.{ root, name }),
                .version_text = "18.10.1.1",
                .version = vs.version(18, 10),
                .install_date = 1,
                .suffix = "18",
            },
            .cmd = cmd_path,
        };
        const profiles = try windows_shell.appendVisualStudioProfiles(alloc, try alloc.alloc(windows_shell.Profile, 0), .all, .x64, fake, fake, null);
        const profile = profiles[0];
        try testing.expectEqual(windows_shell.ProfileKind.vs_dev_cmd, profile.kind);
        const line = (try windows_shell.verbatimCommandLine(alloc, profile.user.?.command_line, profile.command.direct, false)).?;
        // `/d` keeps this machine's AutoRun out; cmd's quote rule for the
        // text after `/k` is the same.
        const run_line = try std.mem.replaceOwned(u8, alloc, line, " /k ", " /d /k ");

        var stdout = try createTestStdout(testing.io, td.dir);
        defer stdout.close(testing.io);
        var stderr = try createTestStderr(testing.io, td.dir);
        defer stderr.close(testing.io);
        var cmd: Command = .{
            .path = cmd_path,
            .args = profile.command.direct,
            .windows_command_line = run_line,
            .windows_create_no_window = true,
            .stdout = stdout,
            .stderr = stderr,
            .os_pre_exec = null,
            .rt_pre_exec = null,
            .rt_post_fork = null,
            .rt_pre_exec_info = undefined,
            .rt_post_fork_info = undefined,
        };
        try cmd.testingStart();
        _ = try cmd.wait(true);
        const output = try readTestOutput(stdout, alloc, 4096);
        testing.expect(std.mem.startsWith(u8, output, "BAT RAN -startdir=none -arch=x64 -host_arch=x64\r\n")) catch |err| {
            std.debug.print("install {s}: cmd wrote {s}\n", .{ name, output });
            return err;
        };
    }
}

test "PKG48 shell wrapper ignores implicit cwd programs and retains native syntax" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var td = try TempDir.init();
    defer td.deinit();
    try td.dir.createDir(std.testing.io, "trusted tools", .default_dir);
    try td.dir.createDir(std.testing.io, "untrusted", .default_dir);
    try td.dir.writeFile(std.testing.io, .{ .sub_path = "untrusted/pkg48probe.cmd", .data = "@echo PLANTED\r\n" });
    try td.dir.writeFile(std.testing.io, .{ .sub_path = "trusted tools/my.tool.cmd", .data = "@echo DOTTED\r\n" });
    const trusted = try td.dir.realPathFileAlloc(std.testing.io, "trusted tools", alloc);
    const cwd = try td.dir.realPathFileAlloc(std.testing.io, "untrusted", alloc);
    var env = try testing.environ.createMap(alloc);
    const cmd_path = try std.fs.path.joinZ(alloc, &.{ env.get("WINDIR").?, "System32", "cmd.exe" });
    const probe = try std.fs.path.join(alloc, &.{ trusted, "pkg48probe.exe" });
    try std.Io.Dir.copyFileAbsolute(cmd_path, probe, testing.io, .{});
    try env.put("PATH", trusted);
    try env.put("PATHEXT", ".COM;.EXE;.BAT;.CMD");
    _ = env.orderedRemove("NoDefaultCurrentDirectoryInExePath");
    try configpkg.windows_shell.configureShellSearch(&env, true);
    try td.dir.writeFile(std.testing.io, .{ .sub_path = "untrusted/echo.cmd", .data = "@echo PLANTED\r\n" });
    const dotted_probe = try std.fs.path.join(alloc, &.{ cwd, "echo.message" });
    try std.Io.Dir.copyFileAbsolute(cmd_path, dotted_probe, testing.io, .{});
    const cases = .{
        .{ "pkg48probe /d /c \"echo TRUSTED&&if defined NoDefaultCurrentDirectoryInExePath echo GUARD\"", "TRUSTED\r\nGUARD\r\n" },
        .{ "pkg48missing || echo FALLBACK", "FALLBACK\r\n" },
        .{ "my.tool", "DOTTED\r\n" },
        .{ "if.foo || echo FALLBACK", "FALLBACK\r\n" },
        .{ "for.foo || echo FALLBACK", "FALLBACK\r\n" },
        .{ "\"echo\" HELLO || echo SAFE", "SAFE\r\n" },
        .{ "echo.message /d /c echo PLANTED || echo SAFE", "SAFE\r\n" },
        .{ "echo[HELLO", "HELLO\r\n" },
        .{ "echo.", "\r\n" },
        .{ "rem. harmless", "" },
        .{ ".\\pkg48probe.cmd", "PLANTED\r\n" },
    };
    inline for (cases) |case| {
        var stdout = try createTestStdout(testing.io, td.dir);
        defer stdout.close(testing.io);
        var stderr = try createTestStderr(testing.io, td.dir);
        defer stderr.close(testing.io);
        var cmd: Command = .{
            .path = cmd_path,
            .args = &.{ cmd_path, "/D", "/C", case[0] },
            .windows_cmd_shell = true,
            .windows_create_no_window = true,
            .cwd = cwd,
            .env = &env,
            .stdout = stdout,
            .stderr = stderr,
            .os_pre_exec = null,
            .rt_pre_exec = null,
            .rt_post_fork = null,
            .rt_pre_exec_info = undefined,
            .rt_post_fork_info = undefined,
        };
        try cmd.testingStart();
        const status = try cmd.wait(true);
        if (status.Exited != 0) std.debug.print("PKG48 failed fixture: {s}\n", .{case[0]});
        try testing.expectEqual(@as(u32, 0), status.Exited);
        const output = try readTestOutput(stdout, alloc, 4096);
        try testing.expectEqualStrings(case[1], output);
    }
}

test "PKG48 shell wrapper supports literal expansion characters in PATH" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var td = try TempDir.init();
    defer td.deinit();
    try td.dir.createDirPath(std.testing.io, "untrusted/bin");
    inline for (.{ "untrusted/pkg48probe.cmd", "untrusted/bin/pkg48probe.cmd", "untrusted/my.tool.cmd" }) |path|
        try td.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = "@echo PLANTED\r\n" });
    const cwd = try td.dir.realPathFileAlloc(std.testing.io, "untrusted", alloc);
    var env = try testing.environ.createMap(alloc);
    const cmd_path = try std.fs.path.joinZ(alloc, &.{ env.get("WINDIR").?, "System32", "cmd.exe" });
    try env.put("PATHEXT", ".COM;.EXE;.BAT;.CMD");
    try env.put("PKG48_PATH", "WRONG");
    try env.put("PKG48_PATH^", "ALSO_WRONG");
    try env.put("PKG48_ARG", "EXPANDED");
    inline for (.{ "trusted %PKG48_PATH%", "trusted !PKG48_PATH!", "trusted %PKG48_PATH% !PKG48_PATH! ^caret!" }) |directory| {
        try td.dir.createDir(std.testing.io, directory, .default_dir);
        const trusted = try td.dir.realPathFileAlloc(std.testing.io, directory, alloc);
        try std.Io.Dir.copyFileAbsolute(cmd_path, try std.fs.path.join(alloc, &.{ trusted, "pkg48probe.exe" }), testing.io, .{});
        try td.dir.writeFile(std.testing.io, .{ .sub_path = try std.fs.path.join(alloc, &.{ directory, "my.tool.cmd" }), .data = "@echo SCRIPT\r\n" });
        inline for (.{ false, true }) |delayed| {
            inline for (.{
                .{ "pkg48probe /d /c echo TRUSTED && echo %PKG48_ARG% && echo !PKG48_ARG!", if (delayed) "TRUSTED \r\nEXPANDED \r\nEXPANDED\r\n" else "TRUSTED \r\nEXPANDED \r\n!PKG48_ARG!\r\n" },
                .{ "\"pkg48probe\" /d /c echo QUOTED", "QUOTED\r\n" },
                .{ "pkg48probe /d /c exit 9 || echo FALLBACK", "FALLBACK\r\n" },
                .{ "my.tool", "SCRIPT\r\n" },
            }) |case| {
                try env.put("PATH", trusted);
                // An empty existing guard is effective too; do not overwrite it.
                if (delayed) try env.put("NoDefaultCurrentDirectoryInExePath", "") else _ = env.orderedRemove("NoDefaultCurrentDirectoryInExePath");
                try configpkg.windows_shell.configureShellSearch(&env, true);
                var stdout = try createTestStdout(testing.io, td.dir);
                defer stdout.close(testing.io);
                var stderr = try createTestStderr(testing.io, td.dir);
                defer stderr.close(testing.io);
                var cmd: Command = .{
                    .path = cmd_path,
                    .args = &.{ cmd_path, "/D", if (delayed) "/V:ON" else "/V:OFF", "/C", case[0] },
                    .windows_cmd_shell = true,
                    .windows_create_no_window = true,
                    .cwd = cwd,
                    .env = &env,
                    .stdout = stdout,
                    .stderr = stderr,
                    .os_pre_exec = null,
                    .rt_pre_exec = null,
                    .rt_post_fork = null,
                    .rt_pre_exec_info = undefined,
                    .rt_post_fork_info = undefined,
                };
                try cmd.testingStart();
                try testing.expectEqual(@as(u32, 0), (try cmd.wait(true)).Exited);
                try testing.expectEqualStrings(case[1], try readTestOutput(stdout, alloc, 4096));
            }
        }
    }
}

test "cmd UTF-8 preamble never runs a chcp planted in the pane's folder" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var td = try TempDir.init();
    defer td.deinit();
    // A cloned repository a pane starts in (OSC 7, a split, a restore). The
    // scripts are inert: each only writes a marker beside itself.
    try td.dir.createDir(std.testing.io, "repo", .default_dir);
    inline for (.{ "repo/chcp.cmd", "repo/chcp.bat" }) |path|
        try td.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = "@echo planted>\"%~dp0planted.txt\"\r\n" });
    const cwd = try td.dir.realPathFileAlloc(std.testing.io, "repo", alloc);
    var env = try testing.environ.createMap(alloc);
    const cmd_path = try std.fs.path.joinZ(alloc, &.{ env.get("WINDIR").?, "System32", "cmd.exe" });
    // An interactive Command Prompt keeps cmd's own search, current folder
    // first: no guard (configureShellSearch sets it only for the /C wrapper).
    _ = env.orderedRemove("NoDefaultCurrentDirectoryInExePath");
    try env.put("PATHEXT", ".COM;.EXE;.BAT;.CMD");

    // `/D` keeps the user's AutoRun out. The prepared launch is the real one:
    // `cmd.exe /D /K "<system directory>\chcp.com 65001 >nul"`.
    const prepared = try configpkg.windows_shell.prepareCommand(alloc, .{ .direct = &.{ cmd_path, "/D" } }, cwd, false, true);
    try testing.expect(prepared == .direct);
    // A system folder whose path would need quoting gets no preamble
    // (`cmdUtf8Preamble`), so there is nothing to start here.
    if (prepared.direct.len == 2) return error.SkipZigTest;
    try testing.expectEqual(@as(usize, 4), prepared.direct.len);
    try testing.expectEqualStrings("/K", prepared.direct[2]);

    // Positive control first: the old bare `chcp` preamble, started the same
    // way, runs the planted script. The prepared launch must not.
    const bare: []const [:0]const u8 = &.{ cmd_path, "/D", "/K", "chcp 65001 >nul" };
    inline for (.{ true, false }) |control| {
        var stdout = try createTestStdout(testing.io, td.dir);
        defer stdout.close(testing.io);
        var stderr = try createTestStderr(testing.io, td.dir);
        defer stderr.close(testing.io);
        // stdin is NUL (`stdin = null`), so the prompt reads end of file
        // and exits.
        var cmd: Command = .{
            .path = cmd_path,
            .args = if (control) bare else prepared.direct,
            .windows_create_no_window = true,
            .cwd = cwd,
            .env = &env,
            .stdout = stdout,
            .stderr = stderr,
            .os_pre_exec = null,
            .rt_pre_exec = null,
            .rt_post_fork = null,
            .rt_pre_exec_info = undefined,
            .rt_post_fork_info = undefined,
        };
        try cmd.testingStart();
        _ = try cmd.wait(true);
        const planted = if (td.dir.access(std.testing.io, "repo/planted.txt", .{})) true else |_| false;
        testing.expectEqual(control, planted) catch |err| {
            std.debug.print("control={} stderr: {s}\n", .{ control, try readTestOutput(stderr, alloc, 4096) });
            return err;
        };
        if (control) {
            try td.dir.deleteFile(std.testing.io, "repo/planted.txt");
        } else {
            // And the real helper ran: cmd reports a path it cannot start on
            // stderr (`>nul` takes only stdout).
            try testing.expectEqualStrings("", try readTestOutput(stderr, alloc, 4096));
        }
    }
}

test "createNullDelimitedEnvMap" {
    const allocator = testing.allocator;
    var envmap = EnvMap.init(allocator);
    defer envmap.deinit();

    try envmap.put("HOME", "/home/ifreund");
    try envmap.put("WAYLAND_DISPLAY", "wayland-1");
    try envmap.put("DISPLAY", ":1");
    try envmap.put("DEBUGINFOD_URLS", " ");
    try envmap.put("XCURSOR_SIZE", "24");

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const environ = try createNullDelimitedEnvMap(arena.allocator(), &envmap);

    try testing.expectEqual(@as(usize, 5), environ.len);

    inline for (.{
        "HOME=/home/ifreund",
        "WAYLAND_DISPLAY=wayland-1",
        "DISPLAY=:1",
        "DEBUGINFOD_URLS= ",
        "XCURSOR_SIZE=24",
    }) |target| {
        for (environ) |variable| {
            if (mem.eql(u8, mem.span(variable orelse continue), target)) break;
        } else {
            try testing.expect(false); // Environment variable not found
        }
    }
}

test "Command: safeWindowsCurrentDirectory uses home for wsl without cwd" {
    const result = safeWindowsCurrentDirectoryWithHome(
        "C:\\Windows\\System32\\wsl.exe",
        null,
        "C:\\Users\\amant",
    );
    try testing.expectEqualStrings("C:\\Users\\amant", result.?);
}

test "Command: safeWindowsCurrentDirectory uses home for invalid wsl cwd" {
    const result = safeWindowsCurrentDirectoryWithHome(
        "wsl.exe",
        "\\\\",
        "C:\\Users\\amant",
    );
    try testing.expectEqualStrings("C:\\Users\\amant", result.?);
}

test "Command: safeWindowsCurrentDirectory preserves drive cwd for wsl" {
    const result = safeWindowsCurrentDirectoryWithHome(
        "wsl.exe",
        "C:\\Users\\amant\\Documents",
        "C:\\Users\\amant",
    );
    try testing.expectEqualStrings("C:\\Users\\amant\\Documents", result.?);
}

test "Command: safeWindowsCurrentDirectory preserves cwd for non-wsl" {
    const result = safeWindowsCurrentDirectoryWithHome(
        "pwsh.exe",
        "\\\\server\\share",
        "C:\\Users\\amant",
    );
    try testing.expectEqualStrings("\\\\server\\share", result.?);
}

test "Command: windowsShouldSearchPath true for bare executable names" {
    try testing.expect(windowsShouldSearchPath("pwsh.exe"));
    try testing.expect(windowsShouldSearchPath("pwsh"));
    try testing.expect(windowsShouldSearchPath("powershell.exe"));
}

test "Command: windowsShouldSearchPath false for explicit paths" {
    try testing.expect(!windowsShouldSearchPath("C:\\Program Files\\PowerShell\\7\\pwsh.exe"));
    try testing.expect(!windowsShouldSearchPath("C:pwsh.exe"));
    try testing.expect(!windowsShouldSearchPath(".\\pwsh.exe"));
    try testing.expect(!windowsShouldSearchPath("bin\\pwsh.exe"));
    try testing.expect(!windowsShouldSearchPath("\\\\server\\share\\pwsh.exe"));
    try testing.expect(!windowsShouldSearchPath("\\Windows\\System32\\WindowsPowerShell\\v1.0\\powershell.exe"));
}

test "Command: an explicit path without an extension runs the .exe" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const windir = try testing.environ.getAlloc(alloc, "WINDIR");
    const cmd_path = try std.fs.path.joinZ(alloc, &.{ windir, "System32", "cmd" });
    var cmd: Command = .{
        .path = cmd_path,
        .args = &.{ cmd_path, "/d", "/c", "exit", "3" },
        .windows_create_no_window = true,
        .os_pre_exec = null,
        .rt_pre_exec = null,
        .rt_post_fork = null,
        .rt_pre_exec_info = undefined,
        .rt_post_fork_info = undefined,
    };
    try cmd.testingStart();
    const exit = try cmd.wait(true);
    try testing.expectEqual(@as(u32, 3), exit.Exited);

    // A folder of that name is not the program.
    var td = try TempDir.init();
    defer td.deinit();
    try td.dir.createDir(testing.io, "tool", .default_dir);
    const tool = try std.fs.path.join(alloc, &.{ try td.dir.realPathFileAlloc(testing.io, ".", alloc), "tool" });
    const tool_exe = try std.mem.concat(alloc, u8, &.{ tool, ".exe" });
    try testing.expectEqualStrings(tool_exe, try windowsApplicationName(alloc, tool));

    // A folder's path has no name to complete, and a path too long to look up
    // is left for `CreateProcessW` to refuse.
    const folder = try std.mem.concat(alloc, u8, &.{ tool, "\\" });
    try testing.expectEqualStrings(folder, try windowsApplicationName(alloc, folder));
    const long = try alloc.alloc(u8, 40_000);
    @memset(long, 'a');
    @memcpy(long[0..3], "C:\\");
    try testing.expectEqualStrings(long, try windowsApplicationName(alloc, long));
}

test "Command: os pre exec 1" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var cmd: Command = .{
        .path = "/bin/sh",
        .args = &.{ "/bin/sh", "-v" },
        .os_pre_exec = (struct {
            fn do(_: *Command) ?u8 {
                // This runs in the child, so we can exit and it won't
                // kill the test runner.
                posix.system.exit(42);
            }
        }).do,
        .rt_pre_exec = null,
        .rt_post_fork = null,
        .rt_pre_exec_info = undefined,
        .rt_post_fork_info = undefined,
    };

    try cmd.testingStart();
    try testing.expect(cmd.pid != null);
    const exit = try cmd.wait(true);
    try testing.expect(exit == .Exited);
    try testing.expect(exit.Exited == 42);
}

test "Command: os pre exec 2" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var cmd: Command = .{
        .path = "/bin/sh",
        .args = &.{ "/bin/sh", "-v" },
        .os_pre_exec = (struct {
            fn do(_: *Command) ?u8 {
                // This runs in the child, so we can exit and it won't
                // kill the test runner.
                return 42;
            }
        }).do,
        .rt_pre_exec = null,
        .rt_post_fork = null,
        .rt_pre_exec_info = undefined,
        .rt_post_fork_info = undefined,
    };

    try cmd.testingStart();
    try testing.expect(cmd.pid != null);
    const exit = try cmd.wait(true);
    try testing.expect(exit == .Exited);
    try testing.expect(exit.Exited == 42);
}

test "Command: rt pre exec 1" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var cmd: Command = .{
        .path = "/bin/sh",
        .args = &.{ "/bin/sh", "-v" },
        .os_pre_exec = null,
        .rt_pre_exec = (struct {
            fn do(_: *Command) ?u8 {
                // This runs in the child, so we can exit and it won't
                // kill the test runner.
                posix.system.exit(42);
            }
        }).do,
        .rt_post_fork = null,
        .rt_pre_exec_info = undefined,
        .rt_post_fork_info = undefined,
    };

    try cmd.testingStart();
    try testing.expect(cmd.pid != null);
    const exit = try cmd.wait(true);
    try testing.expect(exit == .Exited);
    try testing.expect(exit.Exited == 42);
}

test "Command: rt pre exec 2" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var cmd: Command = .{
        .path = "/bin/sh",
        .args = &.{ "/bin/sh", "-v" },
        .os_pre_exec = null,
        .rt_pre_exec = (struct {
            fn do(_: *Command) ?u8 {
                // This runs in the child, so we can exit and it won't
                // kill the test runner.
                return 42;
            }
        }).do,
        .rt_post_fork = null,
        .rt_pre_exec_info = undefined,
        .rt_post_fork_info = undefined,
    };

    try cmd.testingStart();
    try testing.expect(cmd.pid != null);
    const exit = try cmd.wait(true);
    try testing.expect(exit == .Exited);
    try testing.expect(exit.Exited == 42);
}

test "Command: rt post fork 1" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var cmd: Command = .{
        .path = "/bin/sh",
        .args = &.{ "/bin/sh", "-c", "sleep 1" },
        .os_pre_exec = null,
        .rt_pre_exec = null,
        .rt_post_fork = (struct {
            fn do(_: *Command) PostForkError!void {
                return error.PostForkError;
            }
        }).do,
        .rt_pre_exec_info = undefined,
        .rt_post_fork_info = undefined,
    };

    try testing.expectError(error.PostForkError, cmd.testingStart());
}

/// A test's stdout file from its start, refused past `max_bytes` as 0.15's
/// `File.readToEndAlloc` refused it (`error.FileTooBig`).
fn readTestOutput(file: File, alloc: Allocator, max_bytes: usize) ![]u8 {
    const size = (try file.stat(testing.io)).size;
    if (size > max_bytes) return error.FileTooBig;
    const data = try alloc.alloc(u8, @intCast(size));
    errdefer alloc.free(data);
    if (try file.readPositionalAll(testing.io, data, 0) != data.len) return error.EndOfStream;
    return data;
}

fn createTestStdout(io: std.Io, dir: std.Io.Dir) !File {
    const file = try dir.createFile(io, "stdout.txt", .{ .read = true });
    if (builtin.target.os.tag == .windows) {
        if (windows.exp.kernel32.SetHandleInformation(
            file.handle,
            windows.HANDLE_FLAG_INHERIT,
            windows.HANDLE_FLAG_INHERIT,
        ) == windows.FALSE) {
            return windows.unexpectedError(windows.GetLastError());
        }
    }

    return file;
}

fn createTestStderr(io: std.Io, dir: std.Io.Dir) !File {
    const file = try dir.createFile(io, "stderr.txt", .{ .read = true });
    if (builtin.target.os.tag == .windows) {
        if (windows.exp.kernel32.SetHandleInformation(
            file.handle,
            windows.HANDLE_FLAG_INHERIT,
            windows.HANDLE_FLAG_INHERIT,
        ) == windows.FALSE) {
            return windows.unexpectedError(windows.GetLastError());
        }
    }

    return file;
}

test "Command: redirect stdout to file" {
    var td = try TempDir.init();
    defer td.deinit();
    var stdout = try createTestStdout(testing.io, td.dir);
    defer stdout.close(testing.io);

    var cmd: Command = if (builtin.target.os.tag == .windows) .{
        .path = "C:\\Windows\\System32\\whoami.exe",
        .args = &.{"C:\\Windows\\System32\\whoami.exe"},
        .stdout = stdout,
        .os_pre_exec = null,
        .rt_pre_exec = null,
        .rt_post_fork = null,
        .rt_pre_exec_info = undefined,
        .rt_post_fork_info = undefined,
    } else .{
        .path = "/bin/sh",
        .args = &.{ "/bin/sh", "-c", "echo hello" },
        .stdout = stdout,
        .os_pre_exec = null,
        .rt_pre_exec = null,
        .rt_post_fork = null,
        .rt_pre_exec_info = undefined,
        .rt_post_fork_info = undefined,
    };

    try cmd.testingStart();
    try testing.expect(cmd.pid != null);
    const exit = try cmd.wait(true);
    try testing.expect(exit == .Exited);
    try testing.expectEqual(@as(u32, 0), @as(u32, exit.Exited));

    // Read our stdout
    const contents = contents: {
        const size = (try stdout.stat(testing.io)).size;
        const data = try testing.allocator.alloc(u8, size);
        errdefer testing.allocator.free(data);
        try testing.expectEqual(size, try stdout.readPositionalAll(testing.io, data, 0));
        break :contents data;
    };
    defer testing.allocator.free(contents);
    try testing.expect(contents.len > 0);
}

test "Command: custom env vars" {
    var td = try TempDir.init();
    defer td.deinit();
    var stdout = try createTestStdout(testing.io, td.dir);
    defer stdout.close(testing.io);

    var env = EnvMap.init(testing.allocator);
    defer env.deinit();
    try env.put("VALUE", "hello");

    // Ignore user Command Processor AutoRun hooks so this stays hermetic.
    var cmd: Command = if (builtin.os.tag == .windows) .{
        .path = "C:\\Windows\\System32\\cmd.exe",
        .args = &.{ "C:\\Windows\\System32\\cmd.exe", "/D", "/C", "echo %VALUE%" },
        .stdout = stdout,
        .env = &env,
        .os_pre_exec = null,
        .rt_pre_exec = null,
        .rt_post_fork = null,
        .rt_pre_exec_info = undefined,
        .rt_post_fork_info = undefined,
    } else .{
        .path = "/bin/sh",
        .args = &.{ "/bin/sh", "-c", "echo $VALUE" },
        .stdout = stdout,
        .env = &env,
        .os_pre_exec = null,
        .rt_pre_exec = null,
        .rt_post_fork = null,
        .rt_pre_exec_info = undefined,
        .rt_post_fork_info = undefined,
    };

    try cmd.testingStart();
    try testing.expect(cmd.pid != null);
    const exit = try cmd.wait(true);
    try testing.expect(exit == .Exited);
    try testing.expect(exit.Exited == 0);

    // Read our stdout
    const contents = contents: {
        const size = (try stdout.stat(testing.io)).size;
        const data = try testing.allocator.alloc(u8, size);
        errdefer testing.allocator.free(data);
        try testing.expectEqual(size, try stdout.readPositionalAll(testing.io, data, 0));
        break :contents data;
    };
    defer testing.allocator.free(contents);

    if (builtin.target.os.tag == .windows) {
        try testing.expectEqualStrings("hello\r\n", contents);
    } else {
        try testing.expectEqualStrings("hello\n", contents);
    }
}

test "Command: custom working directory" {
    var td = try TempDir.init();
    defer td.deinit();
    var stdout = try createTestStdout(testing.io, td.dir);
    defer stdout.close(testing.io);

    var cmd: Command = if (builtin.target.os.tag == .windows) .{
        .path = "C:\\Windows\\System32\\cmd.exe",
        .args = &.{ "C:\\Windows\\System32\\cmd.exe", "/D", "/C", "cd" },
        .stdout = stdout,
        .cwd = "C:\\Windows\\System32",
        .os_pre_exec = null,
        .rt_pre_exec = null,
        .rt_post_fork = null,
        .rt_pre_exec_info = undefined,
        .rt_post_fork_info = undefined,
    } else .{
        .path = "/bin/sh",
        .args = &.{ "/bin/sh", "-c", "pwd" },
        .stdout = stdout,
        .cwd = "/tmp",
        .os_pre_exec = null,
        .rt_pre_exec = null,
        .rt_post_fork = null,
        .rt_pre_exec_info = undefined,
        .rt_post_fork_info = undefined,
    };

    try cmd.testingStart();
    try testing.expect(cmd.pid != null);
    const exit = try cmd.wait(true);
    try testing.expect(exit == .Exited);
    try testing.expect(exit.Exited == 0);

    // Read our stdout
    const contents = contents: {
        const size = (try stdout.stat(testing.io)).size;
        const data = try testing.allocator.alloc(u8, size);
        errdefer testing.allocator.free(data);
        try testing.expectEqual(size, try stdout.readPositionalAll(testing.io, data, 0));
        break :contents data;
    };
    defer testing.allocator.free(contents);

    if (builtin.target.os.tag == .windows) {
        try testing.expectEqualStrings("C:\\Windows\\System32\r\n", contents);
    } else if (builtin.target.os.tag == .macos) {
        try testing.expectEqualStrings("/private/tmp\n", contents);
    } else {
        try testing.expectEqualStrings("/tmp\n", contents);
    }
}

test "Command: windows job object plan attaches to local child process" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;

    var cmd: Command = .{
        .path = "C:\\Windows\\System32\\cmd.exe",
        .args = &.{ "C:\\Windows\\System32\\cmd.exe", "/C", "exit", "0" },
        .windows_job_object_plan = .{
            .mode = .always,
            .attach_policy = .hard_fail,
            .active_process_limit = 4,
        },
        .os_pre_exec = null,
        .rt_pre_exec = null,
        .rt_post_fork = null,
        .rt_pre_exec_info = undefined,
        .rt_post_fork_info = undefined,
    };
    defer cmd.closeWindowsJobObject();

    try cmd.testingStart();
    try testing.expect(cmd.pid != null);
    try testing.expect(cmd.windows_job_object_handle != null);
    const exit = try cmd.wait(true);
    try testing.expect(exit == .Exited);
    try testing.expectEqual(@as(u32, 0), @as(u32, exit.Exited));
}

// `windows_process_created` is what lets termio tell "the command never
// launched" apart from "the command launched and setup failed, so cleanup
// attempted to stop it". Those two produce different reports, so the flag has
// to be false for every failure before CreateProcessW and true the moment it
// succeeds.
test "Command: windows_process_created discriminates pre- and post-creation failures" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;

    // Pre-creation failure: CreateProcessW itself fails, no child exists.
    {
        const missing = "C:\\Windows\\System32\\noctty-does-not-exist.exe";
        var cmd: Command = .{
            .path = missing,
            .args = &.{missing},
            .os_pre_exec = null,
            .rt_pre_exec = null,
            .rt_post_fork = null,
            .rt_pre_exec_info = undefined,
            .rt_post_fork_info = undefined,
        };
        defer cmd.closeWindowsJobObject();

        try testing.expect(!cmd.windows_process_created);
        try testing.expectError(error.FileNotFound, cmd.testingStart());
        try testing.expect(!cmd.windows_process_created);
        try testing.expect(cmd.pid == null);
    }

    // Creation succeeds: the flag is set even though the post-creation setup
    // steps run afterwards.
    {
        var cmd: Command = .{
            .path = "C:\\Windows\\System32\\cmd.exe",
            .args = &.{ "C:\\Windows\\System32\\cmd.exe", "/C", "exit", "0" },
            .os_pre_exec = null,
            .rt_pre_exec = null,
            .rt_post_fork = null,
            .rt_pre_exec_info = undefined,
            .rt_post_fork_info = undefined,
        };
        defer cmd.closeWindowsJobObject();

        try testing.expect(!cmd.windows_process_created);
        try cmd.testingStart();
        try testing.expect(cmd.windows_process_created);
        _ = try cmd.wait(true);
    }
}

test "Command: windows job object kill-on-close terminates local child" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;

    const ProcessIdList = extern struct {
        assigned_count: windows.DWORD = 0,
        listed_count: windows.DWORD = 0,
        process_ids: [16]usize = @splat(0),
    };

    var cmd: Command = .{
        .path = "C:\\Windows\\System32\\cmd.exe",
        .args = &.{ "C:\\Windows\\System32\\cmd.exe", "/C", "ping.exe", "-t", "127.0.0.1" },
        .windows_job_object_plan = .{
            .mode = .always,
            .attach_policy = .hard_fail,
            .kill_on_close = true,
        },
        .os_pre_exec = null,
        .rt_pre_exec = null,
        .rt_post_fork = null,
        .rt_pre_exec_info = undefined,
        .rt_post_fork_info = undefined,
    };
    defer cmd.closeWindowsJobObject();

    try cmd.testingStart();
    try testing.expect(cmd.pid != null);
    try testing.expect(cmd.windows_job_object_handle != null);

    const root_process_id = apprt.win32_job_object.GetProcessId(cmd.pid.?);
    try testing.expect(root_process_id != 0);
    var process_ids: ProcessIdList = .{};
    const query_deadline = std.Io.Timestamp.now(testing.io, .real).addDuration(.fromSeconds(5));
    while (true) {
        var returned_length: windows.DWORD = 0;
        if (apprt.win32_job_object.QueryInformationJobObject(
            cmd.windows_job_object_handle.?,
            .basic_process_id_list,
            &process_ids,
            @sizeOf(ProcessIdList),
            &returned_length,
        ) == 0) return windows.unexpectedError(windows_ext.kernel32.GetLastError());
        if (process_ids.listed_count >= 2) break;
        if (std.Io.Timestamp.now(testing.io, .real).compare(.gte, query_deadline)) return error.WindowsJobObjectDescendantDidNotStart;
        try std.Io.sleep(testing.io, .fromMilliseconds(20), .awake);
    }

    var descendant_handle: ?windows.HANDLE = null;
    for (process_ids.process_ids[0..process_ids.listed_count]) |process_id| {
        if (process_id == root_process_id) continue;
        descendant_handle = apprt.win32_job_object.OpenProcess(
            windows.SYNCHRONIZE,
            windows_ext.FALSE,
            @intCast(process_id),
        );
        if (descendant_handle != null) break;
    }
    const child = descendant_handle orelse return error.WindowsJobObjectDescendantHandleUnavailable;
    defer _ = windows_ext.CloseHandle(child);

    cmd.closeWindowsJobObject();

    try @import("apprt/win32/sys.zig").waitForSingleObject(child, 5000);
    const exit = try cmd.wait(true);
    try testing.expect(exit == .Exited);
}

// Test validate an execveZ failure correctly terminates when error.ExecFailedInChild is correctly handled
//
// Incorrectly handling an error.ExecFailedInChild results in a second copy of the test process running.
// Duplicating the test process leads to weird behavior
// zig build test will hang
// test binary created via -Demit-test-exe will run 2 copies of the test suite
test "Command: posix fork handles execveZ failure" {
    if (builtin.target.os.tag == .windows) {
        return error.SkipZigTest;
    }
    var td = try TempDir.init();
    defer td.deinit();
    var stdout = try createTestStdout(testing.io, td.dir);
    defer stdout.close(testing.io);
    var stderr = try createTestStderr(testing.io, td.dir);
    defer stderr.close(testing.io);

    var cmd: Command = .{
        .path = "/not/a/binary",
        .args = &.{ "/not/a/binary", "" },
        .stdout = stdout,
        .stderr = stderr,
        .cwd = "/bin",
        .os_pre_exec = null,
        .rt_pre_exec = null,
        .rt_post_fork = null,
        .rt_pre_exec_info = undefined,
        .rt_post_fork_info = undefined,
    };

    try cmd.testingStart();
    try testing.expect(cmd.pid != null);
    const exit = try cmd.wait(true);
    try testing.expect(exit == .Exited);
    try testing.expect(exit.Exited == 1);
}

// If cmd.start fails with error.ExecFailedInChild it's the _child_ process that is running. If it does not
// terminate in response to that error both the parent and child will continue as if they _are_ the test suite
// process.
fn testingStart(self: *Command) !void {
    self.start(testing.allocator) catch |err| {
        if (err == error.ExecFailedInChild) {
            // I am a child process, I must not get confused and continue running the rest of the test suite.
            posix.system.exit(1);
        }
        return err;
    };
}
