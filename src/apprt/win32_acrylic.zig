//! Windows Terminal's Backdrop Acrylic material and GPU frames in one XAML scene.
const std = @import("std");
const thread_role = @import("../sync/thread_role.zig");
const abi = @import("win32_acrylic_abi.zig");
const gpu = @import("win32_acrylic_gpu.zig");
const c = gpu.c;
const HWND = std.os.windows.HWND;
const HDC = ?*anyopaque;
const alloc = std.heap.c_allocator;
const Error = gpu.Error || error{ OutOfMemory, InvalidUtf8 };
const check = gpu.check;
const release = gpu.release;
const query = gpu.query;
const wide = std.unicode.utf8ToUtf16LeStringLiteral;
const pending = 0x087a0007;
pub const reentrant = 2;
const subclass_id = 0x4e414352;
const host_property = wide("noctty.microsoft.acrylic");
const pane_property = wide("noctty.microsoft.acrylic.pane");
const solid_property = wide("noctty.acrylic.solid");
const namespace = " xmlns='http://schemas.microsoft.com/winfx/2006/xaml/presentation' xmlns:x='http://schemas.microsoft.com/winfx/2006/xaml'";

const Runtime = struct {
    initialize: *const fn (u32) callconv(.winapi) i32,
    uninitialize: *const fn () callconv(.winapi) void,
    string: *const fn ([*]const u16, u32, *?*anyopaque) callconv(.winapi) i32,
    delete_string: *const fn (?*anyopaque) callconv(.winapi) i32,
    factory: *const fn (?*anyopaque, *const abi.GUID, *?*anyopaque) callconv(.winapi) i32,
    fn load() gpu.Error!Runtime {
        const module = c.LoadLibraryExW(wide("combase.dll"), null, c.LOAD_LIBRARY_SEARCH_SYSTEM32) orelse return gpu.lastError();
        defer _ = c.FreeLibrary(module);
        const api: Runtime = .{
            .initialize = try gpu.load(@FieldType(Runtime, "initialize"), module, "RoInitialize"),
            .uninitialize = try gpu.load(@FieldType(Runtime, "uninitialize"), module, "RoUninitialize"),
            .string = try gpu.load(@FieldType(Runtime, "string"), module, "WindowsCreateString"),
            .delete_string = try gpu.load(@FieldType(Runtime, "delete_string"), module, "WindowsDeleteString"),
            .factory = try gpu.load(@FieldType(Runtime, "factory"), module, "RoGetActivationFactory"),
        };
        try gpu.pin(module);
        return api;
    }
};
var runtime: ?Runtime = null;
var manager: ?*anyopaque = null;
var transparent_background: ?*const fn (bool) callconv(.c) i32 = null;
var revision: u64 = 0;
var configure_message: u32 = 0;
var presenting = false;

fn hstring(text: []const u16) gpu.Error!?*anyopaque {
    var value: ?*anyopaque = null;
    try check(runtime.?.string(text.ptr, @intCast(text.len), &value));
    return value;
}
fn factory(comptime T: type, comptime name: []const u8) gpu.Error!*T {
    const text = try hstring(wide(name));
    defer _ = runtime.?.delete_string(text);
    var value: ?*anyopaque = null;
    try check(runtime.?.factory(text, &T.iid, &value));
    return @ptrCast(@alignCast(value orelse return gpu.failed(0x80004003)));
}
fn xamlSource() gpu.Error!*anyopaque {
    const maker = try factory(abi.IDesktopWindowXamlSourceFactory, "Windows.UI.Xaml.Hosting.DesktopWindowXamlSource");
    defer release(maker);
    var inner: ?*anyopaque = null;
    defer release(inner);
    var value: ?*anyopaque = null;
    try check(maker.vtbl.CreateInstance(maker, null, &inner, &value));
    return value orelse return gpu.failed(0x80004003);
}
fn close(value: ?*anyopaque) void {
    const closable = query(abi.Closable, value orelse return) catch return;
    defer release(closable);
    _ = closable.vtbl.Close(closable);
}
fn ensureXaml() Error!void {
    if (manager != null) return;
    var path: [32768]u16 = undefined;
    const length = c.GetModuleFileNameW(null, &path, path.len);
    if (length == 0 or length >= path.len) return gpu.failed(0x80070057);
    const slash = std.mem.lastIndexOfScalar(u16, path[0..length], '\\') orelse return gpu.failed(0x80070057);
    const helper = wide("TerminalThemeHelpers.dll");
    if (slash + 1 + helper.len + 1 > path.len) return gpu.failed(0x80070057);
    @memcpy(path[slash + 1 ..][0 .. helper.len + 1], helper[0 .. helper.len + 1]);
    const module = c.LoadLibraryExW(@ptrCast(&path), null, c.LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | c.LOAD_LIBRARY_SEARCH_SYSTEM32) orelse return gpu.lastError();
    defer _ = c.FreeLibrary(module);
    const transparent = try gpu.load(@TypeOf(transparent_background.?), module, "TerminalTrySetTransparentBackground");
    if (runtime == null) runtime = try Runtime.load();
    try check(runtime.?.initialize(0));
    errdefer runtime.?.uninitialize();
    const statics = try factory(abi.IWindowsXamlManagerStatics, "Windows.UI.Xaml.Hosting.WindowsXamlManager");
    defer release(statics);
    var next: ?*anyopaque = null;
    try check(statics.vtbl.InitializeForCurrentThread(statics, &next));
    errdefer {
        close(next);
        release(next);
    }
    try gpu.pin(module);
    manager = next;
    transparent_background = transparent;
}
fn loadXaml(markup: []const u8) Error!*anyopaque {
    const utf16 = try std.unicode.utf8ToUtf16LeAlloc(alloc, markup);
    defer alloc.free(utf16);
    const text = try hstring(utf16);
    defer _ = runtime.?.delete_string(text);
    const reader = try factory(abi.IXamlReaderStatics, "Windows.UI.Xaml.Markup.XamlReader");
    defer release(reader);
    var value: ?*anyopaque = null;
    try check(reader.vtbl.Load(reader, text, &value));
    return value orelse return gpu.failed(0x80004003);
}
fn children(value: *anyopaque) gpu.Error!*abi.Children {
    const panel = try query(abi.IPanel, value);
    defer release(panel);
    var list: ?*anyopaque = null;
    try check(panel.vtbl.get_Children(panel, &list));
    return @ptrCast(@alignCast(list orelse return gpu.failed(0x80004003)));
}
fn dimensions(value: *anyopaque, width: f64, height: f64) gpu.Error!void {
    const element = try query(abi.IFrameworkElement, value);
    defer release(element);
    try check(element.vtbl.put_Width(element, width));
    try check(element.vtbl.put_Height(element, height));
}
fn bitmap(width: i32, height: i32) gpu.Error!*anyopaque {
    const maker = try factory(abi.IWriteableBitmapFactory, "Windows.UI.Xaml.Media.Imaging.WriteableBitmap");
    defer release(maker);
    var out: ?*anyopaque = null;
    try check(maker.vtbl.CreateInstanceWithDimensions(maker, width, height, &out));
    return out orelse return gpu.failed(0x80004003);
}
fn setImage(image: *anyopaque, source: *anyopaque) gpu.Error!void {
    const target = try query(abi.IImage, image);
    defer release(target);
    // WriteableBitmap implements IImageSource on a different interface pointer.
    const image_source = try query(ImageSource, source);
    defer release(image_source);
    try check(target.vtbl.put_Source(target, image_source));
}
const ImageSource = extern struct {
    vtbl: *const abi.UnknownVtbl,
    pub const iid = abi.GUID.parse("{737ef309-ea41-4d96-a71c-98e98efcab07}");
};
const Brush = extern struct {
    vtbl: *const abi.UnknownVtbl,
    pub const iid = abi.GUID.parse("{8806a321-1e06-422c-a1cc-01696559e021}");
};
pub const Material = struct {
    enabled: bool = false,
    dark: bool = true,
    color: u32 = 0,
    tint: f32 = 0,
    luminosity: f32 = 0,
};
const Host = struct {
    material: Material = .{},
    revision: u64 = 0,
    chrome: ?*Chrome = null,
    failure: i32 = 0,
    queued: bool = false,
    reported: bool = false,
    retry_delay: u32 = 250,
    recovering: bool = false,
    configuring: bool = false,
};
fn getHost(hwnd: ?HWND) ?*Host {
    return @ptrCast(@alignCast(c.GetPropW(hwnd, host_property)));
}
fn rootOf(hwnd: HWND) ?HWND {
    return @ptrCast(c.GetAncestor(hwnd, c.GA_ROOT));
}
fn queueConfiguration(hwnd: HWND, host: *Host) gpu.Error!void {
    if (host.queued) return;
    if (configure_message == 0) {
        configure_message = c.RegisterWindowMessageW(wide("noctty.acrylic.configure"));
        if (configure_message == 0) return gpu.lastError();
    }
    if (c.PostMessageW(hwnd, configure_message, 0, 0) == 0) return gpu.lastError();
    host.queued = true;
}
fn recoverLater(hwnd: HWND, host: *Host, hr: i32) void {
    host.failure = hr;
    host.recovering = c.SetTimer(hwnd, subclass_id, host.retry_delay, null) != 0;
    if (!host.recovering) host.reported = false;
    host.retry_delay = if (host.retry_delay < 1000) host.retry_delay * 2 else 2000;
}
fn classIs(hwnd: c.HWND, comptime name: []const u8, prefix: bool) bool {
    var buffer: [128]u16 = undefined;
    const len = c.GetClassNameW(hwnd, &buffer, buffer.len);
    if (len <= 0) return false;
    const text = wide(name);
    return if (prefix) std.mem.startsWith(u16, buffer[0..@intCast(len)], text) else std.mem.eql(u16, buffer[0..@intCast(len)], text);
}
fn layerControl(hwnd: c.HWND) bool {
    if (classIs(hwnd, "noctty.win32", false) or classIs(hwnd, "Windows.UI.", true)) return false;
    const style = c.GetWindowLongPtrW(hwnd, c.GWL_EXSTYLE);
    if ((style & c.WS_EX_LAYERED) != 0) return true;
    if (c.SetPropW(hwnd, solid_property, @ptrFromInt(1)) == 0) return false;
    _ = c.SetWindowLongPtrW(hwnd, c.GWL_EXSTYLE, style | c.WS_EX_LAYERED);
    if (c.SetLayeredWindowAttributes(hwnd, 0, 255, c.LWA_ALPHA) != 0) return true;
    _ = c.RemovePropW(hwnd, solid_property);
    _ = c.SetWindowLongPtrW(hwnd, c.GWL_EXSTYLE, style);
    return false;
}
fn layerControls(hwnd: c.HWND, _: isize) callconv(.winapi) c.BOOL {
    _ = layerControl(hwnd);
    return 1;
}
fn restoreControls(hwnd: c.HWND, _: isize) callconv(.winapi) c.BOOL {
    if (c.RemovePropW(hwnd, solid_property) == null) return 1;
    var alpha: u8 = 0;
    var key: u32 = 0;
    var flags: u32 = 0;
    if (c.GetLayeredWindowAttributes(hwnd, &key, &alpha, &flags) != 0 and flags == c.LWA_ALPHA and alpha == 255)
        _ = c.SetWindowLongPtrW(hwnd, c.GWL_EXSTYLE, c.GetWindowLongPtrW(hwnd, c.GWL_EXSTYLE) & ~@as(isize, c.WS_EX_LAYERED));
    return 1;
}
fn sourceProc(hwnd: c.HWND, msg: u32, wp: usize, lp: isize, _: usize, _: usize) callconv(.winapi) isize {
    thread_role.assertWindowProc();
    if (msg == c.WM_NCHITTEST) return c.HTTRANSPARENT;
    if (msg == c.WM_NCDESTROY) _ = c.RemoveWindowSubclass(hwnd, sourceProc, subclass_id);
    return c.DefSubclassProc(hwnd, msg, wp, lp);
}
const Chrome = struct {
    refs: usize = 1,
    host: HWND,
    window: c.HWND = null,
    dc: HDC = null,
    dib: c.HBITMAP = null,
    bits: ?[*]u8 = null,
    previous: c.HGDIOBJ = null,
    width: i32 = 0,
    height: i32 = 0,
    active: bool = false,
    buffered: bool = false,
    uploading: bool = false,
    upload_pending: bool = false,
    failure: i32 = 0,
    source: ?*anyopaque = null,
    canvas: ?*anyopaque = null,
    image: ?*anyopaque = null,
    raster: ?*anyopaque = null,
    fn retain(self: *Chrome) *Chrome {
        self.refs += 1;
        return self;
    }
    fn drop(self: *Chrome) void {
        self.refs -= 1;
        if (self.refs != 0) return;
        self.active = false;
        close(self.source);
        release(self.raster);
        release(self.image);
        release(self.canvas);
        release(self.source);
        if (self.dc != null) {
            _ = c.SelectObject(self.dc, self.previous);
            _ = c.DeleteObject(self.dib);
            _ = c.DeleteDC(self.dc);
        }
        if (c.IsWindow(self.host) != 0) {
            _ = c.EnumChildWindows(self.host, @ptrCast(&restoreControls), 0);
            _ = c.RedrawWindow(self.host, null, null, c.RDW_INVALIDATE | c.RDW_ALLCHILDREN);
        }
        if (self.buffered) _ = c.BufferedPaintUnInit();
        alloc.destroy(self);
    }
    fn place(self: *Chrome) Error!void {
        if (self.window == null or self.canvas == null) return;
        const dpi = c.GetDpiForWindow(self.host);
        const scale = 96.0 / @as(f64, @floatFromInt(if (dpi == 0) 96 else dpi));
        try dimensions(self.canvas.?, @as(f64, @floatFromInt(self.width)) * scale, @as(f64, @floatFromInt(self.height)) * scale);
        try dimensions(self.image.?, @as(f64, @floatFromInt(self.width)) * scale, @as(f64, @floatFromInt(self.height)) * scale);
        if (c.SetWindowPos(self.window, c.HWND_BOTTOM, 0, 0, self.width, self.height, c.SWP_NOACTIVATE | c.SWP_SHOWWINDOW) == 0) return gpu.lastError();
    }
    fn size(self: *Chrome) Error!void {
        var r: c.RECT = undefined;
        if (c.GetClientRect(self.host, &r) == 0) return gpu.lastError();
        if (r.right <= 0 or r.bottom <= 0) {
            if (self.dc != null) return;
            r.right = 1;
            r.bottom = 1;
        }
        if (self.dc != null and self.width == r.right and self.height == r.bottom) {
            try self.place();
            return;
        }
        const next = c.CreateCompatibleDC(null) orelse return gpu.lastError();
        var transferred = false;
        errdefer if (!transferred) {
            _ = c.DeleteDC(next);
        };
        var info = std.mem.zeroes(c.BITMAPINFO);
        info.bmiHeader.biSize = @sizeOf(c.BITMAPINFOHEADER);
        info.bmiHeader.biWidth = r.right;
        info.bmiHeader.biHeight = -r.bottom;
        info.bmiHeader.biPlanes = 1;
        info.bmiHeader.biBitCount = 32;
        var pixels: ?*anyopaque = null;
        const dib = c.CreateDIBSection(next, &info, c.DIB_RGB_COLORS, &pixels, null, 0) orelse return gpu.lastError();
        errdefer if (!transferred) {
            _ = c.DeleteObject(dib);
        };
        const selected = c.SelectObject(next, dib);
        if (selected == null or @intFromPtr(selected) == std.math.maxInt(usize)) return gpu.failed(0x80004005);
        const data: [*]u8 = @ptrCast(pixels.?);
        @memset(data[0 .. @as(usize, @intCast(r.right)) * @as(usize, @intCast(r.bottom)) * 4], 0);
        if (self.dc != null) {
            _ = c.SelectObject(self.dc, self.previous);
            _ = c.DeleteObject(self.dib);
            _ = c.DeleteDC(self.dc);
        }
        self.dc = next;
        self.dib = dib;
        self.bits = data;
        self.previous = selected;
        self.width = r.right;
        self.height = r.bottom;
        transferred = true;
        // Ownership of the new DIB has transferred before a reentrant WinRT call.
        if (self.image) |image| {
            const raster = try bitmap(self.width, self.height);
            const old = self.raster;
            self.raster = raster;
            release(old);
            try setImage(image, raster);
        }
        try self.place();
        _ = c.InvalidateRect(self.host, null, 0);
    }
    const Mask = struct { host: HWND, pixels: [*]u8, width: i32, height: i32 };
    fn maskPane(hwnd: c.HWND, data: isize) callconv(.winapi) c.BOOL {
        if (!classIs(hwnd, "noctty.win32", false) or c.IsWindowVisible(hwnd) == 0) return 1;
        const mask: *Mask = @ptrFromInt(@as(usize, @bitCast(data)));
        var r: c.RECT = undefined;
        if (c.GetWindowRect(hwnd, &r) == 0) return 1;
        _ = c.MapWindowPoints(null, mask.host, @ptrCast(&r), 2);
        r.left = @max(0, r.left);
        r.top = @max(0, r.top);
        r.right = @min(mask.width, r.right);
        r.bottom = @min(mask.height, r.bottom);
        if (r.right <= r.left or r.bottom <= r.top) return 1;
        var y = r.top;
        while (y < r.bottom) : (y += 1) {
            const start = (@as(usize, @intCast(y)) * @as(usize, @intCast(mask.width)) + @as(usize, @intCast(r.left))) * 4;
            @memset(mask.pixels[start .. start + @as(usize, @intCast(r.right - r.left)) * 4], 0);
        }
        return 1;
    }
    fn enable(self: *Chrome) Error!void {
        if (!composesHost(self.host)) return gpu.failed(0x800705bb);
        const previous_focus = c.GetFocus();
        try ensureXaml();
        try check(c.BufferedPaintInit());
        self.buffered = true;
        try self.size();
        self.source = try xamlSource();
        const native = try query(abi.XamlSourceNative, self.source.?);
        defer release(native);
        try check(native.vtbl.AttachToWindow(native, self.host));
        try check(native.vtbl.get_WindowHandle(native, &self.window));
        if (c.SetWindowSubclass(self.window, sourceProc, subclass_id, 0) == 0) return gpu.lastError();
        self.canvas = try loadXaml("<Canvas" ++ namespace ++ " IsHitTestVisible='False' AutomationProperties.AccessibilityView='Raw'><Image x:Name='Chrome' Stretch='Fill' Canvas.ZIndex='1' AutomationProperties.AccessibilityView='Raw'/></Canvas>");
        const element = try query(abi.IFrameworkElement, self.canvas.?);
        defer release(element);
        const name = try hstring(wide("Chrome"));
        defer _ = runtime.?.delete_string(name);
        try check(element.vtbl.FindName(element, name, &self.image));
        self.raster = try bitmap(self.width, self.height);
        try setImage(self.image.?, self.raster.?);
        const source = try query(abi.IDesktopWindowXamlSource, self.source.?);
        defer release(source);
        const content = try query(abi.IUIElement, self.canvas.?);
        defer release(content);
        try check(source.vtbl.put_Content(source, content));
        try check(transparent_background.?(true));
        self.active = true;
        _ = c.EnumChildWindows(self.host, @ptrCast(&layerControls), 0);
        try self.place();
        _ = c.InvalidateRect(self.host, null, 0);
        const focus = c.GetFocus();
        if (previous_focus != null and c.IsWindow(previous_focus) != 0 and c.IsChild(self.host, focus) != 0 and classIs(focus, "Windows.UI.", true)) _ = c.SetFocus(previous_focus);
    }
    fn present(self: *Chrome) Error!void {
        const raster = self.raster orelse return;
        if (self.uploading) {
            self.upload_pending = true;
            return;
        }
        self.uploading = true;
        defer {
            self.uploading = false;
            if (self.upload_pending) {
                self.upload_pending = false;
                if (getHost(self.host)) |host| if (host.chrome == self) {
                    queueConfiguration(self.host, host) catch {};
                };
            }
        }
        _ = c.GdiFlush();
        gpu.retain(raster);
        defer release(raster);
        const width = self.width;
        const height = self.height;
        const target = try query(abi.IWriteableBitmap, raster);
        defer release(target);
        var buffer: ?*anyopaque = null;
        try check(target.vtbl.get_PixelBuffer(target, &buffer));
        defer release(buffer);
        const bytes = try query(abi.BufferByteAccess, buffer.?);
        defer release(bytes);
        var destination: ?[*]u8 = null;
        try check(bytes.vtbl.Buffer(bytes, &destination));
        const capacity = try query(abi.Buffer, buffer.?);
        defer release(capacity);
        var length: u32 = 0;
        try check(capacity.vtbl.get_Capacity(capacity, &length));
        // Every WinRT call above can reenter size() and replace the DIB.
        if (raster != self.raster or width != self.width or height != self.height) {
            self.upload_pending = true;
            return;
        }
        const count = @as(usize, @intCast(width)) * @as(usize, @intCast(height)) * 4;
        if (length < count) return gpu.failed(0x8000000b);
        @memcpy(destination.?[0..count], self.bits.?[0..count]);
        var mask = Mask{ .host = self.host, .pixels = destination.?, .width = width, .height = height };
        _ = c.EnumChildWindows(self.host, @ptrCast(&maskPane), @bitCast(@intFromPtr(&mask)));
        try check(target.vtbl.Invalidate(target));
        try self.place();
    }
};
const Pane = struct {
    refs: usize = 1,
    window: HWND,
    dc: HDC,
    gl: ?*anyopaque,
    revision: u64 = 0,
    placed: c.RECT = std.mem.zeroes(c.RECT),
    placed_valid: bool = false,
    placed_shown: bool = false,
    present_status: i32 = pending,
    hide_queued: bool = false,
    placed_dpi: u32 = 0,
    closing: bool = false,
    canvas: ?*anyopaque = null,
    root: ?*anyopaque = null,
    panel: ?*anyopaque = null,
    frame: gpu.Frame = .{},
    fn retain(self: *Pane) *Pane {
        self.refs += 1;
        return self;
    }
    fn drop(self: *Pane) void {
        self.refs -= 1;
        if (self.refs != 0) return;
        if (!self.closing) _ = self.close();
        self.frame.releaseD3D();
        release(self.panel);
        release(self.root);
        release(self.canvas);
        alloc.destroy(self);
    }
    fn makeCurrent(self: *Pane) gpu.Error!void {
        const api = gpu.gl.?;
        if (api.context() != self.gl or api.dc() != self.dc) if (api.current(self.dc, self.gl) == 0) return gpu.lastError();
    }
    fn close(self: *Pane) i32 {
        if (self.closing) return 0;
        self.closing = true;
        const old_dc = if (gpu.gl) |api| api.dc() else null;
        const old_gl = if (gpu.gl) |api| api.context() else null;
        const already_current = old_gl == self.gl and old_dc == self.dc;
        const current = if (gpu.gl) |api| already_current or api.current(self.dc, self.gl) != 0 else false;
        var hr: i32 = 0;
        if (gpu.gl != null) {
            if (current) self.frame.reset() catch |err| {
                hr = gpu.result(err);
            } else {
                hr = gpu.result(gpu.lastError());
            }
        }
        self.detach() catch |err| {
            if (hr == 0) hr = gpu.result(err);
        };
        if (gpu.gl != null and !already_current) if (gpu.gl.?.current(old_dc, old_gl) == 0) {
            if (hr == 0) hr = gpu.result(gpu.lastError());
        };
        return hr;
    }
    fn detach(self: *Pane) Error!void {
        if (self.panel) |panel| {
            const native = try query(abi.SwapChainPanelNative, panel);
            defer release(native);
            try check(native.vtbl.SetSwapChain(native, null));
        }
        if (self.canvas != null and self.root != null) {
            const list = try children(self.canvas.?);
            defer release(list);
            const element = try query(abi.IUIElement, self.root.?);
            defer release(element);
            var index: u32 = 0;
            var found = false;
            try check(list.vtbl.IndexOf(list, element, &index, &found));
            if (found) try check(list.vtbl.RemoveAt(list, index));
        }
    }
    fn layout(self: *Pane) Error!void {
        if (self.closing) return gpu.failed(0x80004004);
        const root = self.root orelse return;
        if (self.canvas != canvasOf(rootOf(self.window))) {
            // SetParent runs inside giveTab. WinRT must wait until both tab lists are stable.
            if (!self.hide_queued and configure_message != 0) {
                if (c.PostMessageW(self.window, configure_message, 0, 0) == 0) return gpu.lastError();
                self.hide_queued = true;
            }
            return;
        }
        var r: c.RECT = undefined;
        if (c.GetClientRect(self.window, &r) == 0) return;
        var p = c.POINT{ .x = 0, .y = 0 };
        _ = c.MapWindowPoints(self.window, c.GetParent(self.window), &p, 1);
        const shown = c.IsWindowVisible(self.window) != 0;
        const next = c.RECT{ .left = p.x, .top = p.y, .right = p.x + r.right, .bottom = p.y + r.bottom };
        const dpi = c.GetDpiForWindow(self.window);
        if (self.placed_valid and std.meta.eql(self.placed, next) and shown == self.placed_shown and dpi == self.placed_dpi) return;
        const scale = 96.0 / @as(f64, @floatFromInt(if (dpi == 0) 96 else dpi));
        const statics = try factory(abi.ICanvasStatics, "Windows.UI.Xaml.Controls.Canvas");
        defer release(statics);
        const element = try query(abi.IUIElement, root);
        defer release(element);
        try check(statics.vtbl.SetLeft(statics, element, @as(f64, @floatFromInt(p.x)) * scale));
        try check(statics.vtbl.SetTop(statics, element, @as(f64, @floatFromInt(p.y)) * scale));
        try dimensions(root, @as(f64, @floatFromInt(r.right)) * scale, @as(f64, @floatFromInt(r.bottom)) * scale);
        try check(element.vtbl.put_Visibility(element, if (shown) 0 else 1));
        self.placed = next;
        self.placed_valid = true;
        self.placed_shown = shown;
        self.placed_dpi = dpi;
        if (getHost(rootOf(self.window))) |host| if (host.chrome) |value| {
            const chrome = value.retain();
            defer chrome.drop();
            try chrome.present();
        };
    }
    fn initialize(self: *Pane, host: Host, width: u32, height: u32) Error!void {
        self.canvas = host.chrome.?.canvas;
        gpu.retain(self.canvas.?);
        self.root = try loadXaml("<Grid" ++ namespace ++ " IsHitTestVisible='False' AutomationProperties.AccessibilityView='Raw'><SwapChainPanel AutomationProperties.AccessibilityView='Raw'/></Grid>");
        const contents = try children(self.root.?);
        defer release(contents);
        try check(contents.vtbl.GetAt(contents, 0, &self.panel));
        const list = try children(self.canvas.?);
        defer release(list);
        const element = try query(abi.IUIElement, self.root.?);
        defer release(element);
        try check(list.vtbl.Append(list, element));
        try self.update(host);
        try self.layout();
        if (self.closing) return gpu.failed(0x80004004);
        try self.makeCurrent();
        try self.frame.init(self.panel, width, height);
    }
    fn update(self: *Pane, host: Host) Error!void {
        if (self.root == null or self.revision == host.revision) return;
        var storage: [512]u8 = undefined;
        // Values come from validated numeric config fields, never user markup.
        const m = host.material;
        const rgb = @byteSwap(@as(u24, @truncate(m.color)));
        const markup = if (m.enabled) std.fmt.bufPrint(&storage, "<AcrylicBrush" ++ namespace ++
            " BackgroundSource='Backdrop' TintColor='#{0x:0>6}' FallbackColor='#{0x:0>6}' TintOpacity='{1d}' TintLuminosityOpacity='{2d}'/>", .{ rgb, m.tint, m.luminosity }) catch return gpu.failed(0x80070057) else "<SolidColorBrush" ++ namespace ++ " Color='Transparent'/>";
        const material = try loadXaml(markup);
        defer release(material);
        const brush = try query(Brush, material);
        defer release(brush);
        const panel = try query(abi.IPanel, self.root.?);
        defer release(panel);
        try check(panel.vtbl.put_Background(panel, brush));
        const element = try query(abi.IFrameworkElement2, self.root.?);
        defer release(element);
        try check(element.vtbl.put_RequestedTheme(element, if (m.dark) 2 else 1));
        self.revision = host.revision;
    }
};
fn canvasOf(root: ?HWND) ?*anyopaque {
    const host = getHost(root) orelse return null;
    const chrome = host.chrome orelse return null;
    return chrome.canvas;
}
fn getPane(hwnd: HWND) ?*Pane {
    return @ptrCast(@alignCast(c.GetPropW(hwnd, pane_property)));
}
fn paneProc(raw: c.HWND, msg: u32, wp: usize, lp: isize, _: usize, _: usize) callconv(.winapi) isize {
    thread_role.assertWindowProc();
    const hwnd: HWND = @ptrCast(raw.?);
    if (configure_message != 0 and msg == configure_message) {
        const pane = (getPane(hwnd) orelse return 0).retain();
        defer pane.drop();
        pane.hide_queued = false;
        if (pane.canvas != canvasOf(rootOf(hwnd))) {
            const element = query(abi.IUIElement, pane.root orelse return 0) catch return 0;
            defer release(element);
            pane.placed_valid = false;
            _ = element.vtbl.put_Visibility(element, 1);
        }
        return 0;
    }
    if (msg == c.WM_NCDESTROY) {
        _ = releasePane(hwnd);
    } else if (msg == c.WM_WINDOWPOSCHANGED or msg == c.WM_SHOWWINDOW) {
        const response = c.DefSubclassProc(hwnd, msg, wp, lp);
        if (getPane(hwnd)) |value| {
            const pane = value.retain();
            defer pane.drop();
            pane.layout() catch |err| {
                const root = rootOf(hwnd) orelse return response;
                if (getHost(root)) |host| recoverLater(root, host, gpu.result(err));
            };
        }
        return response;
    }
    return c.DefSubclassProc(hwnd, msg, wp, lp);
}
pub fn releasePane(hwnd: HWND) i32 {
    const pane: *Pane = @ptrCast(@alignCast(c.RemovePropW(hwnd, pane_property) orelse return 0));
    defer pane.drop();
    _ = c.RemoveWindowSubclass(hwnd, paneProc, subclass_id);
    return pane.close();
}
fn releaseChild(hwnd: c.HWND, _: isize) callconv(.winapi) c.BOOL {
    _ = releasePane(@ptrCast(hwnd.?));
    return 1;
}
fn clearComposition(hwnd: HWND) void {
    _ = c.EnumChildWindows(hwnd, @ptrCast(&releaseChild), 0);
    if (getHost(hwnd)) |host| {
        const chrome = host.chrome;
        host.chrome = null;
        if (chrome) |value| value.drop();
    }
}
fn configureHost(hwnd: HWND) void {
    var host = getHost(hwnd) orelse return;
    host.queued = false;
    if (host.failure < 0 or host.configuring) return;
    host.configuring = true;
    const identity = host;
    defer if (getHost(hwnd)) |current| {
        if (current == identity) {
            current.configuring = false;
            if (current.chrome == null and current.failure >= 0) queueConfiguration(hwnd, current) catch {};
        }
    };
    if (host.recovering) {
        _ = c.EnumChildWindows(hwnd, @ptrCast(&releaseChild), 0);
        host = getHost(hwnd) orelse return;
        if (host.chrome) |chrome| if (chrome.failure < 0) {
            host.chrome = null;
            chrome.drop();
            host = getHost(hwnd) orelse return;
        };
        host.recovering = false;
    }
    if (host.chrome == null) configureChrome(hwnd, host.revision) catch |err| {
        const hr = gpu.result(err);
        clearComposition(hwnd);
        if (getHost(hwnd)) |current| recoverLater(hwnd, current, hr);
    };
    _ = c.RedrawWindow(hwnd, null, null, c.RDW_INVALIDATE | c.RDW_ALLCHILDREN);
}
fn configureChrome(hwnd: HWND, expected: u64) Error!void {
    try ensureXaml();
    var host = getHost(hwnd) orelse return;
    if (host.revision != expected) {
        try queueConfiguration(hwnd, host);
        return;
    }
    const chrome = try alloc.create(Chrome);
    chrome.* = .{ .host = hwnd };
    var transferred = false;
    defer if (!transferred) chrome.drop();
    try chrome.enable();
    host = getHost(hwnd) orelse return;
    if (host.revision != expected) {
        try queueConfiguration(hwnd, host);
        return;
    }
    host.chrome = chrome;
    transferred = true;
}
fn hostProc(raw: c.HWND, msg: u32, wp: usize, lp: isize, _: usize, _: usize) callconv(.winapi) isize {
    thread_role.assertWindowProc();
    const hwnd: HWND = @ptrCast(raw.?);
    if (configure_message != 0 and msg == configure_message) {
        configureHost(hwnd);
        return 0;
    }
    if (msg == c.WM_TIMER and wp == subclass_id) {
        if (getHost(hwnd)) |host| if (host.failure < 0) {
            // A periodic timer still owns the retry if the message queue is full.
            queueConfiguration(hwnd, host) catch return 0;
            host.failure = 0;
        };
        _ = c.KillTimer(hwnd, subclass_id);
        return 0;
    }
    if (msg == c.WM_NCDESTROY) {
        _ = c.KillTimer(hwnd, subclass_id);
        const host: ?*Host = @ptrCast(@alignCast(c.RemovePropW(hwnd, host_property)));
        _ = c.EnumChildWindows(hwnd, @ptrCast(&releaseChild), 0);
        if (host) |value| {
            if (value.chrome) |chrome| chrome.drop();
            alloc.destroy(value);
        }
        _ = c.RemoveWindowSubclass(hwnd, hostProc, subclass_id);
    }
    return c.DefSubclassProc(hwnd, msg, wp, lp);
}
fn installHost(hwnd: HWND) Error!*Host {
    const value = try alloc.create(Host);
    errdefer alloc.destroy(value);
    value.* = .{};
    if (c.SetPropW(hwnd, host_property, value) == 0) return gpu.lastError();
    errdefer _ = c.RemovePropW(hwnd, host_property);
    if (c.SetWindowSubclass(hwnd, hostProc, subclass_id, 0) == 0) return gpu.lastError();
    return value;
}
pub fn apply(hwnd: HWND, material: Material) i32 {
    if (!composesHost(hwnd)) return @bitCast(@as(u32, 0x800705bb));
    var host = getHost(hwnd) orelse installHost(hwnd) catch |err| return gpu.result(err);
    _ = c.KillTimer(hwnd, subclass_id);
    host.recovering = host.recovering or host.failure < 0;
    host.material = material;
    revision +%= 1;
    host.revision = revision;
    host.failure = 0;
    host.reported = false;
    host.retry_delay = 250;
    queueConfiguration(hwnd, host) catch |err| {
        const hr = gpu.result(err);
        recoverLater(hwnd, host, hr);
        return hr;
    };
    return 0;
}
pub fn composesHost(hwnd: HWND) bool {
    return (c.GetWindowLongPtrW(rootOf(hwnd), c.GWL_EXSTYLE) & c.WS_EX_NOREDIRECTIONBITMAP) != 0;
}
pub fn preserveChild(child: HWND) bool {
    const host = getHost(rootOf(child)) orelse return false;
    const chrome = host.chrome orelse return false;
    return chrome.active and layerControl(child);
}
pub const DirtyRegion = struct {
    storage: []u32,
    rects: []const c.RECT,

    pub fn capture(hwnd: HWND) ?DirtyRegion {
        const region = c.CreateRectRgn(0, 0, 0, 0) orelse return null;
        defer _ = c.DeleteObject(region);
        if (c.GetUpdateRgn(hwnd, region, 0) != c.COMPLEXREGION) return null;
        const size = c.GetRegionData(region, 0, null);
        if (size < @sizeOf(c.RGNDATA)) return null;
        const storage = alloc.alloc(u32, std.math.divCeil(usize, size, 4) catch return null) catch return null;
        const data: *c.RGNDATA = @ptrCast(storage.ptr);
        if (c.GetRegionData(region, size, data) != size) {
            alloc.free(storage);
            return null;
        }
        const rects: [*]const c.RECT = @ptrCast(@alignCast(&data.Buffer));
        return .{ .storage = storage, .rects = rects[0..data.rdh.nCount] };
    }

    pub fn deinit(self: DirtyRegion) void {
        alloc.free(self.storage);
    }
};

pub fn beginChrome(hwnd: HWND, fallback: HDC) HDC {
    const host = getHost(hwnd) orelse return fallback;
    const chrome = (host.chrome orelse return fallback).retain();
    defer chrome.drop();
    if (!chrome.active) return fallback;
    chrome.size() catch |err| {
        chrome.failure = gpu.result(err);
        if (getHost(hwnd)) |current| if (current == host and current.chrome == chrome and !current.recovering) recoverLater(hwnd, current, chrome.failure);
        return fallback;
    };
    const current = getHost(hwnd) orelse return fallback;
    return if (current == host and current.chrome == chrome) chrome.dc else fallback;
}
pub fn endChrome(hwnd: HWND) i32 {
    const host = getHost(hwnd) orelse return 0;
    const chrome = (host.chrome orelse return 0).retain();
    defer chrome.drop();
    if (!chrome.active) return 0;
    if (chrome.failure < 0) {
        if (!host.recovering) recoverLater(hwnd, host, chrome.failure);
        return chrome.failure;
    }
    chrome.present() catch |err| {
        chrome.failure = gpu.result(err);
        if (getHost(hwnd)) |current| if (current.chrome == chrome) recoverLater(hwnd, current, chrome.failure);
        return chrome.failure;
    };
    return 0;
}
pub fn present(hwnd: HWND, vsync: bool) i32 {
    if (presenting) return if (composesHost(hwnd)) reentrant else 1;
    presenting = true;
    defer presenting = false;
    const root = rootOf(hwnd) orelse return pending;
    // Do not call WinRT from Host.giveTab: it can pump messages while
    // neither tab list owns the pane. Detach here, even for a WGL target.
    if (getPane(hwnd)) |pane| {
        if (pane.canvas != canvasOf(root)) {
            const hr = releasePane(hwnd);
            if (hr < 0) return hr;
            if (rootOf(hwnd) != root) return pending;
        }
    }
    const host = getHost(root) orelse return if (composesHost(hwnd)) @bitCast(@as(u32, 0x80004005)) else 1;
    if (host.failure < 0 and !host.reported) {
        host.reported = true;
        if (!host.recovering) recoverLater(root, host, host.failure);
        return host.failure;
    }
    if (host.failure < 0 or host.recovering) return pending;
    if (host.chrome == null) {
        queueConfiguration(root, host) catch |err| recoverLater(root, host, gpu.result(err));
        return pending;
    }
    const config = host.*;
    _ = config.chrome.?.retain();
    defer config.chrome.?.drop();
    return presentPane(hwnd, config, vsync) catch |err| {
        const hr = gpu.result(err);
        const current = getHost(root);
        const report = current == null or !current.?.reported;
        if (current) |value| {
            value.reported = true;
            recoverLater(root, value, hr);
        }
        return if (report) hr else pending;
    };
}
fn presentPane(hwnd: HWND, config: Host, vsync: bool) Error!i32 {
    var r: c.RECT = undefined;
    if (c.GetClientRect(hwnd, &r) == 0 or r.right <= 0 or r.bottom <= 0) return pending;
    const old_dc = if (gpu.gl) |api| api.dc() else null;
    const old_gl = if (gpu.gl) |api| api.context() else null;
    defer if (gpu.gl) |api| {
        if (old_gl != null and (api.context() != old_gl or api.dc() != old_dc)) _ = api.current(old_dc, old_gl);
    };
    try gpu.ensureGL();
    const pane = if (getPane(hwnd)) |value| value.retain() else blk: {
        const value = try alloc.create(Pane);
        value.* = .{ .window = hwnd, .dc = gpu.gl.?.dc(), .gl = gpu.gl.?.context() };
        errdefer value.drop();
        if (c.SetPropW(hwnd, pane_property, value) == 0) return gpu.lastError();
        _ = value.retain();
        errdefer if (getPane(hwnd) == value) {
            _ = releasePane(hwnd);
        };
        if (c.SetWindowSubclass(hwnd, paneProc, subclass_id, 0) == 0) return gpu.lastError();
        try value.initialize(config, @intCast(r.right), @intCast(r.bottom));
        break :blk value;
    };
    defer pane.drop();
    try pane.update(config);
    try pane.layout();
    var host = getHost(rootOf(hwnd)) orelse return pending;
    if (pane.closing or getPane(hwnd) != pane or host.revision != config.revision) return pending;
    try pane.makeCurrent();
    try pane.frame.resize(@intCast(r.right), @intCast(r.bottom));
    try pane.frame.scaleForDpi(c.GetDpiForWindow(hwnd));
    try pane.makeCurrent();
    try check(config.chrome.?.failure);
    const hr = try pane.frame.present(vsync);
    host = getHost(rootOf(hwnd)) orelse return pending;
    if (pane.closing or getPane(hwnd) != pane or host.chrome != config.chrome) return pending;
    if (pane.present_status != 0) pane.present_status = hr;
    if (hr == 0) {
        host.reported = false;
        host.retry_delay = 250;
    }
    return hr;
}
pub fn shutdown() void {
    if (manager == null) return;
    const value = manager;
    manager = null;
    close(value);
    release(value);
    runtime.?.uninitialize();
}
pub fn probe(hwnd: HWND, x: i32, y: i32, width: i32, height: i32, style: u32) i32 {
    return probeChecked(hwnd, x, y, width, height, style) catch |err| gpu.result(err);
}
fn probeChecked(hwnd: HWND, x: i32, y: i32, width: i32, height: i32, style: u32) Error!i32 {
    _ = try installHost(hwnd);
    try configureChrome(hwnd, 0);
    const scene = (getHost(hwnd) orelse return gpu.failed(0x80004004)).chrome orelse return gpu.failed(0x80004004);
    _ = scene.retain();
    defer scene.drop();
    const panel = try loadXaml("<SwapChainPanel" ++ namespace ++ "/>");
    defer release(panel);
    const element = try query(abi.IUIElement, panel);
    defer release(element);
    const list = try children(scene.canvas.?);
    defer release(list);
    try check(list.vtbl.Append(list, element));
    try probeAdapter(panel, x, y, width, height, style);
    const native = try query(abi.SwapChainPanelNative, panel);
    defer release(native);
    try check(native.vtbl.SetSwapChain(native, null));
    var index: u32 = 0;
    var found = false;
    try check(list.vtbl.IndexOf(list, element, &index, &found));
    if (found) try check(list.vtbl.RemoveAt(list, index));
    if (canvasOf(hwnd) != scene.canvas) return gpu.failed(0x80004004);
    return 0;
}

fn probeAdapter(panel: *anyopaque, x: i32, y: i32, width: i32, height: i32, style: u32) Error!void {
    try gpu.ensureGL();
    const api = gpu.gl.?;
    const old_dc = api.dc();
    const old_gl = api.context();
    var kind = std.mem.zeroes(c.WNDCLASSW);
    kind.style = c.CS_OWNDC;
    kind.lpfnWndProc = @ptrCast(&c.DefWindowProcW);
    kind.hInstance = c.GetModuleHandleW(null);
    kind.lpszClassName = wide("noctty.acrylic.probe");
    if (c.RegisterClassW(&kind) == 0 and c.GetLastError() != c.ERROR_CLASS_ALREADY_EXISTS) return gpu.lastError();
    const window = c.CreateWindowExW(c.WS_EX_TOOLWINDOW | c.WS_EX_NOACTIVATE, kind.lpszClassName, wide(""), style, x, y, width, height, null, null, kind.hInstance, null) orelse return gpu.lastError();
    defer _ = c.DestroyWindow(window);
    const dc = c.GetDC(window) orelse return gpu.lastError();
    defer _ = c.ReleaseDC(window, dc);
    var format = std.mem.zeroes(c.PIXELFORMATDESCRIPTOR);
    format.nSize = @sizeOf(c.PIXELFORMATDESCRIPTOR);
    format.nVersion = 1;
    format.dwFlags = c.PFD_DRAW_TO_WINDOW | c.PFD_SUPPORT_OPENGL | c.PFD_DOUBLEBUFFER;
    format.iPixelType = c.PFD_TYPE_RGBA;
    format.cColorBits = 32;
    format.cAlphaBits = 8;
    const pixel = c.ChoosePixelFormat(dc, &format);
    if (pixel == 0 or c.SetPixelFormat(dc, pixel, &format) == 0) return gpu.lastError();
    const context = api.create(dc) orelse return gpu.lastError();
    defer _ = api.destroy(context);
    try bindProbe(dc, context, old_dc, old_gl);
    var frame: gpu.Frame = .{};
    defer frame.releaseD3D();
    var hr: i32 = 0;
    // Match the renderer's OpenGL 4.3 floor, not just the interop extension.
    var major: i32 = 0;
    var minor: i32 = 0;
    api.integer(0x821b, &major); // GL_MAJOR_VERSION
    api.integer(0x821c, &minor); // GL_MINOR_VERSION
    if (major < 4 or (major == 4 and minor < 3)) {
        hr = @bitCast(@as(u32, 0x80004001));
    } else {
        frame.init(panel, 1, 1) catch |err| {
            hr = gpu.result(err);
        };
    }
    finishProbe(&frame, old_dc, old_gl) catch |err| {
        hr = gpu.result(err);
    };
    try check(hr);
}

test {
    _ = abi;
    std.testing.refAllDecls(@This());
}

fn bindProbe(dc: HDC, context: ?*anyopaque, old_dc: HDC, old_gl: ?*anyopaque) gpu.Error!void {
    const api = gpu.gl.?;
    if (api.current(dc, context) != 0) return;
    const err = gpu.lastError();
    _ = api.current(old_dc, old_gl);
    return err;
}

fn finishProbe(frame: *gpu.Frame, dc: HDC, context: ?*anyopaque) gpu.Error!void {
    var hr: i32 = 0;
    frame.reset() catch |err| {
        hr = gpu.result(err);
    };
    if (gpu.gl.?.current(dc, context) == 0) hr = gpu.result(gpu.lastError());
    try check(hr);
}

const NativeTest = struct {
    fn run(desktop: c.HDESK, outcome: *anyerror!void) void {
        const role_scope = thread_role.fixture(.ui);
        defer role_scope.exit();
        if (c.SetThreadDesktop(desktop) == 0) {
            outcome.* = error.PrivateDesktopUnavailable;
            return;
        }
        exercise() catch |err| {
            std.debug.print("Acrylic native failure: {s}, HRESULT=0x{x}\n", .{ @errorName(err), @as(u32, @bitCast(gpu.result(err))) });
            if (@errorReturnTrace()) |trace| std.debug.dumpErrorReturnTrace(trace);
            outcome.* = err;
        };
    }
    fn drain() void {
        var message: c.MSG = undefined;
        var count: usize = 0;
        while (count < 1000 and c.PeekMessageW(&message, null, 0, 0, c.PM_REMOVE) != 0) : (count += 1) {
            _ = c.TranslateMessage(&message);
            _ = c.DispatchMessageW(&message);
        }
    }
    fn exercise() !void {
        const clipboard = c.GetClipboardSequenceNumber();
        defer std.debug.print("native fixture clipboard sequence: {d} -> {d}\n", .{ clipboard, c.GetClipboardSequenceNumber() });
        var kind = std.mem.zeroes(c.WNDCLASSW);
        kind.lpfnWndProc = @ptrCast(&c.DefWindowProcW);
        kind.hInstance = c.GetModuleHandleW(null);
        kind.lpszClassName = wide("noctty.acrylic.test.host");
        if (c.RegisterClassW(&kind) == 0 and c.GetLastError() != c.ERROR_CLASS_ALREADY_EXISTS) return gpu.lastError();
        const raw = c.CreateWindowExW(c.WS_EX_NOREDIRECTIONBITMAP, kind.lpszClassName, wide(""), c.WS_OVERLAPPEDWINDOW, 0, 0, 640, 480, null, null, kind.hInstance, null) orelse return gpu.lastError();
        const hwnd: HWND = @ptrCast(raw);
        defer {
            _ = c.DestroyWindow(hwnd);
            shutdown();
        }
        try check(apply(hwnd, .{ .enabled = true, .color = 0x221b16, .tint = 0.3, .luminosity = 0.7 }));
        drain();
        var host = getHost(hwnd) orelse return error.HostMissing;
        try check(host.failure);
        const chrome = (host.chrome orelse return error.SceneMissing).retain();
        defer chrome.drop();
        try std.testing.expectEqual(@as(isize, c.HTTRANSPARENT), c.SendMessageW(chrome.window, c.WM_NCHITTEST, 0, 0));
        try std.testing.expect(chrome.canvas != null and chrome.image != null);
        _ = c.ShowWindow(hwnd, c.SW_SHOWNOACTIVATE);
        _ = c.ValidateRect(hwnd, null);
        _ = c.InvalidateRect(hwnd, &c.RECT{ .left = 1, .top = 1, .right = 10, .bottom = 10 }, 0);
        _ = c.InvalidateRect(hwnd, &c.RECT{ .left = 30, .top = 40, .right = 50, .bottom = 60 }, 0);
        const dirty = DirtyRegion.capture(hwnd) orelse return error.MissingUpdateRegion;
        defer dirty.deinit();
        try std.testing.expectEqual(@as(usize, 2), dirty.rects.len);
        try std.testing.expectEqual(@as(i32, 10), dirty.rects[0].bottom);
        try std.testing.expectEqual(@as(i32, 40), dirty.rects[1].top);
        const dc = beginChrome(hwnd, null);
        try std.testing.expect(dc != null and dc == chrome.dc);
        const pixel: *u32 = @ptrCast(@alignCast(chrome.bits.?));
        pixel.* = 0xff223344;
        try check(endChrome(hwnd));
        const raster = try query(abi.IWriteableBitmap, chrome.raster.?);
        defer release(raster);
        var buffer: ?*anyopaque = null;
        try check(raster.vtbl.get_PixelBuffer(raster, &buffer));
        defer release(buffer);
        const access = try query(abi.BufferByteAccess, buffer.?);
        defer release(access);
        var uploaded: ?[*]u8 = null;
        try check(access.vtbl.Buffer(access, &uploaded));
        try std.testing.expectEqual(@as(u32, 0xff223344), @as(*u32, @ptrCast(@alignCast(uploaded.?))).*);

        const root = try loadXaml("<Grid" ++ namespace ++ "/>");
        const pane = try alloc.create(Pane);
        pane.* = .{ .window = hwnd, .dc = null, .gl = null, .root = root };
        defer pane.drop();
        try pane.update(host.*);
        try material(pane, true, 0.3, 0.7);
        _ = c.SendMessageW(hwnd, c.WM_ACTIVATE, c.WA_INACTIVE, 0);
        try material(pane, true, 0.3, 0.7);
        try std.testing.expect(host.material.enabled);
        try check(apply(hwnd, .{ .dark = false, .color = 0x221b16 }));
        drain();
        host = getHost(hwnd).?;
        try pane.update(host.*);
        try material(pane, false, 0, 0);
        try check(apply(hwnd, .{ .enabled = true, .color = 0x221b16 }));
        drain();
        host = getHost(hwnd).?;
        try pane.update(host.*);
        try material(pane, true, 0, 0);

        try std.testing.expect(composesHost(hwnd));
        {
            presenting = true;
            defer presenting = false;
            try std.testing.expectEqual(@as(i32, reentrant), present(hwnd, false));
        }
        // Recovery must start even when no terminal frame is forthcoming.
        chrome.failure = @bitCast(@as(u32, 0x80004005));
        try std.testing.expect(endChrome(hwnd) < 0);
        try std.testing.expect(host.recovering and host.failure < 0);
        _ = c.SendMessageW(hwnd, c.WM_TIMER, subclass_id, 0);
        drain();
        host = getHost(hwnd).?;
        try check(host.failure);
        try std.testing.expect(host.chrome != null and host.chrome != chrome);
        std.debug.print("Acrylic: Backdrop/tint/luminosity, unfocused material, clear/re-enable, chrome upload, recovery and input ownership passed\n", .{});
    }
    const Double = extern struct {
        vtbl: *const VTable,
        pub const iid = abi.GUID.parse("{2f2d6c29-5473-5f3e-92e7-96572bb990e2}");
        const VTable = extern struct { base: [6]*const anyopaque, get_Value: *const fn (*anyopaque, *f64) callconv(.winapi) i32 };
    };
    fn material(pane: *Pane, enabled: bool, tint: f64, luminosity: f64) !void {
        const panel = try query(abi.IPanel, pane.root.?);
        defer release(panel);
        var background: ?*anyopaque = null;
        try check(panel.vtbl.get_Background(panel, &background));
        defer release(background);
        if (!enabled) {
            try std.testing.expectError(error.NativeFailure, query(abi.IAcrylicBrush, background.?));
            return;
        }
        const brush = try query(abi.IAcrylicBrush, background.?);
        defer release(brush);
        var source: i32 = -1;
        var actual: f64 = -1;
        try check(brush.vtbl.get_BackgroundSource(brush, &source));
        try std.testing.expectEqual(@as(i32, 1), source);
        try check(brush.vtbl.get_TintOpacity(brush, &actual));
        try std.testing.expectApproxEqAbs(tint, actual, 0.00001);
        const second = try query(abi.IAcrylicBrush2, background.?);
        defer release(second);
        var boxed: ?*anyopaque = null;
        try check(second.vtbl.get_TintLuminosityOpacity(second, &boxed));
        defer release(boxed);
        const number = try query(Double, boxed.?);
        defer release(number);
        try check(number.vtbl.get_Value(number, &actual));
        try std.testing.expectApproxEqAbs(luminosity, actual, 0.00001);
    }
};
test "Acrylic native scene on a private desktop" {
    if (!std.testing.environ.containsConstant("NOCTTY_ACRYLIC_NATIVE_TEST")) return error.SkipZigTest;
    var random: u64 = undefined;
    std.testing.io.random(std.mem.asBytes(&random));
    const name = try std.fmt.allocPrintSentinel(std.testing.allocator, "noctty-acrylic-{x}", .{random}, 0);
    defer std.testing.allocator.free(name);
    const name_w = try std.unicode.utf8ToUtf16LeAllocZ(std.testing.allocator, name);
    defer std.testing.allocator.free(name_w);
    const desktop = c.CreateDesktopW(name_w, null, null, 0, c.GENERIC_ALL, null) orelse return error.PrivateDesktopUnavailable;
    defer _ = c.CloseDesktop(desktop);
    var outcome: anyerror!void = {};
    const thread = try std.Thread.spawn(.{}, NativeTest.run, .{ desktop, &outcome });
    thread.join();
    try outcome;
}

test "Acrylic preflight propagates cleanup and context restoration failures" {
    const Mock = struct {
        fn failCurrent(_: HDC, _: ?*anyopaque) callconv(.winapi) i32 {
            c.SetLastError(c.ERROR_INVALID_HANDLE);
            return 0;
        }
        fn restore(_: HDC, _: ?*anyopaque) callconv(.winapi) i32 {
            return 1;
        }
        fn failUnregister(_: ?*anyopaque, _: ?*anyopaque) callconv(.winapi) i32 {
            c.SetLastError(c.ERROR_INVALID_HANDLE);
            return 0;
        }
    };
    const previous = gpu.gl;
    defer gpu.gl = previous;
    var fake: gpu.GL = undefined;
    fake.current = Mock.failCurrent;
    gpu.gl = fake;
    var frame: gpu.Frame = .{};
    try std.testing.expectError(error.NativeFailure, finishProbe(&frame, null, null));
    try std.testing.expectEqual(@as(i32, @bitCast(@as(u32, 0x80070006))), gpu.result(error.NativeFailure));
    fake.current = Mock.restore;
    gpu.gl = fake;
    frame.object = @ptrFromInt(3);
    frame.interop = @ptrFromInt(4);
    frame.api.unregister = Mock.failUnregister;
    try std.testing.expectError(error.NativeFailure, finishProbe(&frame, null, null));
    try std.testing.expect(frame.object != null);
}

const AppTest = struct {
    const Find = struct { pid: u32, window: c.HWND = null };
    fn findHost(hwnd: c.HWND, data: isize) callconv(.winapi) c.BOOL {
        const found: *Find = @ptrFromInt(@as(usize, @bitCast(data)));
        var pid: u32 = 0;
        _ = c.GetWindowThreadProcessId(hwnd, &pid);
        if (pid == found.pid and classIs(hwnd, "noctty.win32.host", false) and c.IsWindowVisible(hwnd) != 0) {
            found.window = hwnd;
            return 0;
        }
        return 1;
    }
    fn read(comptime T: type, process: c.HANDLE, pointer: usize, offset: usize) !T {
        var value: T = undefined;
        var size: usize = 0;
        if (c.ReadProcessMemory(process, @ptrFromInt(pointer + offset), @ptrCast(&value), @sizeOf(T), &size) == 0 or size != @sizeOf(T)) return error.FixtureMemoryReadFailed;
        return value;
    }
    fn key(pane: c.HWND, vk: usize) void {
        _ = c.PostMessageW(pane, c.WM_KEYDOWN, vk, 1);
        _ = c.PostMessageW(pane, c.WM_KEYUP, vk, @bitCast(@as(usize, 0xc0000001)));
    }

    fn checkTearOff(process: c.HANDLE, window: c.HWND, first: c.HWND) !enum { presented, occluded } {
        key(first, c.VK_F8);
        const second = for (0..100) |_| {
            c.Sleep(50);
            var child = c.GetWindow(window, c.GW_CHILD);
            while (child != null) : (child = c.GetWindow(child, c.GW_HWNDNEXT)) {
                if (child != first and c.GetPropW(child, pane_property) != null and c.IsWindowVisible(child) != 0) break;
            }
            if (child != null) break child;
        } else return error.FixtureSecondPaneMissing;
        key(second, c.VK_F9);
        var status: i32 = pending;
        var failure: i32 = 0;
        const attempts = 100;
        for (0..attempts) |attempt| {
            c.Sleep(50);
            const target = c.GetParent(second) orelse continue;
            if (target == window) continue;
            const host = c.GetPropW(target, host_property) orelse continue;
            failure = try read(i32, process, @intFromPtr(host), @offsetOf(Host, "failure"));
            const scene = try read(?*Chrome, process, @intFromPtr(host), @offsetOf(Host, "chrome")) orelse continue;
            const canvas = try read(?*anyopaque, process, @intFromPtr(scene), @offsetOf(Chrome, "canvas")) orelse continue;
            const pane = c.GetPropW(second, pane_property) orelse continue;
            if (try read(?*anyopaque, process, @intFromPtr(pane), @offsetOf(Pane, "canvas")) != canvas) continue;
            status = try read(i32, process, @intFromPtr(pane), @offsetOf(Pane, "present_status"));
            if (c.GetParent(second) != target or c.GetPropW(second, pane_property) != pane) continue;
            if (status != 0) {
                if (attempt + 1 != attempts or failure != 0 or status != c.DXGI_STATUS_OCCLUDED) continue;
                const source = c.GetPropW(first, pane_property) orelse continue;
                const source_status = try read(i32, process, @intFromPtr(source), @offsetOf(Pane, "present_status"));
                if (source_status != status or c.GetPropW(first, pane_property) != source) continue;
                std.debug.print("tear-off: both swap chains returned DXGI_STATUS_OCCLUDED; no content present observed\n", .{});
                _ = c.PostMessageW(target, c.WM_CLOSE, 0, 0);
                return .occluded;
            }
            _ = c.PostMessageW(target, c.WM_CLOSE, 0, 0);
            std.debug.print("actual noctty: torn-off pane presented on the destination canvas\n", .{});
            return .presented;
        }
        std.debug.print("tear-off: host failure=0x{x}, present=0x{x}\n", .{ @as(u32, @bitCast(failure)), @as(u32, @bitCast(status)) });
        return error.FixtureTearOffPresentMissing;
    }

    fn exercise(bin: []const u8, opacity: []const u8, tear_off: bool) !void {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        var temporary = std.testing.tmpDir(.{});
        defer temporary.cleanup();
        const io = std.testing.io;
        const folder = try temporary.dir.realPathFileAlloc(io, ".", allocator);
        const required = [_][]const u8{ "noctty.exe", "TerminalThemeHelpers.dll" };
        const files = if (@import("acrylic_fixture").bundled_conpty) required ++ .{ "conpty.dll", "OpenConsole.exe" } else required;
        for (files) |name| {
            const path = try std.fs.path.join(allocator, &.{ bin, name });
            try std.Io.Dir.cwd().copyFile(path, temporary.dir, name, io, .{});
        }
        try temporary.dir.writeFile(io, .{ .sub_path = "noctty.portable", .data = "" });
        var system: [32768]u16 = undefined;
        const system_len = c.GetSystemDirectoryW(&system, system.len);
        if (system_len == 0 or system_len >= system.len) return gpu.failed(0x80070057);
        const system_path = try std.unicode.utf16LeToUtf8Alloc(allocator, system[0..system_len]);
        const shell = try std.fs.path.join(allocator, &.{ system_path, "cmd.exe" });
        const config_text = try std.fmt.allocPrint(allocator, "renderer = opengl\nbackground-opacity = {s}\nbackground-blur = true\nwindow-save-state = never\nsingle-instance = false\nauto-update = off\ncommand = direct:\"{s}\" /D\nclipboard-read = deny\nclipboard-write = deny\ncopy-on-select = false\nconfirm-close-surface = false\nclass = io.github.adams.noctty.zig-acrylic-test\nkeybind = f7=toggle_command_palette\nkeybind = f8=new_tab\nkeybind = f9=move_tab_to_new_window\n", .{ opacity, shell });
        try temporary.dir.writeFile(io, .{ .sub_path = "config.ghostty", .data = config_text });
        try temporary.dir.createDirPath(io, "local");
        try temporary.dir.createDirPath(io, "roaming");
        var env = try std.testing.environ.createMap(allocator);
        defer env.deinit();
        try env.put("LOCALAPPDATA", try std.fs.path.join(allocator, &.{ folder, "local" }));
        try env.put("APPDATA", try std.fs.path.join(allocator, &.{ folder, "roaming" }));
        try env.put("GHOSTTY_RESOURCES_DIR", try std.fs.path.resolve(allocator, &.{ bin, "..", "share", "ghostty" }));
        const environment = try env.createWindowsBlock(allocator, .{});
        var random: u64 = undefined;
        io.random(std.mem.asBytes(&random));
        const name = try std.fmt.allocPrint(allocator, "noctty-zig-acrylic-app-{x}", .{random});
        const desktop = c.CreateDesktopW(try std.unicode.utf8ToUtf16LeAllocZ(allocator, name), null, null, 0, c.GENERIC_ALL, null) orelse return gpu.lastError();
        defer _ = c.CloseDesktop(desktop);
        const desktop_path = try std.unicode.utf8ToUtf16LeAllocZ(allocator, try std.fmt.allocPrint(allocator, "WinSta0\\{s}", .{name}));
        const exe = try std.fs.path.join(allocator, &.{ folder, "noctty.exe" });
        const command = try std.fmt.allocPrint(allocator, "\"{s}\" --config-default-files=false --config-file=\"{s}\\config.ghostty\"", .{ exe, folder });
        const job = c.CreateJobObjectW(null, null) orelse return gpu.lastError();
        defer _ = c.CloseHandle(job);
        var limits = std.mem.zeroes(c.JOBOBJECT_EXTENDED_LIMIT_INFORMATION);
        limits.BasicLimitInformation.LimitFlags = c.JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        if (c.SetInformationJobObject(job, c.JobObjectExtendedLimitInformation, &limits, @sizeOf(@TypeOf(limits))) == 0) return gpu.lastError();
        var startup = std.mem.zeroes(c.STARTUPINFOW);
        startup.cb = @sizeOf(c.STARTUPINFOW);
        startup.lpDesktop = desktop_path.ptr;
        var process: c.PROCESS_INFORMATION = undefined;
        const clipboard = c.GetClipboardSequenceNumber();
        defer std.debug.print("app fixture clipboard sequence: {d} -> {d}\n", .{ clipboard, c.GetClipboardSequenceNumber() });
        if (c.CreateProcessW(try std.unicode.utf8ToUtf16LeAllocZ(allocator, exe), try std.unicode.utf8ToUtf16LeAllocZ(allocator, command), null, null, 0, c.CREATE_NO_WINDOW | c.CREATE_SUSPENDED | c.CREATE_UNICODE_ENVIRONMENT, @ptrCast(@constCast(environment.slice.ptr)), try std.unicode.utf8ToUtf16LeAllocZ(allocator, folder), &startup, &process) == 0) return gpu.lastError();
        defer _ = c.CloseHandle(process.hProcess);
        defer _ = c.CloseHandle(process.hThread);
        if (c.AssignProcessToJobObject(job, process.hProcess) == 0) {
            _ = c.TerminateProcess(process.hProcess, 1);
            return gpu.lastError();
        }
        _ = c.ResumeThread(process.hThread);
        var found = Find{ .pid = process.dwProcessId };
        var attempts: usize = 0;
        while (attempts < 160 and found.window == null) : (attempts += 1) {
            c.Sleep(50);
            _ = c.EnumDesktopWindows(desktop, @ptrCast(&findHost), @bitCast(@intFromPtr(&found)));
        }
        const window = found.window orelse return error.FixtureHostMissing;
        defer _ = c.PostMessageW(window, c.WM_CLOSE, 0, 0);
        c.Sleep(700);
        _ = c.InvalidateRect(window, null, 0);
        var response: usize = 0;
        _ = c.SendMessageTimeoutW(window, c.WM_PAINT, 0, 0, c.SMTO_ABORTIFHUNG, 2000, &response);
        const host_handle = c.GetPropW(window, host_property);
        if (host_handle == null) {
            try std.testing.expect(!composesHost(@ptrCast(window)));
            _ = c.PostMessageW(window, c.WM_CLOSE, 0, 0);
            try std.testing.expectEqual(@as(u32, c.WAIT_OBJECT_0), c.WaitForSingleObject(process.hProcess, 5000));
            std.debug.print("actual noctty: private desktop selected the legacy fallback; native GPU/chrome needs a visible desktop\n", .{});
            return error.SkipZigTest;
        }
        const host_pointer = @intFromPtr(host_handle.?);
        const chrome = try read(?*Chrome, process.hProcess, host_pointer, @offsetOf(Host, "chrome"));
        const address = @intFromPtr(chrome orelse return error.FixtureSceneMissing);
        const width = try read(i32, process.hProcess, address, @offsetOf(Chrome, "width"));
        const height = try read(i32, process.hProcess, address, @offsetOf(Chrome, "height"));
        const bits = try read(?[*]u8, process.hProcess, address, @offsetOf(Chrome, "bits"));
        try std.testing.expect(width > 100 and width < 10000 and height > 40 and height < 10000);
        const pixels = try allocator.alloc(u32, @as(usize, @intCast(width)) * @as(usize, @intCast(height)));
        var count: usize = 0;
        if (c.ReadProcessMemory(process.hProcess, bits.?, pixels.ptr, pixels.len * 4, &count) == 0 or count != pixels.len * 4) return error.FixtureRasterMissing;
        const dpi = c.GetDpiForWindow(window);
        const scale = @as(f64, @floatFromInt(dpi)) / 96;
        var opaque_count: usize = 0;
        var ink: usize = 0;
        var samples: usize = 0;
        var y: usize = @intFromFloat(5 * scale);
        while (y < @as(usize, @intFromFloat(35 * scale))) : (y += 1) {
            var x: usize = @as(usize, @intCast(width)) - @as(usize, @intFromFloat(45 * scale));
            while (x < @as(usize, @intCast(width)) - @as(usize, @intFromFloat(10 * scale))) : (x += 1) {
                const pixel = pixels[y * @as(usize, @intCast(width)) + x];
                samples += 1;
                if (pixel >> 24 == 255) opaque_count += 1;
                if (pixel & 255 > 100 and (pixel >> 8) & 255 > 100 and (pixel >> 16) & 255 > 100) ink += 1;
            }
        }
        try std.testing.expectEqual(samples, opaque_count);
        try std.testing.expect(ink > 5 and ink < samples / 2);
        // XAML can also parent a hidden Windows.UI.Core.CoreWindow here.
        // Count content bridges, and verify the one we see owns this scene.
        const scene = try read(c.HWND, process.hProcess, address, @offsetOf(Chrome, "window"));
        var islands: usize = 0;
        var child = c.GetWindow(window, c.GW_CHILD);
        while (child != null) : (child = c.GetWindow(child, c.GW_HWNDNEXT)) {
            if (!classIs(child, "Windows.UI.Composition.DesktopWindowContentBridge", false)) continue;
            try std.testing.expect(child == scene and c.IsWindowVisible(child) != 0);
            islands += 1;
        }
        try std.testing.expectEqual(@as(usize, 1), islands);
        // The palette materializes a native EDIT after native composition began.
        var pane = c.GetWindow(window, c.GW_CHILD);
        while (pane != null) : (pane = c.GetWindow(pane, c.GW_HWNDNEXT)) if (classIs(pane, "noctty.win32", false) and c.IsWindowVisible(pane) != 0) break;
        if (pane == null) return error.FixturePaneMissing;
        if (tear_off) {
            const result = try checkTearOff(process.hProcess, window, pane);
            _ = c.PostMessageW(window, c.WM_CLOSE, 0, 0);
            try std.testing.expectEqual(@as(u32, c.WAIT_OBJECT_0), c.WaitForSingleObject(process.hProcess, 5000));
            if (result == .occluded) return error.SkipZigTest;
            return;
        }
        key(pane, c.VK_F7);
        var edit: c.HWND = null;
        attempts = 0;
        while (attempts < 40 and edit == null) : (attempts += 1) {
            c.Sleep(50);
            edit = c.GetDlgItem(window, 1904);
        }
        try std.testing.expect(edit != null and c.IsWindowVisible(edit) != 0 and c.GetWindowLongPtrW(edit, c.GWL_EXSTYLE) & c.WS_EX_LAYERED != 0);
        _ = c.PostMessageW(window, c.WM_CLOSE, 0, 0);
        try std.testing.expectEqual(@as(u32, c.WAIT_OBJECT_0), c.WaitForSingleObject(process.hProcess, 5000));
        var exit_code: u32 = 1;
        _ = c.GetExitCodeProcess(process.hProcess, &exit_code);
        try std.testing.expectEqual(@as(u32, 0), exit_code);
        std.debug.print("actual noctty: opacity={s}, one XAML scene, opaque caption/glyphs, lazy EDIT and normal exit passed\n", .{opacity});
    }
};
fn appTestBin() ![]const u8 {
    return std.testing.environ.getAlloc(std.testing.allocator, "NOCTTY_ACRYLIC_TEST_APP") catch |err| switch (err) {
        error.EnvironmentVariableMissing => return error.SkipZigTest,
        else => return err,
    };
}
test "Acrylic actual application chrome and lazy controls" {
    const bin = try appTestBin();
    defer std.testing.allocator.free(bin);
    try AppTest.exercise(bin, "0.65", false);
    try AppTest.exercise(bin, "1", false);
}

test "Acrylic torn-off pane presents content on the destination canvas" {
    const bin = try appTestBin();
    defer std.testing.allocator.free(bin);
    try AppTest.exercise(bin, "0.65", true);
}

test "Acrylic root lookup tolerates a destroyed window" {
    try std.testing.expect(rootOf(@ptrFromInt(1)) == null);
    try std.testing.expect(getHost(null) == null);
}

test "Acrylic failed timer setup leaves a reportable failure instead of waiting" {
    var host = Host{ .reported = true };
    recoverLater(@ptrFromInt(1), &host, -1);
    try std.testing.expect(!host.recovering and !host.reported);
    try std.testing.expectEqual(@as(i32, -1), host.failure);
}

test "Acrylic pane teardown never unregisters GL objects in another context" {
    const Mock = struct {
        var registrations: usize = 0;
        var restored: bool = false;
        fn previousBinding() callconv(.winapi) ?*anyopaque {
            return @ptrFromInt(7);
        }
        fn cannotBind(dc: HDC, context: ?*anyopaque) callconv(.winapi) i32 {
            if (dc == previousBinding() and context == previousBinding()) {
                restored = true;
                return 1;
            }
            c.SetLastError(c.ERROR_INVALID_HANDLE);
            return 0;
        }
        fn unregister(_: ?*anyopaque, _: ?*anyopaque) callconv(.winapi) i32 {
            registrations += 1;
            return 1;
        }
    };
    const previous = gpu.gl;
    defer gpu.gl = previous;
    var fake: gpu.GL = undefined;
    fake.context = Mock.previousBinding;
    fake.dc = Mock.previousBinding;
    fake.current = Mock.cannotBind;
    gpu.gl = fake;
    const pane = try alloc.create(Pane);
    pane.* = .{ .window = @ptrFromInt(1), .dc = @ptrFromInt(2), .gl = @ptrFromInt(3) };
    defer pane.drop();
    pane.frame.object = @ptrFromInt(4);
    pane.frame.interop = @ptrFromInt(5);
    pane.frame.api.unregister = Mock.unregister;
    Mock.registrations = 0;
    try std.testing.expectEqual(@as(i32, @bitCast(@as(u32, 0x80070006))), pane.close());
    try std.testing.expectEqual(@as(usize, 0), Mock.registrations);
    try std.testing.expect(Mock.restored);
    Mock.restored = false;
    try std.testing.expectError(error.NativeFailure, bindProbe(pane.dc, pane.gl, Mock.previousBinding(), Mock.previousBinding()));
    try std.testing.expect(Mock.restored);
}

test "Acrylic pane teardown restores a different DC on the same context" {
    const Mock = struct {
        var bound: HDC = null;
        var bindings: usize = 0;
        fn context() callconv(.winapi) ?*anyopaque {
            return @ptrFromInt(3);
        }
        fn dc() callconv(.winapi) HDC {
            return bound;
        }
        fn current(next: HDC, gl: ?*anyopaque) callconv(.winapi) i32 {
            std.debug.assert(gl == context());
            bound = next;
            bindings += 1;
            return 1;
        }
    };
    const previous = gpu.gl;
    defer gpu.gl = previous;
    var fake: gpu.GL = undefined;
    fake.context = Mock.context;
    fake.dc = Mock.dc;
    fake.current = Mock.current;
    gpu.gl = fake;
    Mock.bound = @ptrFromInt(7);
    Mock.bindings = 0;
    const pane = try alloc.create(Pane);
    pane.* = .{ .window = @ptrFromInt(1), .dc = @ptrFromInt(2), .gl = Mock.context() };
    defer pane.drop();
    try std.testing.expectEqual(@as(i32, 0), pane.close());
    try std.testing.expectEqual(@as(usize, 2), Mock.bindings);
    try std.testing.expectEqual(@as(HDC, @ptrFromInt(7)), Mock.bound);
}

test "Acrylic chrome upload rejects a resize during the final buffer call" {
    const Mock = struct {
        var chrome: *Chrome = undefined;
        var destination: [8]u8 = undefined;
        var invalidations: usize = 0;
        var raster: abi.IWriteableBitmap = .{ .vtbl = &raster_vtbl };
        var buffer: abi.Buffer = .{ .vtbl = &buffer_vtbl };
        var bytes: abi.BufferByteAccess = .{ .vtbl = &bytes_vtbl };
        const unknown: abi.UnknownVtbl = .{ .QueryInterface = queryInterface, .AddRef = ref, .Release = ref };
        const raster_vtbl: abi.IWriteableBitmap.VTable = .{
            .base = .{ .unknown = unknown, .reserved = undefined },
            .get_PixelBuffer = pixelBuffer,
            .Invalidate = invalidate,
        };
        const buffer_vtbl: abi.Buffer.VTable = .{
            .base = .{ .unknown = unknown, .reserved = undefined },
            .get_Capacity = capacity,
        };
        const bytes_vtbl: abi.BufferByteAccess.VTable = .{ .base = unknown, .Buffer = data };
        fn ref(_: *anyopaque) callconv(.winapi) u32 {
            return 1;
        }
        fn queryInterface(self: *anyopaque, iid: *const abi.GUID, out: *?*anyopaque) callconv(.winapi) i32 {
            out.* = if (self == @as(*anyopaque, @ptrCast(&raster))) @ptrCast(&raster) else if (std.mem.eql(u8, std.mem.asBytes(iid), std.mem.asBytes(&abi.BufferByteAccess.iid))) @ptrCast(&bytes) else @ptrCast(&buffer);
            return 0;
        }
        fn pixelBuffer(_: *anyopaque, out: *?*anyopaque) callconv(.winapi) i32 {
            out.* = @ptrCast(&buffer);
            return 0;
        }
        fn data(_: *anyopaque, out: *?[*]u8) callconv(.winapi) i32 {
            out.* = &destination;
            return 0;
        }
        fn capacity(_: *anyopaque, out: *u32) callconv(.winapi) i32 {
            // Model a nested size() that replaces the source DIB.
            chrome.width = 1;
            out.* = destination.len;
            return 0;
        }
        fn invalidate(_: *anyopaque) callconv(.winapi) i32 {
            invalidations += 1;
            return 0;
        }
    };
    var source: [8]u8 = @splat(0x55);
    var chrome: Chrome = .{ .host = @ptrFromInt(1), .width = 2, .height = 1, .bits = &source, .raster = @ptrCast(&Mock.raster) };
    Mock.chrome = &chrome;
    Mock.destination = @splat(0xaa);
    Mock.invalidations = 0;
    try chrome.present();
    try std.testing.expectEqual(@as(usize, 0), Mock.invalidations);
    try std.testing.expectEqualSlices(u8, &@as([8]u8, @splat(0xaa)), &Mock.destination);
}
