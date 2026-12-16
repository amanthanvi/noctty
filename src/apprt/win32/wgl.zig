//! Lazy, process-lifetime OpenGL entry points. Importing this module does not
//! load OpenGL. System32 is the default unless startup explicitly selects Mesa.
const std = @import("std");
const win32_sys = @import("sys.zig");
const windows = std.os.windows;
const types = @import("../win32_types.zig");

const Api = struct {
    wglCreateContext: *const fn (types.HDC) callconv(.winapi) types.HGLRC,
    wglDeleteContext: *const fn (types.HGLRC) callconv(.winapi) types.BOOL,
    wglGetCurrentContext: *const fn () callconv(.winapi) types.HGLRC,
    wglGetCurrentDC: *const fn () callconv(.winapi) types.HDC,
    wglGetProcAddress: *const fn ([*:0]const u8) callconv(.winapi) ?*const anyopaque,
    wglMakeCurrent: *const fn (types.HDC, types.HGLRC) callconv(.winapi) types.BOOL,
};

// GDI resolves these five calls by DLL basename. It can select an earlier
// system module even after a successful full-path Mesa load. Resolve every
// Mesa entry directly, retaining the usual GDI entry points for System32.
const PixelApi = struct {
    ChoosePixelFormat: *const @TypeOf(win32_sys.ChoosePixelFormat) = &win32_sys.ChoosePixelFormat,
    DescribePixelFormat: *const @TypeOf(win32_sys.DescribePixelFormat) = &win32_sys.DescribePixelFormat,
    GetPixelFormat: *const @TypeOf(win32_sys.GetPixelFormat) = &win32_sys.GetPixelFormat,
    SetPixelFormat: *const @TypeOf(win32_sys.SetPixelFormat) = &win32_sys.SetPixelFormat,
    SwapBuffers: *const @TypeOf(win32_sys.SwapBuffers) = &win32_sys.SwapBuffers,
};

const opengl_name = std.unicode.utf8ToUtf16LeStringLiteral("opengl32.dll");
const already_exists = 183; // ERROR_ALREADY_EXISTS
const system32 = 0x00000800; // LOAD_LIBRARY_SEARCH_SYSTEM32
const dll_load_dir = 0x00000100; // LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR

const NativeBackend = struct {
    extern "kernel32" fn GetModuleHandleExW(flags: u32, name: ?*const anyopaque, module: *?windows.HMODULE) callconv(.winapi) types.BOOL;

    fn openGLPresent(_: *@This()) bool {
        var module: ?windows.HMODULE = null;
        return GetModuleHandleExW(2, opengl_name, &module) != 0; // UNCHANGED_REFCOUNT
    }

    fn matchesBinding(self: *@This(), selected: types.HMODULE) bool {
        // GetModuleHandleW is ambiguous for duplicate basenames. Match
        // GDI's first-loaded basename binding while the absolute load is
        // held, with search restricted to System32 even on a lookup miss.
        const module = self.loadLibraryExW(opengl_name, null, system32) orelse return false;
        defer self.freeLibrary(module);
        return module == selected;
    }

    fn exePath(_: *@This(), buf: []u16) u32 {
        return win32_sys.GetModuleFileNameW(null, buf.ptr, @intCast(buf.len));
    }

    fn loadLibraryExW(_: *@This(), name: [*:0]const u16, reserved: ?windows.HANDLE, flags: u32) types.HMODULE {
        return win32_sys.LoadLibraryExW(name, reserved, flags);
    }

    fn freeLibrary(_: *@This(), module: types.HMODULE) void {
        _ = win32_sys.FreeLibrary(@ptrCast(module.?));
    }

    fn getProcAddress(_: *@This(), module: types.HMODULE, name: [*:0]const u8) ?*const anyopaque {
        return win32_sys.GetProcAddress(@ptrCast(module.?), name);
    }

    fn getLastError(_: *@This()) u32 {
        return @backingInt(std.os.windows.GetLastError());
    }

    fn setLastError(_: *@This(), err: u32) void {
        win32_sys.SetLastError(err);
    }
};

// The backend is instance-owned so tests can exercise the same initialization
// and dispatch paths without loading OpenGL or resetting shared global state.
fn Loader(comptime Backend: type) type {
    return struct {
        const Self = @This();

        backend: Backend = .{},
        use_mesa: bool = false,
        initialized: std.atomic.Value(bool) = .init(false),
        mutex: std.Io.Mutex = .init,
        module: types.HMODULE = null,
        api: ?Api = null,
        pixel_api: PixelApi = .{},
        load_error: std.atomic.Value(u32) = .init(0),

        fn loadMesa(self: *Self) types.HMODULE {
            // GetModuleFileNameW returns a fully qualified executable path.
            // Replace only its basename, with no conversions or PATH search.
            var buf: [windows.PATH_MAX_WIDE + 1]u16 = undefined;
            const len = self.backend.exePath(&buf);
            if (len == 0) return null;
            const suffix = std.unicode.utf8ToUtf16LeStringLiteral("mesa\\opengl32.dll");
            const at = if (len < buf.len)
                if (std.mem.lastIndexOfScalar(u16, buf[0..len], '\\')) |i| i + 1 else buf.len
            else
                buf.len;
            if (buf.len - at <= suffix.len) {
                self.backend.setLastError(206); // ERROR_FILENAME_EXCED_RANGE
                return null;
            }
            @memcpy(buf[at..][0 .. suffix.len + 1], suffix[0 .. suffix.len + 1]);
            // Mesa can itself call GDI during pixel-format setup. A full
            // path cannot override a previous basename binding there.
            // Refuse that case before entering either implementation.
            if (self.backend.openGLPresent()) {
                self.backend.setLastError(already_exists);
                return null;
            }
            const module = self.backend.loadLibraryExW(buf[0 .. at + suffix.len :0].ptr, null, dll_load_dir | system32) orelse return null;
            if (!self.backend.matchesBinding(module)) {
                self.backend.freeLibrary(module);
                self.backend.setLastError(already_exists);
                return null;
            }
            return module;
        }

        fn getApi(self: *Self) ?*const Api {
            if (self.initialized.load(.acquire)) return &self.api.?;
            // `std.Io.Mutex` takes an Io for its futex: the OS futex
            // whatever the `std.Io.Threaded` instance (`sync/state_mutex.zig`'s
            // `innerIo`), and the loader can run before the global state.
            const io = std.Io.Threaded.global_single_threaded.io();
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            if (self.initialized.load(.monotonic)) return &self.api.?;

            // Keep this reference for the process lifetime, as the original
            // static import did. Never retry Mesa failures on the system
            // driver: avoiding a driver hang may be the reason for opting in.
            const module = (if (self.use_mesa) self.loadMesa() else self.backend.loadLibraryExW(
                opengl_name,
                null,
                system32,
            )) orelse return self.loadFailed(self.backend.getLastError());
            const api = self.resolveTable(module, Api, "") orelse return self.missingExport(module);
            if (self.use_mesa) {
                self.pixel_api = self.resolveTable(module, PixelApi, "wgl") orelse return self.missingExport(module);
            }
            self.module = module;
            self.api = api;
            self.load_error.store(0, .monotonic);
            self.initialized.store(true, .release);
            return &self.api.?;
        }

        fn resolveTable(self: *Self, module: types.HMODULE, comptime T: type, comptime prefix: []const u8) ?T {
            var table: T = undefined;
            inline for (@typeInfo(T).@"struct".field_names) |name| {
                const ptr = self.backend.getProcAddress(module, prefix ++ name) orelse return null;
                @field(table, name) = @ptrCast(@alignCast(ptr));
            }
            return table;
        }

        fn missingExport(self: *Self, module: types.HMODULE) ?*const Api {
            const err = self.backend.getLastError();
            self.backend.freeLibrary(module);
            return self.loadFailed(err);
        }

        /// Record `err` for `lastLoadError` and leave it as the thread's last
        /// error for the caller of the wrapper that triggered the load.
        fn loadFailed(self: *Self, err: u32) ?*const Api {
            self.load_error.store(err, .monotonic);
            self.backend.setLastError(err);
            return null;
        }

        fn pixels(self: *Self) ?*const PixelApi {
            if (self.use_mesa and self.getApi() == null) return null;
            return &self.pixel_api;
        }

        fn lastLoadError(self: *Self) u32 {
            // An error inspection alone must not cause a DLL load.
            return self.load_error.load(.monotonic);
        }

        fn createContext(self: *Self, hdc: types.HDC) types.HGLRC {
            const api = self.getApi() orelse return null;
            return api.wglCreateContext(hdc);
        }

        fn deleteContext(self: *Self, hglrc: types.HGLRC) types.BOOL {
            const api = self.getApi() orelse return 0;
            return api.wglDeleteContext(hglrc);
        }

        fn getCurrentContext(self: *Self) types.HGLRC {
            const api = self.getApi() orelse return null;
            return api.wglGetCurrentContext();
        }

        fn getCurrentDC(self: *Self) types.HDC {
            const api = self.getApi() orelse return null;
            return api.wglGetCurrentDC();
        }

        fn getProcAddress(self: *Self, name: [*:0]const u8) ?*const anyopaque {
            const api = self.getApi() orelse return null;
            return api.wglGetProcAddress(name);
        }

        fn makeCurrent(self: *Self, hdc: types.HDC, hglrc: types.HGLRC) types.BOOL {
            const api = self.getApi() orelse return 0;
            return api.wglMakeCurrent(hdc, hglrc);
        }

        fn coreProcAddress(self: *Self, name: [*:0]const u8) ?*const anyopaque {
            _ = self.getApi() orelse return null;
            return self.backend.getProcAddress(self.module, name);
        }
    };
}

var loader: Loader(NativeBackend) = .{};

/// Called only by App.init before starting any renderer. Do not consult
/// per-surface config or change the process-wide choice on reload.
pub fn configureAtStartup(use_mesa: bool) void {
    loader.use_mesa = use_mesa;
}

pub fn usingMesa() bool {
    return loader.use_mesa;
}

pub fn mesaLoadError() ?u32 {
    if (!usingMesa()) return null;
    const code = loader.lastLoadError();
    return if (code != 0) code else null;
}

const Descriptor = win32_sys.PIXELFORMATDESCRIPTOR;

pub fn choosePixelFormat(dc: types.HDC, desc: *const Descriptor) i32 {
    return (loader.pixels() orelse return 0).ChoosePixelFormat(dc, desc);
}

pub fn describePixelFormat(dc: types.HDC, index: i32, size: u32, desc: *Descriptor) i32 {
    return (loader.pixels() orelse return 0).DescribePixelFormat(dc, index, size, desc);
}

pub fn getPixelFormat(dc: types.HDC) i32 {
    return (loader.pixels() orelse return 0).GetPixelFormat(dc);
}

pub fn setPixelFormat(dc: types.HDC, index: i32, desc: *const Descriptor) types.BOOL {
    return (loader.pixels() orelse return 0).SetPixelFormat(dc, index, desc);
}

pub fn swapBuffers(dc: types.HDC) types.BOOL {
    return (loader.pixels() orelse return 0).SwapBuffers(dc);
}

/// Pin the selected OpenGL module before GDI can load it by name.
pub fn ensureLoaded() bool {
    return loader.getApi() != null;
}

pub fn wglCreateContext(hdc: types.HDC) callconv(.winapi) types.HGLRC {
    return loader.createContext(hdc);
}

pub fn wglDeleteContext(hglrc: types.HGLRC) callconv(.winapi) types.BOOL {
    return loader.deleteContext(hglrc);
}

pub fn wglGetCurrentContext() callconv(.winapi) types.HGLRC {
    return loader.getCurrentContext();
}

pub fn wglGetCurrentDC() callconv(.winapi) types.HDC {
    return loader.getCurrentDC();
}

pub fn wglGetProcAddress(name: [*:0]const u8) callconv(.winapi) ?*const anyopaque {
    return loader.getProcAddress(name);
}

pub fn wglMakeCurrent(hdc: types.HDC, hglrc: types.HGLRC) callconv(.winapi) types.BOOL {
    return loader.makeCurrent(hdc, hglrc);
}

/// Resolve OpenGL 1.1 exports from the same module as WGL.
pub fn coreProcAddress(name: [*:0]const u8) ?*const anyopaque {
    return loader.coreProcAddress(name);
}

/// Zero before first use or after successful loading; never triggers loading.
pub fn lastLoadError() windows.Win32Error {
    return @fromBackingInt(@intCast(loader.lastLoadError()));
}

// Tests use fresh loader instances; none touches the process OpenGL loader.
const FakeBackend = struct {
    loads: usize = 0,
    resolutions: usize = 0,
    flags: u32 = 0,
    filename_ok: bool = false,
    mesa_filename_ok: bool = false,
    path_calls: usize = 0,
    path_error: bool = false,
    truncated: bool = false,
    resident: bool = false,
    preloaded: bool = false,
    conflicting_load: bool = false,
    reserved_ok: bool = false,
    module_ok: bool = true,
    missing_dll: bool = false,
    missing_export: ?[]const u8 = null,
    last_error: u32 = 0,
    slow_load: bool = false,
    frees: usize = 0,

    const module: *anyopaque = @ptrFromInt(0x1000);
    const context: *anyopaque = @ptrFromInt(0x2000);
    const dc: *anyopaque = @ptrFromInt(0x3000);

    fn openGLPresent(self: *@This()) bool {
        return self.preloaded or self.resident;
    }

    fn matchesBinding(self: *@This(), selected: types.HMODULE) bool {
        return self.resident and !self.conflicting_load and selected == module;
    }

    fn exePath(self: *@This(), buf: []u16) u32 {
        self.path_calls += 1;
        if (self.path_error) {
            self.last_error = 5;
            return 0;
        }
        if (self.truncated) return @intCast(buf.len);
        const path = std.unicode.utf8ToUtf16LeStringLiteral("C:\\Program Files\\夜\\noctty.exe");
        @memcpy(buf[0..path.len], path);
        return path.len;
    }

    fn loadLibraryExW(self: *@This(), name: [*:0]const u16, reserved: ?windows.HANDLE, flags: u32) types.HMODULE {
        self.loads += 1;
        if (self.slow_load) std.Io.sleep(std.testing.io, .fromMilliseconds(20), .awake) catch {};
        self.flags = flags;
        self.filename_ok = std.mem.eql(u16, std.mem.span(name), std.unicode.utf8ToUtf16LeStringLiteral("opengl32.dll"));
        self.mesa_filename_ok = std.mem.eql(u16, std.mem.span(name), std.unicode.utf8ToUtf16LeStringLiteral("C:\\Program Files\\夜\\mesa\\opengl32.dll"));
        self.reserved_ok = reserved == null;
        if (self.missing_dll) {
            self.last_error = 126; // ERROR_MOD_NOT_FOUND
            return null;
        }
        self.resident = true;
        return module;
    }

    fn getProcAddress(self: *@This(), handle: types.HMODULE, name: [*:0]const u8) ?*const anyopaque {
        self.resolutions += 1;
        self.module_ok = self.module_ok and handle == module;
        if (self.missing_export) |missing| {
            if (std.mem.eql(u8, std.mem.span(name), missing)) {
                self.last_error = 127; // ERROR_PROC_NOT_FOUND
                return null;
            }
        }
        inline for (@typeInfo(Api).@"struct".field_names) |field_name| {
            if (std.mem.eql(u8, std.mem.span(name), field_name))
                return @ptrCast(&@field(@This(), field_name));
        }
        inline for (@typeInfo(PixelApi).@"struct".field_names) |field_name| {
            if (std.mem.eql(u8, std.mem.span(name), "wgl" ++ field_name))
                return @ptrCast(&@field(@This(), "wgl" ++ field_name));
        }
        if (std.mem.eql(u8, std.mem.span(name), "glGetString")) return @ptrCast(&coreProc);
        self.last_error = 127;
        return null;
    }

    fn getLastError(self: *@This()) u32 {
        return self.last_error;
    }

    fn freeLibrary(self: *@This(), handle: types.HMODULE) void {
        self.module_ok = self.module_ok and handle == module;
        self.frees += 1;
        self.resident = false;
        self.last_error = 0; // prove the resolver error survives cleanup
    }

    fn setLastError(self: *@This(), err: u32) void {
        self.last_error = err;
    }

    // Deliberately non-default results prove the resolved exports are called
    // with their original arguments. No global fixture state is needed.
    fn wglCreateContext(hdc: types.HDC) callconv(.winapi) types.HGLRC {
        return if (hdc == dc) context else null;
    }

    fn wglDeleteContext(hglrc: types.HGLRC) callconv(.winapi) types.BOOL {
        return if (hglrc == context) 7 else 0;
    }

    fn wglGetCurrentContext() callconv(.winapi) types.HGLRC {
        return context;
    }

    fn wglGetCurrentDC() callconv(.winapi) types.HDC {
        return dc;
    }

    fn wglGetProcAddress(name: [*:0]const u8) callconv(.winapi) ?*const anyopaque {
        return if (std.mem.eql(u8, std.mem.span(name), "extension")) @ptrCast(&coreProc) else null;
    }

    fn wglMakeCurrent(hdc: types.HDC, hglrc: types.HGLRC) callconv(.winapi) types.BOOL {
        return if (hdc == dc and hglrc == context) 9 else 0;
    }

    fn wglChoosePixelFormat(_: types.HDC, _: *const Descriptor) callconv(.winapi) i32 {
        return 12;
    }
    fn wglDescribePixelFormat(_: types.HDC, _: i32, _: u32, _: *Descriptor) callconv(.winapi) i32 {
        return 13;
    }
    fn wglGetPixelFormat(_: types.HDC) callconv(.winapi) i32 {
        return 14;
    }
    fn wglSetPixelFormat(_: types.HDC, _: i32, _: *const Descriptor) callconv(.winapi) types.BOOL {
        return 15;
    }
    fn wglSwapBuffers(_: types.HDC) callconv(.winapi) types.BOOL {
        return 16;
    }
    fn coreProc() callconv(.winapi) void {}
};

test "WGL loader stays dormant until first WGL use and caches all six System32 exports" {
    var fixture: Loader(FakeBackend) = .{};
    try std.testing.expectEqual(@as(usize, 0), fixture.backend.loads);
    try std.testing.expectEqual(@as(u32, 0), fixture.lastLoadError());
    try std.testing.expectEqual(@as(usize, 0), fixture.backend.loads);

    try std.testing.expectEqual(FakeBackend.context, fixture.createContext(FakeBackend.dc).?);
    try std.testing.expectEqual(@as(usize, 1), fixture.backend.loads);
    try std.testing.expectEqual(@as(usize, 6), fixture.backend.resolutions);
    try std.testing.expectEqual(@as(u32, 0x800), fixture.backend.flags);
    try std.testing.expect(fixture.backend.filename_ok);
    try std.testing.expectEqual(0, fixture.backend.path_calls);
    try std.testing.expect(fixture.backend.reserved_ok);
    try std.testing.expectEqual(@as(types.BOOL, 7), fixture.deleteContext(FakeBackend.context));
    try std.testing.expectEqual(FakeBackend.context, fixture.getCurrentContext().?);
    try std.testing.expectEqual(FakeBackend.dc, fixture.getCurrentDC().?);
    try std.testing.expectEqual(@as(?*const anyopaque, @ptrCast(&FakeBackend.coreProc)), fixture.getProcAddress("extension"));
    try std.testing.expectEqual(@as(types.BOOL, 9), fixture.makeCurrent(FakeBackend.dc, FakeBackend.context));
    try std.testing.expectEqual(@as(usize, 1), fixture.backend.loads);
    try std.testing.expectEqual(@as(usize, 6), fixture.backend.resolutions);
    try std.testing.expect(fixture.backend.module_ok);
}

test "WGL Mesa uses only the fixed exe-relative DLL and its directory plus System32 for imports" {
    var fixture: Loader(FakeBackend) = .{ .use_mesa = true, .backend = .{ .missing_dll = true } };
    try std.testing.expectEqual(0, fixture.backend.path_calls);
    try expectUnavailable(&fixture, 126);
    try std.testing.expectEqual(7, fixture.backend.loads);
    try std.testing.expectEqual(7, fixture.backend.path_calls);
    try std.testing.expect(fixture.backend.mesa_filename_ok and fixture.backend.reserved_ok);
    try std.testing.expectEqual(0x900, fixture.backend.flags);
    fixture.backend.missing_dll = false;
    try std.testing.expect(fixture.coreProcAddress("glGetString") != null);
    try std.testing.expectEqual(FakeBackend.context, fixture.getCurrentContext().?);
    try std.testing.expectEqual(8, fixture.backend.loads);
    try std.testing.expect(fixture.backend.module_ok and fixture.backend.mesa_filename_ok);
}

test "WGL Mesa rejects an earlier or conflicting OpenGL module before any dispatch" {
    var fixture: Loader(FakeBackend) = .{ .use_mesa = true, .backend = .{ .preloaded = true } };
    try expectUnavailable(&fixture, already_exists);
    try std.testing.expect(fixture.pixels() == null);
    try std.testing.expectEqual(0, fixture.backend.loads);
    try std.testing.expectEqual(0, fixture.backend.resolutions);
    fixture.backend = .{ .conflicting_load = true };
    try std.testing.expect(fixture.pixels() == null);
    try std.testing.expectEqual(already_exists, fixture.lastLoadError());
    try std.testing.expectEqual(1, fixture.backend.frees);
    try std.testing.expectEqual(0, fixture.backend.resolutions);
}

test "WGL Mesa dispatches every pixel operation without GDI and rejects partial tables" {
    inline for (@typeInfo(PixelApi).@"struct".field_names) |field| {
        var fixture: Loader(FakeBackend) = .{ .use_mesa = true, .backend = .{ .missing_export = "wgl" ++ field } };
        try std.testing.expect(fixture.pixels() == null);
        try std.testing.expectEqual(127, fixture.lastLoadError());
        try std.testing.expectEqual(1, fixture.backend.frees);
        try std.testing.expect(fixture.api == null);
        fixture.backend.missing_export = null;
        const api = fixture.pixels().?;
        var desc: Descriptor = undefined;
        try std.testing.expectEqual(12, api.ChoosePixelFormat(FakeBackend.dc, &desc));
        try std.testing.expectEqual(13, api.DescribePixelFormat(FakeBackend.dc, 1, @sizeOf(Descriptor), &desc));
        try std.testing.expectEqual(14, api.GetPixelFormat(FakeBackend.dc));
        try std.testing.expectEqual(15, api.SetPixelFormat(FakeBackend.dc, 1, &desc));
        try std.testing.expectEqual(16, api.SwapBuffers(FakeBackend.dc));
    }
}

test "WGL Mesa never searches by name on failed or truncated exe path" {
    var fixture: Loader(FakeBackend) = .{ .use_mesa = true, .backend = .{ .path_error = true } };
    try expectUnavailable(&fixture, 5);
    fixture.backend = .{ .truncated = true };
    try expectUnavailable(&fixture, 206);
    try std.testing.expectEqual(0, fixture.backend.loads);
}

test "WGL core lookup shares the System32 module and can be first use" {
    var fixture: Loader(FakeBackend) = .{};
    try std.testing.expectEqual(@as(?*const anyopaque, @ptrCast(&FakeBackend.coreProc)), fixture.coreProcAddress("glGetString"));
    try std.testing.expectEqual(FakeBackend.context, fixture.getCurrentContext().?);
    try std.testing.expectEqual(@as(usize, 1), fixture.backend.loads);
    try std.testing.expectEqual(@as(usize, 7), fixture.backend.resolutions);
    try std.testing.expect(fixture.backend.module_ok);
    try std.testing.expect(fixture.coreProcAddress("missingCoreProc") == null);
    try std.testing.expectEqual(@as(u32, 127), fixture.backend.last_error);
    try std.testing.expectEqual(@as(u32, 0), fixture.lastLoadError());
}

fn expectUnavailable(fixture: *Loader(FakeBackend), expected_error: u32) !void {
    // A partial API must never dispatch any export: the fake exports above
    // would return non-null/nonzero values for every one of these arguments.
    fixture.backend.last_error = 0;
    try std.testing.expect(fixture.createContext(FakeBackend.dc) == null);
    try std.testing.expectEqual(expected_error, fixture.backend.last_error);
    fixture.backend.last_error = 0;
    try std.testing.expectEqual(@as(types.BOOL, 0), fixture.deleteContext(FakeBackend.context));
    try std.testing.expectEqual(expected_error, fixture.backend.last_error);
    fixture.backend.last_error = 0;
    try std.testing.expect(fixture.getCurrentContext() == null);
    try std.testing.expectEqual(expected_error, fixture.backend.last_error);
    fixture.backend.last_error = 0;
    try std.testing.expect(fixture.getCurrentDC() == null);
    try std.testing.expectEqual(expected_error, fixture.backend.last_error);
    fixture.backend.last_error = 0;
    try std.testing.expect(fixture.getProcAddress("extension") == null);
    try std.testing.expectEqual(expected_error, fixture.backend.last_error);
    fixture.backend.last_error = 0;
    try std.testing.expectEqual(@as(types.BOOL, 0), fixture.makeCurrent(FakeBackend.dc, FakeBackend.context));
    try std.testing.expectEqual(expected_error, fixture.backend.last_error);
    fixture.backend.last_error = 0;
    try std.testing.expect(fixture.coreProcAddress("glGetString") == null);
    try std.testing.expectEqual(expected_error, fixture.backend.last_error);
    try std.testing.expectEqual(expected_error, fixture.lastLoadError());
}

test "WGL missing DLL retries and every wrapper restores the load error" {
    var fixture: Loader(FakeBackend) = .{ .backend = .{ .missing_dll = true } };
    try expectUnavailable(&fixture, 126);
    try std.testing.expectEqual(@as(usize, 7), fixture.backend.loads);
    try std.testing.expectEqual(@as(usize, 0), fixture.backend.resolutions);
    fixture.backend.missing_dll = false;
    try std.testing.expectEqual(FakeBackend.context, fixture.getCurrentContext().?);
    try std.testing.expectEqual(@as(usize, 8), fixture.backend.loads);
    try std.testing.expectEqual(@as(u32, 0), fixture.lastLoadError());
}

test "WGL missing export never publishes a partial API and retries after recovery" {
    inline for (@typeInfo(Api).@"struct".field_names, 0..) |field_name, index| {
        var fixture: Loader(FakeBackend) = .{ .backend = .{ .missing_export = field_name } };
        try expectUnavailable(&fixture, 127);
        try std.testing.expectEqual(@as(usize, 7), fixture.backend.loads);
        try std.testing.expectEqual(7 * (index + 1), fixture.backend.resolutions);
        try std.testing.expectEqual(@as(usize, 7), fixture.backend.frees);
        fixture.backend.missing_export = null;
        try std.testing.expectEqual(FakeBackend.context, fixture.getCurrentContext().?);
        try std.testing.expectEqual(@as(usize, 8), fixture.backend.loads);
        try std.testing.expectEqual(7 * (index + 1) + 6, fixture.backend.resolutions);
        try std.testing.expectEqual(@as(u32, 0), fixture.lastLoadError());
    }
}

test "WGL concurrent first use initializes and publishes exactly once" {
    var fixture: Loader(FakeBackend) = .{ .backend = .{ .slow_load = true } };
    const Worker = struct {
        fn run(state: *Loader(FakeBackend), start: *std.atomic.Value(bool), result: *bool) void {
            while (!start.load(.acquire)) std.Thread.yield() catch {};
            result.* = state.getCurrentContext() == FakeBackend.context;
        }
    };
    var start: std.atomic.Value(bool) = .init(false);
    var results: [8]bool = @splat(false);
    var threads: [8]std.Thread = undefined;
    var spawned: usize = 0;
    defer {
        start.store(true, .release);
        for (threads[0..spawned]) |thread| thread.join();
    }
    for (&threads, &results) |*thread, *result| {
        thread.* = try std.Thread.spawn(.{}, Worker.run, .{ &fixture, &start, result });
        spawned += 1;
    }
    start.store(true, .release);
    // Join before inspecting the fake backend, which is only written while
    // the loader initialization mutex is held.
    for (threads[0..spawned]) |thread| thread.join();
    spawned = 0;
    for (results) |result| try std.testing.expect(result);
    try std.testing.expectEqual(@as(usize, 1), fixture.backend.loads);
    try std.testing.expectEqual(@as(usize, 6), fixture.backend.resolutions);
}
