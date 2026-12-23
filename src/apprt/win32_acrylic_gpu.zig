//! WGL/D3D11 shared texture transport for the XAML SwapChainPanel.
const std = @import("std");
const abi = @import("win32_acrylic_abi.zig");
pub const c = @import("win32-acrylic-c");
pub const Error = error{NativeFailure};
threadlocal var failure: i32 = @bitCast(@as(u32, 0x80004005));
pub fn check(hr: i32) Error!void {
    if (hr < 0) {
        failure = hr;
        return error.NativeFailure;
    }
}
pub fn result(err: anyerror) i32 {
    return if (err == error.OutOfMemory) @bitCast(@as(u32, 0x8007000e)) else failure;
}
pub fn failed(hr: u32) Error {
    failure = @bitCast(hr);
    return error.NativeFailure;
}
pub fn lastError() Error {
    const code = c.GetLastError();
    return failed(if (code == 0) 0x80004005 else 0x80070000 | (code & 0xffff));
}
pub fn release(value: anytype) void {
    const raw: ?*abi.Unknown = @ptrCast(@alignCast(value));
    if (raw) |p| _ = p.vtbl.Release(p);
}
pub fn query(comptime T: type, value: anytype) Error!*T {
    const raw: *abi.Unknown = @ptrCast(@alignCast(value));
    var out: ?*anyopaque = null;
    try check(raw.vtbl.QueryInterface(raw, &T.iid, &out));
    return @ptrCast(@alignCast(out orelse return failed(0x80004003)));
}
pub fn retain(value: anytype) void {
    const raw: *abi.Unknown = @ptrCast(@alignCast(value));
    _ = raw.vtbl.AddRef(raw);
}
pub fn load(comptime T: type, module: c.HMODULE, name: [:0]const u8) Error!T {
    return @ptrCast(@alignCast(c.GetProcAddress(module, name) orelse return failed(0x80004002)));
}
pub fn pin(module: c.HMODULE) Error!void {
    var pinned: c.HMODULE = null;
    if (c.GetModuleHandleExW(c.GET_MODULE_HANDLE_EX_FLAG_PIN | c.GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS, @ptrCast(@alignCast(module)), &pinned) == 0) return lastError();
}
const Handle = ?*anyopaque;
pub const GL = struct {
    proc: *const fn ([*:0]const u8) callconv(.winapi) ?*anyopaque,
    dc: *const fn () callconv(.winapi) Handle,
    context: *const fn () callconv(.winapi) Handle,
    current: *const fn (Handle, Handle) callconv(.winapi) i32,
    create: *const fn (Handle) callconv(.winapi) Handle,
    destroy: *const fn (Handle) callconv(.winapi) i32,
    integer: *const fn (u32, *i32) callconv(.winapi) void,
    enabled: *const fn (u32) callconv(.winapi) u8,
    disable: *const fn (u32) callconv(.winapi) void,
    enable: *const fn (u32) callconv(.winapi) void,
    read: *const fn (u32) callconv(.winapi) void,
    flush: *const fn () callconv(.winapi) void,
    get_error: *const fn () callconv(.winapi) u32,
};
pub var gl: ?GL = null;
pub fn ensureGL() Error!void {
    if (gl != null) return;
    const module = c.LoadLibraryExW(std.unicode.utf8ToUtf16LeStringLiteral("opengl32.dll"), null, c.LOAD_LIBRARY_SEARCH_SYSTEM32) orelse return lastError();
    defer _ = c.FreeLibrary(module);
    const api: GL = .{
        .proc = try load(@FieldType(GL, "proc"), module, "wglGetProcAddress"),
        .dc = try load(@FieldType(GL, "dc"), module, "wglGetCurrentDC"),
        .context = try load(@FieldType(GL, "context"), module, "wglGetCurrentContext"),
        .current = try load(@FieldType(GL, "current"), module, "wglMakeCurrent"),
        .create = try load(@FieldType(GL, "create"), module, "wglCreateContext"),
        .destroy = try load(@FieldType(GL, "destroy"), module, "wglDeleteContext"),
        .integer = try load(@FieldType(GL, "integer"), module, "glGetIntegerv"),
        .enabled = try load(@FieldType(GL, "enabled"), module, "glIsEnabled"),
        .disable = try load(@FieldType(GL, "disable"), module, "glDisable"),
        .enable = try load(@FieldType(GL, "enable"), module, "glEnable"),
        .read = try load(@FieldType(GL, "read"), module, "glReadBuffer"),
        .flush = try load(@FieldType(GL, "flush"), module, "glFlush"),
        .get_error = try load(@FieldType(GL, "get_error"), module, "glGetError"),
    };
    try pin(module);
    gl = api;
}
fn proc(comptime T: type, name: [:0]const u8) Error!T {
    const address = gl.?.proc(name) orelse return failed(0x80004001);
    const number = @intFromPtr(address);
    if (number <= 3 or number == std.math.maxInt(usize)) return failed(0x80004001);
    return @ptrCast(@alignCast(address));
}
const Interop = struct {
    open: *const fn (Handle) callconv(.winapi) Handle,
    register: *const fn (Handle, Handle, u32, u32, u32) callconv(.winapi) Handle,
    unregister: *const fn (Handle, Handle) callconv(.winapi) i32,
    lockObjects: *const fn (Handle, i32, *Handle) callconv(.winapi) i32,
    unlockObjects: *const fn (Handle, i32, *Handle) callconv(.winapi) i32,
    close: *const fn (Handle) callconv(.winapi) i32,
    genR: *const fn (i32, *u32) callconv(.winapi) void,
    genF: *const fn (i32, *u32) callconv(.winapi) void,
    deleteR: *const fn (i32, *const u32) callconv(.winapi) void,
    deleteF: *const fn (i32, *const u32) callconv(.winapi) void,
    bindF: *const fn (u32, u32) callconv(.winapi) void,
    attach: *const fn (u32, u32, u32, u32) callconv(.winapi) void,
    status: *const fn (u32) callconv(.winapi) u32,
    blit: *const fn (i32, i32, i32, i32, i32, i32, i32, i32, u32, u32) callconv(.winapi) void,
    fn init() Error!Interop {
        return .{
            .open = try proc(@FieldType(Interop, "open"), "wglDXOpenDeviceNV"),
            .register = try proc(@FieldType(Interop, "register"), "wglDXRegisterObjectNV"),
            .unregister = try proc(@FieldType(Interop, "unregister"), "wglDXUnregisterObjectNV"),
            .lockObjects = try proc(@FieldType(Interop, "lockObjects"), "wglDXLockObjectsNV"),
            .unlockObjects = try proc(@FieldType(Interop, "unlockObjects"), "wglDXUnlockObjectsNV"),
            .close = try proc(@FieldType(Interop, "close"), "wglDXCloseDeviceNV"),
            .genR = try proc(@FieldType(Interop, "genR"), "glGenRenderbuffers"),
            .genF = try proc(@FieldType(Interop, "genF"), "glGenFramebuffers"),
            .deleteR = try proc(@FieldType(Interop, "deleteR"), "glDeleteRenderbuffers"),
            .deleteF = try proc(@FieldType(Interop, "deleteF"), "glDeleteFramebuffers"),
            .bindF = try proc(@FieldType(Interop, "bindF"), "glBindFramebuffer"),
            .attach = try proc(@FieldType(Interop, "attach"), "glFramebufferRenderbuffer"),
            .status = try proc(@FieldType(Interop, "status"), "glCheckFramebufferStatus"),
            .blit = try proc(@FieldType(Interop, "blit"), "glBlitFramebuffer"),
        };
    }
};
const iid_device = std.os.windows.GUID.parse("{54ec77fa-1377-44e6-8c32-88fd5f44c84c}");
const iid_factory = std.os.windows.GUID.parse("{50c83a1c-e072-4c48-87b0-3630fa36a6d0}");
const iid_texture = std.os.windows.GUID.parse("{6f15aaf2-d208-4e89-9ab4-489535d34f9c}");
const iid_swapchain2 = std.os.windows.GUID.parse("{a8be2ac4-199f-4946-b331-79599fb98de7}");
pub const Frame = struct {
    device: ?*c.ID3D11Device = null,
    context: ?*c.ID3D11DeviceContext = null,
    swapchain: ?*c.IDXGISwapChain1 = null,
    shared: ?*c.ID3D11Texture2D = null,
    interop: Handle = null,
    object: Handle = null,
    renderbuffer: u32 = 0,
    framebuffer: u32 = 0,
    width: u32 = 0,
    height: u32 = 0,
    dpi: u32 = 0,
    api: Interop = undefined,

    // The caller must bind the context that owns these GL names first.
    pub fn reset(self: *Frame) Error!void {
        if (self.object != null) {
            if (self.api.unregister(self.interop, self.object) == 0) return lastError();
            self.object = null;
        }
        if (self.renderbuffer != 0) {
            self.api.deleteR(1, &self.renderbuffer);
            self.renderbuffer = 0;
        }
        if (self.framebuffer != 0) {
            self.api.deleteF(1, &self.framebuffer);
            self.framebuffer = 0;
        }
        if (self.interop != null) {
            if (self.api.close(self.interop) == 0) return lastError();
            self.interop = null;
        }
        self.releaseD3D();
    }
    pub fn releaseD3D(self: *Frame) void {
        release(self.shared);
        self.shared = null;
        release(self.swapchain);
        self.swapchain = null;
        release(self.context);
        self.context = null;
        release(self.device);
        self.device = null;
    }
    pub fn init(self: *Frame, panel: ?*anyopaque, width: u32, height: u32) Error!void {
        self.api = try Interop.init();
        const library = c.LoadLibraryExW(std.unicode.utf8ToUtf16LeStringLiteral("d3d11.dll"), null, c.LOAD_LIBRARY_SEARCH_SYSTEM32) orelse return lastError();
        defer _ = c.FreeLibrary(library);
        const create = try load(*const @TypeOf(c.D3D11CreateDevice), library, "D3D11CreateDevice");
        try pin(library);
        try check(create(null, c.D3D_DRIVER_TYPE_HARDWARE, null, c.D3D11_CREATE_DEVICE_BGRA_SUPPORT, null, 0, c.D3D11_SDK_VERSION, &self.device, null, &self.context));
        self.interop = self.api.open(self.device) orelse return lastError();
        const device = self.device.?;
        var dxgi: ?*c.IDXGIDevice = null;
        try check(device.lpVtbl.*.QueryInterface.?(device, @ptrCast(&iid_device), @ptrCast(&dxgi)));
        defer release(dxgi);
        var adapter: ?*c.IDXGIAdapter = null;
        try check(dxgi.?.lpVtbl.*.GetAdapter.?(dxgi, &adapter));
        defer release(adapter);
        var factory: ?*c.IDXGIFactory2 = null;
        try check(adapter.?.lpVtbl.*.GetParent.?(adapter, @ptrCast(&iid_factory), @ptrCast(&factory)));
        defer release(factory);
        var desc = std.mem.zeroes(c.DXGI_SWAP_CHAIN_DESC1);
        desc.Width = width;
        desc.Height = height;
        desc.Format = c.DXGI_FORMAT_R8G8B8A8_UNORM;
        desc.SampleDesc.Count = 1;
        desc.BufferUsage = c.DXGI_USAGE_RENDER_TARGET_OUTPUT;
        desc.BufferCount = 2;
        desc.SwapEffect = c.DXGI_SWAP_EFFECT_FLIP_SEQUENTIAL;
        desc.AlphaMode = c.DXGI_ALPHA_MODE_PREMULTIPLIED;
        try check(factory.?.lpVtbl.*.CreateSwapChainForComposition.?(factory, @ptrCast(device), &desc, null, &self.swapchain));
        try self.createTexture(width, height);
        self.api.genR(1, &self.renderbuffer);
        self.api.genF(1, &self.framebuffer);
        self.object = self.api.register(self.interop, self.shared, self.renderbuffer, 0x8d41, 1) orelse return lastError();
        if (panel) |p| {
            const native = try query(abi.SwapChainPanelNative, p);
            defer release(native);
            try check(native.vtbl.SetSwapChain(native, self.swapchain));
        }
        self.width = width;
        self.height = height;
    }
    fn createTexture(self: *Frame, width: u32, height: u32) Error!void {
        var texture = std.mem.zeroes(c.D3D11_TEXTURE2D_DESC);
        texture.Width = width;
        texture.Height = height;
        texture.MipLevels = 1;
        texture.ArraySize = 1;
        texture.Format = c.DXGI_FORMAT_R8G8B8A8_UNORM;
        texture.SampleDesc.Count = 1;
        texture.BindFlags = c.D3D11_BIND_RENDER_TARGET | c.D3D11_BIND_SHADER_RESOURCE;
        texture.MiscFlags = c.D3D11_RESOURCE_MISC_SHARED;
        const device = self.device.?;
        try check(device.lpVtbl.*.CreateTexture2D.?(device, &texture, null, &self.shared));
    }
    pub fn resize(self: *Frame, width: u32, height: u32) Error!void {
        if (self.width == width and self.height == height) return;
        if (self.object != null) {
            if (self.api.unregister(self.interop, self.object) == 0) return lastError();
            self.object = null;
        }
        release(self.shared);
        self.shared = null;
        const swap = self.swapchain.?;
        try check(swap.lpVtbl.*.ResizeBuffers.?(swap, 2, width, height, c.DXGI_FORMAT_UNKNOWN, 0));
        try self.createTexture(width, height);
        self.object = self.api.register(self.interop, self.shared, self.renderbuffer, 0x8d41, 1) orelse return lastError();
        self.width = width;
        self.height = height;
        self.dpi = 0;
    }
    pub fn scaleForDpi(self: *Frame, dpi: u32) Error!void {
        const value = if (dpi == 0) 96 else dpi;
        if (self.dpi == value) return;
        const scale = 96.0 / @as(f32, @floatFromInt(value));
        var matrix = c.DXGI_MATRIX_3X2_F{ ._11 = scale, ._12 = 0, ._21 = 0, ._22 = scale, ._31 = 0, ._32 = 0 };
        const swap = self.swapchain.?;
        var second: ?*c.IDXGISwapChain2 = null;
        try check(swap.lpVtbl.*.QueryInterface.?(swap, @ptrCast(&iid_swapchain2), @ptrCast(&second)));
        defer release(second);
        try check(second.?.lpVtbl.*.SetMatrixTransform.?(second, &matrix));
        self.dpi = value;
    }
    pub fn present(self: *Frame, vsync: bool) Error!i32 {
        const api = gl.?;
        var read: i32 = 0;
        var draw: i32 = 0;
        var read_buffer: i32 = 0;
        api.integer(0x8caa, &read);
        api.integer(0x8ca6, &draw);
        api.integer(0x0c02, &read_buffer);
        const scissor = api.enabled(0x0c11) != 0;
        const srgb = api.enabled(0x8db9) != 0;
        if (self.api.lockObjects(self.interop, 1, &self.object) == 0) return lastError();
        self.api.bindF(0x8ca9, self.framebuffer);
        self.api.attach(0x8ca9, 0x8ce0, 0x8d41, self.renderbuffer);
        var hr: i32 = if (self.api.status(0x8ca9) == 0x8cd5) 0 else @bitCast(@as(u32, 0x80004005));
        if (hr >= 0) {
            api.disable(0x0c11);
            api.disable(0x8db9);
            self.api.bindF(0x8ca8, 0);
            api.read(0x0405);
            const w: i32 = @intCast(self.width);
            const h: i32 = @intCast(self.height);
            self.api.blit(0, 0, w, h, 0, h, w, 0, 0x4000, 0x2600);
            api.flush();
            if (api.get_error() != 0) hr = @bitCast(@as(u32, 0x80004005));
        }
        self.api.bindF(0x8ca8, @bitCast(read));
        api.read(@bitCast(read_buffer));
        self.api.bindF(0x8ca9, @bitCast(draw));
        if (scissor) api.enable(0x0c11);
        if (srgb) api.enable(0x8db9);
        if (self.api.unlockObjects(self.interop, 1, &self.object) == 0) return lastError();
        try check(hr);
        const swap = self.swapchain.?;
        var buffer: ?*c.ID3D11Texture2D = null;
        try check(swap.lpVtbl.*.GetBuffer.?(swap, 0, @ptrCast(&iid_texture), @ptrCast(&buffer)));
        defer release(buffer);
        const context = self.context.?;
        const device = self.device.?;
        context.lpVtbl.*.CopyResource.?(context, @ptrCast(buffer), @ptrCast(self.shared));
        try check(device.lpVtbl.*.GetDeviceRemovedReason.?(device));
        const presented = swap.lpVtbl.*.Present.?(swap, @intFromBool(vsync), 0);
        try check(presented);
        return presented;
    }
};
