//! One binary, two instantiations of the shared renderer. Backend replacement
//! occurs on the UI draw thread; the outer mutex protects the active pointer
//! from renderer-thread updates during replacement. OpenGL is the default.
const Windows = @This();
const std = @import("std");
const global = @import("../global.zig");
const internal_os = @import("../os/main.zig");
const renderer = @import("../renderer.zig");
const apprt = @import("../apprt.zig");
const font = @import("../font/main.zig");
const build_config = @import("../build_config.zig");
const terminal_options = @import("terminal_options");
const generic = @import("generic.zig");
const selection = @import("selection.zig");
const log = std.log.scoped(.renderer_windows);

const GL = renderer.GenericRenderer(renderer.OpenGL);
const D3D = renderer.GenericRenderer(renderer.Direct3D11);
pub const API = renderer.OpenGL;
pub const DerivedConfig = generic.CommonDerivedConfig;
pub const FrameUpdate = generic.CommonFrameUpdate;

alloc: std.mem.Allocator,
rt_surface: *apprt.Surface,
/// The device `init` was given, for the renderer a fallback starts.
device: *renderer.Device,
surface_mailbox: apprt.surface.Mailbox,
mutex: std.Io.Mutex = .init,
/// Published once, after full GL construction/state transfer. GL never changes
/// again, so default surfaces forward with the original GenericRenderer locks.
opengl: std.atomic.Value(?*GL) = .init(null),
fallback_blocked: bool = false,
draw_failures: u8 = 0,
fallback_retry_ms: i64 = 0,
fallback_attempts: u32 = 0,
last_warp: bool = false,
notice: [256]u8 = undefined,
notice_len: usize = 0,
active: union(enum) { opengl: *GL, d3d11: *D3D },
pending_fallback: bool = false,
state: ?*renderer.State = null,
cursor_blink_visible: bool = true,
thread: *renderer.Thread,
presentation_pending: std.atomic.Value(bool) = .init(false),
presentation_pending_changed: std.atomic.Value(bool) = .init(false),

/// D3D11 does not require WGL initialization. OpenGL is prepared lazily at
/// renderer init, after the complete per-surface config is available.
pub fn surfaceInit(surface: *apprt.Surface) !void {
    // Default WGL creation precedes core init, exactly as in GL-only builds.
    // A failure is kept for `init`, which then tries the Direct3D 11 beta.
    if (surface.hglrc != null) GL.surfaceInit(surface) catch |err| {
        surface.renderer_gl_error = err;
    };
}

fn initGL(alloc: std.mem.Allocator, options: renderer.Options) !*GL {
    // Reported once: a later, explicit retry (a config reload) tries again.
    if (options.rt_surface.renderer_gl_error) |err| {
        options.rt_surface.renderer_gl_error = null;
        return err;
    }
    if (comptime build_config.renderer_test_tools) {
        if (internal_os.hasEnvVarConstant("NOCTTY_RENDERER_FAIL_OPENGL")) return error.OpenGLTestFailure;
    }
    // The default surface was prepared in surfaceInit, before font allocation.
    if (!options.rt_surface.renderer_gl_prepared) {
        try options.rt_surface.ensureGLContext();
        try GL.surfaceInit(options.rt_surface);
        options.rt_surface.noteBenchmarkMemoryStage(.opengl_functions_loaded, null);
    }
    const value = try alloc.create(GL);
    errdefer alloc.destroy(value);
    value.* = try GL.init(alloc, options);
    return value;
}

fn initD3D(alloc: std.mem.Allocator, options: renderer.Options) !*D3D {
    const value = try alloc.create(D3D);
    errdefer alloc.destroy(value);
    value.* = try D3D.init(alloc, options);
    return value;
}

/// After a failed `initGL`: whether OpenGL itself could not start (a WGL
/// pixel format or context, the functions, the 4.3 floor), rather than the
/// renderer built on it (a pipeline that does not build, OutOfMemory). Only
/// the first is a reason to stop trying OpenGL in this process. Read it
/// before `releaseGL`, which clears the flag.
fn openGLCouldNotStart(surface: *const apprt.Surface) bool {
    return !surface.renderer_gl_prepared;
}

pub fn init(alloc: std.mem.Allocator, options: renderer.Options) !Windows {
    // As for the generic renderer, the config is ours only on success: a
    // failed init leaves it to the caller (`Surface.init`) to free.
    const requested = options.config.renderer_backend;
    const safe_mode = options.rt_surface.app.safe_mode;
    const recovery_preference = if (safe_mode) .@"d3d11-warp" else requested;
    const feature = selection.unsupported(options.config.custom_shaders.value.items.len != 0, options.config.bg_image != null, false);
    var result: Windows = .{ .alloc = alloc, .rt_surface = options.rt_surface, .device = options.device, .surface_mailbox = options.surface_mailbox, .active = undefined, .thread = options.thread };
    const skip_opengl = apprt.win32.openGLUnavailable();
    var opengl_error: ?anyerror = null;
    var opengl_unavailable = false;
    var d3d11_error: ?anyerror = null;
    // Each candidate covers full generic-renderer initialization. WARP
    // remains a separate candidate for failures after device creation. The
    // candidate that succeeds writes the notice, from what failed before it.
    for (selection.startupOrderForMode(requested, feature, skip_opengl, safe_mode)) |candidate| {
        if (candidate == .opengl) {
            if (initGL(alloc, options)) |value| {
                result.active = .{ .opengl = value };
                result.opengl.store(value, .release);
                if (requested != .opengl) {
                    if (feature) |reason| {
                        result.setNotice("OpenGL: D3D11 beta does not support {s}.", .{@tagName(reason)});
                    } else if (d3d11_error) |err| {
                        result.setNotice("OpenGL: D3D11 startup failed ({s}).", .{@errorName(err)});
                    }
                }
                logStarted("opengl");
                return result;
            } else |err| {
                opengl_error = err;
                opengl_unavailable = openGLCouldNotStart(options.rt_surface);
                // Nothing of the failed attempt stays bound or is rebound
                // for each frame (`Surface.redraw`).
                options.rt_surface.releaseGL();
                log.warn("OpenGL startup failed err={} could_not_start={}; trying the Direct3D 11 beta", .{ err, opengl_unavailable });
                continue;
            }
        }
        var candidate_options = options;
        candidate_options.config.renderer_backend = candidate;
        // An allocation failure is a candidate failure: OpenGL still gets its turn.
        const value = initD3D(alloc, candidate_options) catch |err| {
            d3d11_error = err;
            log.warn("{s} startup failed err={}", .{ @tagName(candidate), err });
            continue;
        };
        value.config.renderer_backend = requested;
        value.api.setRecoveryPreference(recovery_preference);
        result.active = .{ .d3d11 = value };
        result.last_warp = value.api.stats().warp != 0;
        // OpenGL is not tried again for images or effects it would draw.
        result.fallback_blocked = feature != null or opengl_error != null or skip_opengl;
        if (opengl_unavailable) {
            apprt.win32.markOpenGLUnavailable();
            // Later surfaces in this process come straight here
            // without a banner.
            if (!result.noticeMesaFailure(opengl_error.?, false))
                result.setNotice("{s}", .{selection.openGLFallbackNotice(result.last_warp)});
        } else if (opengl_error) |err| {
            // OpenGL started, but its renderer could not be built.
            result.setNotice("OpenGL failed ({s}); D3D11 will draw text without unsupported features.", .{@errorName(err)});
        } else if (requested != .opengl and feature == null) {
            if (result.last_warp) {
                result.setNotice("D3D11 WARP (software): hardware unavailable or software requested; HRESULT 0x{x}.", .{@as(u32, @bitCast(value.api.stats().last_error))});
            } else {
                result.setNotice("D3D11 beta: hardware renderer active.", .{});
            }
        }
        // An OpenGL failure tried above is handled: neither the startup
        // dialog nor the recovery ledger may blame a later error on it.
        apprt.win32.clearOpenGLStartupFailure();
        logStarted(if (result.last_warp) "d3d11-warp" else "d3d11");
        return result;
    }
    // The startup dialog explains an OpenGL failure ahead of any other, and
    // says Direct3D 11 failed too.
    if (opengl_error) |err| {
        if (d3d11_error) |d3d11_err| apprt.win32.recordDirect3D11StartupError(d3d11_err);
        return err;
    }
    return d3d11_error orelse error.OpenGLUnavailable;
}

/// The renderer a surface started with, once its candidate has fully started:
/// `initialized driver=` (Direct3D11.zig) is logged when the device is made,
/// before the rest of the candidate, which can still fail after it. The
/// hidden-desktop GUI suite reads this line (gui-hidden-runner.ps1,
/// Get-GuiHiddenRendererStartups), and its contract pins the text. It has a
/// scope of its own: `renderer_windows` holds only notices and warnings, and
/// #738's hosted probe counts that scope's lines (gui-hosted-probe.ps1,
/// Test-WarpOnlyLog takes exactly one, the WARP notice).
const start_log = std.log.scoped(.renderer_start);

fn logStarted(backend: []const u8) void {
    start_log.info("renderer started backend={s}", .{backend});
}

fn setNotice(self: *Windows, comptime fmt: []const u8, args: anytype) void {
    const message = std.fmt.bufPrint(&self.notice, fmt, args) catch return;
    self.notice_len = message.len;
    log.warn("{s}", .{message});
}

fn noticeMesaFailure(self: *Windows, err: anyerror, d3d11_unavailable: bool) bool {
    const wgl = @import("../apprt/win32/wgl.zig");
    if (!wgl.usingMesa()) return false;
    const failure: MesaFailure = if (err == error.OpenGLOutdated)
        .outdated
    else
        .{ .load = wgl.mesaLoadError() orelse return false };
    self.setMesaNotice(failure, d3d11_unavailable);
    return true;
}

const MesaFailure = union(enum) { load: u32, outdated };

fn setMesaNotice(self: *Windows, failure: MesaFailure, d3d11_unavailable: bool) void {
    const status = if (d3d11_unavailable)
        "D3D11 is unavailable. Retrying in 5 seconds."
    else
        "D3D11 will draw text without images or custom shaders.";
    switch (failure) {
        .outdated => self.setNotice("Mesa does not provide the required OpenGL 4.3. Try starting noctty with GALLIUM_DRIVER=llvmpipe for software rendering. {s}", .{status}),
        .load => |code| if (code == 183)
            self.setNotice("Mesa cannot start because another OpenGL DLL is loaded (Win32 error 183). Restart noctty without graphics overlays. {s}", .{status})
        else
            self.setNotice("Mesa OpenGL load failed (Win32 error {d}). Check mesa\\opengl32.dll and its dependencies beside noctty.exe. {s}", .{ code, status }),
    }
}

test "Mesa notices promise text only when D3D11 can draw" {
    var value: Windows = undefined;
    const cases = [_]struct { failure: MesaFailure, reason: []const u8 }{
        .{ .failure = .{ .load = 126 }, .reason = "Win32 error 126). Check mesa\\opengl32.dll" },
        .{ .failure = .{ .load = 183 }, .reason = "Win32 error 183). Restart" },
        .{ .failure = .outdated, .reason = "OpenGL 4.3. Try starting noctty with GALLIUM_DRIVER=llvmpipe" },
    };
    for (cases) |case| {
        for ([_]bool{ false, true }) |unavailable| {
            value.notice_len = 0;
            value.setMesaNotice(case.failure, unavailable);
            const notice = value.notice[0..value.notice_len];
            try std.testing.expect(std.mem.indexOf(u8, notice, case.reason) != null);
            try std.testing.expectEqual(!unavailable, std.mem.indexOf(u8, notice, "will draw text") != null);
            try std.testing.expectEqual(unavailable, std.mem.indexOf(u8, notice, "unavailable. Retrying in 5 seconds.") != null);
        }
    }
}

fn showNotice(self: *Windows) void {
    if (self.notice_len == 0) return;
    if (comptime build_config.renderer_test_tools) {
        // Target-pixel parity fixes geometry independently of host banners.
        if (internal_os.hasEnvVarConstant("NOCTTY_RENDERER_HIDE_NOTICES")) {
            self.notice_len = 0;
            return;
        }
    }
    self.rt_surface.showRendererNotice(self.notice[0..self.notice_len]) catch return;
    self.notice_len = 0;
}

/// Caller owns mutex and is the UI draw thread. Failed construction leaves
/// the current backend intact; ownership changes only after full GL init.
fn fallBack(self: *Windows) !void {
    const old = switch (self.active) {
        .opengl => return,
        .d3d11 => |v| v,
    };
    try old.api.suspendPresentation();
    const replacement = initGL(self.alloc, .{ .device = self.device, .config = old.config, .font_grid = old.font_grid, .size = old.size, .surface_mailbox = old.surface_mailbox, .rt_surface = self.rt_surface, .thread = self.thread }) catch |err| {
        // Where OpenGL could not start, later surfaces in this process start
        // without it. Nothing of the attempt is bound for later frames.
        if (openGLCouldNotStart(self.rt_surface)) apprt.win32.markOpenGLUnavailable();
        self.rt_surface.releaseGL();
        return err;
    };
    old.transferCpuState(replacement);
    old.deinitAfterBackendSwitch();
    self.alloc.destroy(old);
    self.active = .{ .opengl = replacement };
    self.pending_fallback = false;
    self.setPresentationPending(false);
    var retry_snapshot = false;
    if (self.state) |state| {
        if (comptime terminal_options.kitty_graphics) {
            state.mutex.lockUncancelable();
            // The counter, never cleared since upstream 1.4.0: moving it
            // makes the next frame place the images again, as setting the
            // old flag did.
            state.terminal.screens.active.kitty_images.markDirty();
            state.mutex.unlock();
        }
        _ = replacement.updateFrame(state, self.cursor_blink_visible) catch |err| {
            retry_snapshot = true;
            log.warn("OpenGL frame preparation after fallback failed err={}", .{err});
        };
    }
    self.setNotice("OpenGL: switched from D3D11 beta ({s}).", .{if (self.fallback_blocked) "repeated draw failure" else "unsupported feature or device recovery"});
    self.showNotice();
    self.opengl.store(replacement, .release);
    // This first snapshot runs in the UI paint, outside the pacer. A
    // stopped animation may have no future tick to retry a failed copy.
    if (retry_snapshot) self.rt_surface.requestRendererFrameNow(.apprt_repaint_retry);
    // Its window can show its opacity per pixel now.
    self.rt_surface.rendererSwitchedToOpenGL();
}

fn tryFallback(self: *Windows) bool {
    const old = self.active.d3d11;
    const now = std.Io.Timestamp.now(global.io(), .awake).toMilliseconds();
    if (now < self.fallback_retry_ms) return false;
    if (comptime build_config.renderer_test_tools) self.fallback_attempts +|= 1;
    self.fallBack() catch |err| {
        // Healthy D3D11 keeps rendering text. A config reload explicitly retries
        // a previously rejected feature; retained images alone cannot spin.
        self.pending_fallback = false;
        self.fallback_blocked = true;
        self.fallback_retry_ms = now + 5000;
        if (!self.noticeMesaFailure(err, old.api.isUnavailable()))
            self.setNotice("D3D11: OpenGL fallback failed ({s}); unsupported images/effects are ignored. Retrying unavailable devices in 5 seconds.", .{@errorName(err)});
        self.showNotice();
        old.cells_rebuilt = true;
        return false;
    };
    return true;
}

pub fn drawFrame(self: *Windows, sync: bool) !void {
    if (self.opengl.load(.acquire)) |v| {
        // The startup notice is UI-owned; all other GL calls remain direct.
        self.showNotice();
        return v.drawFrame(sync);
    }
    self.mutex.lockUncancelable(global.io());
    defer self.mutex.unlock(global.io());
    self.showNotice();
    if (self.active == .opengl) return self.active.opengl.drawFrame(sync);
    const v = self.active.d3d11;
    if (self.pending_fallback or v.api.isUnavailable() or self.draw_failures >= 3) {
        if (self.tryFallback()) return self.active.opengl.drawFrame(sync);
        if (v.api.isUnavailable()) {
            self.setPresentationPending(true);
            return;
        }
    }
    for (0..2) |_| {
        v.drawFrame(sync or self.draw_failures != 0) catch |err| {
            self.draw_failures +|= 1;
            if (!v.api.recoveryPending() and !v.api.isUnavailable()) {
                self.setPresentationPending(true);
                if (self.draw_failures >= 3 and self.tryFallback()) return self.active.opengl.drawFrame(sync);
                return err;
            }
        };
        if (v.api.isUnavailable()) {
            if (self.tryFallback()) return self.active.opengl.drawFrame(sync);
            self.setPresentationPending(true);
            return;
        }
        if (!v.api.recoveryPending()) {
            // RenderPass/Frame completion also reports errors through health,
            // including calls whose API does not propagate an error union.
            if (v.health.load(.monotonic) == .unhealthy) {
                self.draw_failures +|= 1;
                self.setPresentationPending(true);
                if (self.draw_failures >= 3 and self.tryFallback()) return self.active.opengl.drawFrame(sync);
                return;
            }
            self.draw_failures = 0;
            const stats = v.api.stats();
            if (self.last_warp != (stats.warp != 0)) {
                self.last_warp = stats.warp != 0;
                self.setNotice("D3D11 {s}: device reconstructed; HRESULT 0x{x}.", .{ if (self.last_warp) "WARP (software)" else "hardware", @as(u32, @bitCast(stats.last_error)) });
                self.showNotice();
            }
            self.setPresentationPending(v.api.isOccluded());
            return;
        }
    }
    self.setPresentationPending(true);
}

pub fn updateFrame(self: *Windows, state: *renderer.State, cursor_blink_visible: bool) std.mem.Allocator.Error!FrameUpdate {
    if (self.opengl.load(.acquire)) |v| return v.updateFrame(state, cursor_blink_visible);
    self.mutex.lockUncancelable(global.io());
    defer self.mutex.unlock(global.io());
    self.state = state;
    self.cursor_blink_visible = cursor_blink_visible;
    switch (self.active) {
        .opengl => |v| return v.updateFrame(state, cursor_blink_visible),
        .d3d11 => |v| {
            var result = try v.updateFrame(state, cursor_blink_visible);
            // Images include Kitty graphics and the generated hint overlay.
            if (v.images.hasLiveImages() and !self.fallback_blocked) {
                if (!self.pending_fallback) log.warn("D3D11 does not support terminal images; using OpenGL", .{});
                self.pending_fallback = true;
            }
            // Only OpenGL draws images. Keep the first deadline for the
            // switch, but don't keep waking D3D11 if OpenGL was rejected.
            if (!self.pending_fallback) result.kitty_due_ms = null;
            return result;
        },
    }
}

pub fn changeConfig(self: *Windows, config: *DerivedConfig) !void {
    if (self.opengl.load(.acquire)) |v| return v.changeConfig(config);
    self.mutex.lockUncancelable(global.io());
    defer self.mutex.unlock(global.io());
    if (self.active == .d3d11) {
        if (selection.unsupported(config.custom_shaders.value.items.len != 0, config.bg_image != null, self.active.d3d11.images.hasLiveImages())) |feature| {
            log.warn("D3D11 does not support {s}; trying OpenGL on next draw", .{@tagName(feature)});
            self.pending_fallback = true;
            self.fallback_blocked = false;
            self.fallback_retry_ms = 0;
        }
    }
    switch (self.active) {
        inline else => |v| try v.changeConfig(config),
    }
}

pub fn setBackgroundOpacity(self: *Windows, opacity: ?f64) void {
    if (self.opengl.load(.acquire)) |v| return v.setBackgroundOpacity(opacity);
    self.mutex.lockUncancelable(global.io());
    defer self.mutex.unlock(global.io());
    switch (self.active) {
        inline else => |v| v.setBackgroundOpacity(opacity),
    }
}

pub fn deinit(self: *Windows) void {
    switch (self.active) {
        inline else => |v| {
            v.deinit();
            self.alloc.destroy(v);
        },
    }
    self.* = undefined;
}

/// `deinit` after `prepareSurfaceDeinit` failed: OpenGL frees its memory and
/// leaves its objects to the context's destruction
/// (`GenericRenderer.deinitAbandoningGpuObjects`). Direct3D 11 needs no
/// current context, and its `prepareSurfaceDeinit` cannot fail, so it is
/// released as `deinit` releases it.
pub fn deinitAbandoningGpuObjects(self: *Windows) void {
    switch (self.active) {
        .opengl => |v| {
            v.deinitAbandoningGpuObjects();
            self.alloc.destroy(v);
        },
        .d3d11 => |v| {
            v.deinit();
            self.alloc.destroy(v);
        },
    }
    self.* = undefined;
}

test "the Windows renderer whose OpenGL context could not be made current frees the renderer and makes no GL call" {
    const fixture = generic.test_gl_teardown;
    const configpkg = @import("../config.zig");
    const terminal = @import("../terminal/main.zig");
    var config = try configpkg.Config.default(std.testing.allocator);
    defer config.deinit();
    var t = try terminal.Terminal.init(std.testing.io, std.testing.allocator, .{ .cols = 8, .rows = 3 });
    defer t.deinit(std.testing.allocator);

    var counting = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const alloc = counting.allocator();

    const dispatch = fixture.Dispatch.install();
    defer dispatch.restore();

    var names: fixture.Names = .{};
    const gl_renderer = try fixture.build(alloc, &config, &t, &names);
    var windows: Windows = .{
        .alloc = alloc,
        .rt_surface = undefined,
        .device = undefined,
        .surface_mailbox = undefined,
        .active = .{ .opengl = gl_renderer },
        .thread = undefined,
    };
    windows.opengl.store(gl_renderer, .release);
    try std.testing.expect(counting.allocated_bytes > counting.freed_bytes);

    // What core `Surface.deinit` calls when `prepareSurfaceDeinit` failed:
    // the renderer's memory and the heap renderer itself are freed, and no
    // GL object is deleted against another pane's context or none.
    windows.deinitAbandoningGpuObjects();
    try std.testing.expectEqual(counting.allocated_bytes, counting.freed_bytes);
    try std.testing.expectEqual(counting.allocations, counting.deallocations);
    try std.testing.expectEqual(@as(usize, 0), fixture.Dispatch.calls);
}

pub fn capture(self: *Windows, hdc: *anyopaque) !void {
    if (!build_config.renderer_test_tools) return error.TestToolsDisabled;
    self.mutex.lockUncancelable(global.io());
    defer self.mutex.unlock(global.io());
    const status_path = try internal_os.getEnvVarOwned(self.alloc, "NOCTTY_RENDERER_STATUS_PATH");
    defer self.alloc.free(status_path);
    const file = try std.Io.Dir.cwd().createFile(global.io(), status_path, .{});
    defer file.close(global.io());
    const json = switch (self.active) {
        .opengl => |v| try std.json.Stringify.valueAlloc(self.alloc, .{ .backend = "opengl", .split_dimmed = v.split_dimmed, .preedit_caret_clean_rebuilds = v.preedit_caret_clean_rebuilds }, .{}),
        .d3d11 => |v| report: {
            const receipt = v.api.stats();
            var max_image_id: u32 = 0;
            var image_it = v.images.images.keyIterator();
            while (image_it.next()) |key| {
                if (key.* == .kitty) max_image_id = @max(max_image_id, key.kitty);
            }
            break :report try std.json.Stringify.valueAlloc(self.alloc, .{
                .backend = "d3d11",
                .split_dimmed = v.split_dimmed,
                .preedit_caret_clean_rebuilds = v.preedit_caret_clean_rebuilds,
                .warp = receipt.warp != 0,
                .adapter = std.mem.sliceTo(&receipt.adapter_name, 0),
                .feature_level = receipt.feature_level,
                .frames = receipt.frames,
                .draw_calls = receipt.draw_calls,
                .upload_bytes = receipt.upload_bytes,
                .encode_ns = receipt.encode_ns,
                .present_ns = receipt.present_ns,
                .last_error = receipt.last_error,
                .removed_reason = receipt.removed_reason,
                .fallback_blocked = self.fallback_blocked,
                .fallback_attempts = self.fallback_attempts,
                .opengl_unavailable = apprt.win32.openGLUnavailable(),
                .opengl_context = self.rt_surface.hglrc != null,
                .image_count = v.images.images.count(),
                .max_image_id = max_image_id,
                .hardware_attempts = receipt.hardware_attempts,
                .draw_failures = self.draw_failures,
                .swapchain_width = receipt.swapchain_width,
                .swapchain_height = receipt.swapchain_height,
                .resize_buffers = receipt.resize_buffers,
                .composition_commits = receipt.composition_commits,
                .presents = receipt.presents,
                .occluded = receipt.occluded_presents,
                .present_tests = receipt.present_tests,
                .recoveries = receipt.recoveries,
                .generation = receipt.generation,
                .unavailable = receipt.unavailable,
                .last_present_status = receipt.last_present_status,
            }, .{});
        },
    };
    defer self.alloc.free(json);
    try file.writeStreamingAll(global.io(), json);
    // Status remains observable when the device cannot provide GPU pixels.
    // The harness still requires successful capture for pixel assertions.
    switch (self.active) {
        inline else => |v| {
            v.draw_mutex.lockUncancelable(global.io());
            defer v.draw_mutex.unlock(global.io());
            if (self.active == .opengl) try self.rt_surface.makeGLContextCurrent();
            try v.api.capture(hdc);
        },
    }
}

pub fn requestDeviceLoss(self: *Windows) bool {
    if (!build_config.renderer_test_tools) return false;
    self.mutex.lockUncancelable(global.io());
    defer self.mutex.unlock(global.io());
    if (self.active != .d3d11) return false;
    self.active.d3d11.api.requestDeviceLoss() catch return false;
    return true;
}

test {
    _ = selection;
}

pub fn finalizeSurfaceInit(self: *Windows, surface: *apprt.Surface) !void {
    if (self.opengl.load(.acquire)) |v| return v.finalizeSurfaceInit(surface);
    self.mutex.lockUncancelable(global.io());
    defer self.mutex.unlock(global.io());
    switch (self.active) {
        inline else => |v| try v.finalizeSurfaceInit(surface),
    }
}

pub fn threadEnter(self: *Windows, surface: *apprt.Surface) !void {
    if (self.opengl.load(.acquire)) |v| return v.threadEnter(surface);
    self.mutex.lockUncancelable(global.io());
    defer self.mutex.unlock(global.io());
    switch (self.active) {
        inline else => |v| try v.threadEnter(surface),
    }
}

pub fn prepareSurfaceDeinit(self: *Windows, surface: *apprt.Surface) !void {
    if (self.opengl.load(.acquire)) |v| return v.prepareSurfaceDeinit(surface);
    self.mutex.lockUncancelable(global.io());
    defer self.mutex.unlock(global.io());
    switch (self.active) {
        inline else => |v| try v.prepareSurfaceDeinit(surface),
    }
}

pub fn threadExit(self: *Windows) void {
    if (self.opengl.load(.acquire)) |v| return v.threadExit();
    self.mutex.lockUncancelable(global.io());
    defer self.mutex.unlock(global.io());
    switch (self.active) {
        inline else => |v| v.threadExit(),
    }
}

pub fn loopEnter(self: *Windows, thr: *renderer.Thread) !void {
    if (self.opengl.load(.acquire)) |v| return v.loopEnter(thr);
    self.mutex.lockUncancelable(global.io());
    defer self.mutex.unlock(global.io());
    switch (self.active) {
        inline else => |v| try v.loopEnter(thr),
    }
}

pub fn loopExit(self: *Windows) void {
    if (self.opengl.load(.acquire)) |v| return v.loopExit();
    self.mutex.lockUncancelable(global.io());
    defer self.mutex.unlock(global.io());
    switch (self.active) {
        inline else => |v| v.loopExit(),
    }
}

pub fn hasAnimations(self: *Windows) bool {
    if (self.opengl.load(.acquire)) |v| return v.hasAnimations();
    self.mutex.lockUncancelable(global.io());
    defer self.mutex.unlock(global.io());
    switch (self.active) {
        inline else => |v| return v.hasAnimations(),
    }
}

pub fn hasVsync(self: *Windows) bool {
    if (self.opengl.load(.acquire)) |v| return v.hasVsync();
    self.mutex.lockUncancelable(global.io());
    defer self.mutex.unlock(global.io());
    switch (self.active) {
        inline else => |v| return v.hasVsync(),
    }
}

pub fn setFocus(self: *Windows, focus: bool) !void {
    if (self.opengl.load(.acquire)) |v| return v.setFocus(focus);
    self.mutex.lockUncancelable(global.io());
    defer self.mutex.unlock(global.io());
    switch (self.active) {
        inline else => |v| try v.setFocus(focus),
    }
}

pub fn setSplitDimmed(self: *Windows, dimmed: bool) void {
    if (self.opengl.load(.acquire)) |v| return v.setSplitDimmed(dimmed);
    self.mutex.lockUncancelable(global.io());
    defer self.mutex.unlock(global.io());
    switch (self.active) {
        inline else => |v| v.setSplitDimmed(dimmed),
    }
}

pub fn setVisible(self: *Windows, visible: bool) void {
    if (self.opengl.load(.acquire)) |v| return v.setVisible(visible);
    self.mutex.lockUncancelable(global.io());
    defer self.mutex.unlock(global.io());
    switch (self.active) {
        inline else => |v| v.setVisible(visible),
    }
}

pub fn setFontGrid(self: *Windows, grid: *font.SharedGrid) void {
    if (self.opengl.load(.acquire)) |v| return v.setFontGrid(grid);
    self.mutex.lockUncancelable(global.io());
    defer self.mutex.unlock(global.io());
    switch (self.active) {
        inline else => |v| v.setFontGrid(grid),
    }
}

pub fn setScreenSize(self: *Windows, size: renderer.Size) void {
    if (self.opengl.load(.acquire)) |v| return v.setScreenSize(size);
    self.mutex.lockUncancelable(global.io());
    defer self.mutex.unlock(global.io());
    switch (self.active) {
        inline else => |v| v.setScreenSize(size),
    }
}

pub fn setSearchMatches(self: *Windows, value: ?renderer.Message.SearchMatches) void {
    if (self.opengl.load(.acquire)) |v| return v.setSearchMatches(value);
    self.mutex.lockUncancelable(global.io());
    defer self.mutex.unlock(global.io());
    switch (self.active) {
        inline else => |v| v.setSearchMatches(value),
    }
}

pub fn setSearchSelectedMatch(self: *Windows, value: ?renderer.Message.SearchMatch) void {
    if (self.opengl.load(.acquire)) |v| return v.setSearchSelectedMatch(value);
    self.mutex.lockUncancelable(global.io());
    defer self.mutex.unlock(global.io());
    switch (self.active) {
        inline else => |v| v.setSearchSelectedMatch(value),
    }
}

pub fn setTestFailures(self: *Windows, hardware: bool, device: bool) bool {
    if (!build_config.renderer_test_tools) return false;
    self.mutex.lockUncancelable(global.io());
    defer self.mutex.unlock(global.io());
    if (self.active != .d3d11) return false;
    self.active.d3d11.api.setTestFailures(hardware, device) catch return false;
    return true;
}

pub fn failNextPresent(self: *Windows) bool {
    if (!build_config.renderer_test_tools) return false;
    self.mutex.lockUncancelable(global.io());
    defer self.mutex.unlock(global.io());
    if (self.active != .d3d11) return false;
    self.active.d3d11.api.failNextPresent() catch return false;
    return true;
}

/// An occluded frame still needs a later Present(TEST), even with a steady
/// cursor and no terminal output. Reuse the renderer draw timer, at 4 Hz.
pub fn hasPendingPresentation(self: *const Windows) bool {
    return self.presentation_pending.load(.acquire);
}
fn setPresentationPending(self: *Windows, pending: bool) void {
    if (self.presentation_pending.swap(pending, .acq_rel) == pending) return;
    self.presentation_pending_changed.store(true, .release);
    self.thread.wakeup.notify() catch {};
}

pub fn takePresentationPendingChanged(self: *Windows) bool {
    return self.presentation_pending_changed.swap(false, .acq_rel);
}

test "OpenGL scheduling queries bypass the dispatcher lock" {
    var gl: GL = undefined;
    gl.has_custom_shaders = true;
    var value: Windows = undefined;
    value.mutex = .init;
    value.opengl = .init(&gl);
    value.mutex.lockUncancelable(std.testing.io);
    defer value.mutex.unlock(std.testing.io);
    try std.testing.expect(value.hasAnimations());
    try std.testing.expect(!value.hasVsync());
}
