// Windows Terminal's AcrylicBrush + SwapChainPanel. WGL frames stay on the GPU.
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#undef GetCurrentTime
#include <commctrl.h>
#include <roapi.h>
#include <dwmapi.h>
#include <uxtheme.h>
#include <d3d11.h>
#include <dxgi1_2.h>
#include <dxgi1_3.h>
#include <gl/GL.h>
#include <windows.ui.xaml.hosting.desktopwindowxamlsource.h>
#include <windows.ui.xaml.media.dxinterop.h>
#include <winrt/Windows.Foundation.h>
#include <winrt/Windows.Foundation.Collections.h>
#include <winrt/Windows.UI.Xaml.h>
#include <winrt/Windows.UI.Xaml.Controls.h>
#include <winrt/Windows.UI.Xaml.Hosting.h>
#include <winrt/Windows.UI.Xaml.Media.h>
#include <winrt/Windows.UI.Xaml.Automation.h>
#include <winrt/Windows.UI.Xaml.Automation.Peers.h>
#include <new>
#include <memory>
#include <robuffer.h>
#include <winrt/Windows.Storage.Streams.h>
#include <winrt/Windows.UI.Xaml.Media.Imaging.h>

struct GLApi {
    decltype(&::wglGetProcAddress) proc;
    decltype(&::wglGetCurrentDC) dc;
    decltype(&::wglGetCurrentContext) context;
    decltype(&::wglMakeCurrent) current;
    decltype(&::wglCreateContext) create;
    decltype(&::wglDeleteContext) destroy;
    decltype(&::glGetIntegerv) integer;
    decltype(&::glIsEnabled) enabled;
    decltype(&::glDisable) disable;
    decltype(&::glEnable) enable;
    decltype(&::glReadBuffer) read;
    decltype(&::glFlush) flush;
    decltype(&::glGetError) error;
};
static GLApi gl_api{};
static bool gl_loaded = false;
static HRESULT last_error() noexcept {
    DWORD error = GetLastError();
    return error ? HRESULT_FROM_WIN32(error) : E_FAIL;
}
static void ensure_gl() {
    if (gl_loaded) return;
    auto module = LoadLibraryExW(L"opengl32.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32);
    if (!module) winrt::throw_hresult(last_error());
#define LOAD_GL(field, name) gl_api.field = reinterpret_cast<decltype(gl_api.field)>(GetProcAddress(module, name)); \
    if (!gl_api.field) { FreeLibrary(module); winrt::throw_hresult(E_NOINTERFACE); }
    LOAD_GL(proc, "wglGetProcAddress"); LOAD_GL(dc, "wglGetCurrentDC");
    LOAD_GL(context, "wglGetCurrentContext"); LOAD_GL(current, "wglMakeCurrent");
    LOAD_GL(create, "wglCreateContext"); LOAD_GL(destroy, "wglDeleteContext");
    LOAD_GL(integer, "glGetIntegerv"); LOAD_GL(enabled, "glIsEnabled");
    LOAD_GL(disable, "glDisable"); LOAD_GL(enable, "glEnable");
    LOAD_GL(read, "glReadBuffer"); LOAD_GL(flush, "glFlush"); LOAD_GL(error, "glGetError");
#undef LOAD_GL
    HMODULE pinned;
    bool ok = GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_PIN | GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS,
        reinterpret_cast<LPCWSTR>(module), &pinned) != 0;
    auto error = GetLastError(); FreeLibrary(module);
    if (!ok) winrt::throw_hresult(HRESULT_FROM_WIN32(error));
    gl_loaded = true;
}
#define wglGetProcAddress gl_api.proc
#define wglGetCurrentDC gl_api.dc
#define wglGetCurrentContext gl_api.context
#define wglMakeCurrent gl_api.current
#define glGetIntegerv gl_api.integer
#define glIsEnabled gl_api.enabled
#define glDisable gl_api.disable
#define glEnable gl_api.enable
#define glReadBuffer gl_api.read
#define glFlush gl_api.flush
#define glGetError gl_api.error

using ::Windows::Storage::Streams::IBufferByteAccess;
namespace X = winrt::Windows::UI::Xaml;
static const wchar_t host_property[] = L"noctty.microsoft.acrylic";
static const wchar_t pane_property[] = L"noctty.microsoft.acrylic.pane";
static const UINT_PTR subclass_id = 0x4e414352;
struct Chrome;
struct Host {
    bool enabled, dark; UINT32 color; float tint, luminosity; UINT64 revision;
    std::shared_ptr<Chrome> chrome;
    HRESULT failure = S_OK;
    bool queued = false, reported = false;
    UINT retry_delay = 250;
    bool recovering = false, configuring = false;
};
static void recover_later(HWND, Host&, HRESULT) noexcept;
static UINT configure_message = 0;
static const UINT_PTR recovery_timer = 0x4e414352;
static UINT64 revision = 0;
static bool probe_checked = false;
static HRESULT probe_result = E_FAIL;
static X::Hosting::WindowsXamlManager manager{nullptr};
static HRESULT(*transparent_background)(bool) = nullptr;
static bool apartment = false;
static bool presenting = false;
static HRESULT queue_configuration(HWND hwnd, Host& host) {
    if (host.queued) return S_OK;
    if (!configure_message) {
        configure_message = RegisterWindowMessageW(L"noctty.acrylic.configure");
        if (!configure_message) return last_error();
    }
    if (!PostMessageW(hwnd, configure_message, 0, 0)) return last_error();
    host.queued = true;
    return S_OK;
}

template<typename T> static T gl_proc(const char* name) {
    auto value = wglGetProcAddress(name);
    if (!value || reinterpret_cast<UINT_PTR>(value) <= 3 || reinterpret_cast<INT_PTR>(value) == -1)
        winrt::throw_hresult(E_NOTIMPL);
    return reinterpret_cast<T>(value);
}
static void ensure_xaml() {
    if (manager) return;
    wchar_t path[32768];
    DWORD length = GetModuleFileNameW(nullptr, path, ARRAYSIZE(path));
    auto slash = length && length < ARRAYSIZE(path) ? wcsrchr(path, L'\\') : nullptr;
    if (!slash || slash - path + 32 >= ARRAYSIZE(path)) winrt::throw_hresult(E_INVALIDARG);
    wcscpy_s(slash + 1, ARRAYSIZE(path) - (slash + 1 - path), L"TerminalThemeHelpers.dll");
    auto module = LoadLibraryExW(path, nullptr, LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_SYSTEM32);
    if (!module) winrt::throw_hresult(last_error());
    auto transparent = reinterpret_cast<HRESULT(*)(bool)>(GetProcAddress(module, "TerminalTrySetTransparentBackground"));
    if (!transparent) { FreeLibrary(module); winrt::throw_hresult(E_NOINTERFACE); }
    HRESULT init = RoInitialize(RO_INIT_SINGLETHREADED);
    if (FAILED(init)) { FreeLibrary(module); winrt::throw_hresult(init); }
    try {
        manager = X::Hosting::WindowsXamlManager::InitializeForCurrentThread();
    } catch (...) {
        if (manager) { try { manager.Close(); } catch (...) {} manager = nullptr; }
        RoUninitialize(); FreeLibrary(module); throw;
    }
    HMODULE pinned;
    if (!GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_PIN | GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS,
        reinterpret_cast<LPCWSTR>(module), &pinned)) {
        HRESULT hr = last_error();
        try { manager.Close(); } catch (...) {} manager = nullptr;
        RoUninitialize(); FreeLibrary(module); winrt::throw_hresult(hr);
    }
    transparent_background = transparent;
    apartment = true;
    FreeLibrary(module);
}

struct Frame {
    winrt::com_ptr<ID3D11Device> device;
    winrt::com_ptr<ID3D11DeviceContext> context;
    winrt::com_ptr<IDXGISwapChain1> swapchain;
    winrt::com_ptr<ID3D11Texture2D> shared;
    HANDLE interop = nullptr, object = nullptr;
    GLuint renderbuffer = 0, framebuffer = 0;
    UINT width = 0, height = 0;
    UINT dpi = 0;
    using Open = HANDLE(WINAPI*)(void*);
    using Register = HANDLE(WINAPI*)(HANDLE, void*, GLuint, GLenum, GLenum);
    using Unregister = BOOL(WINAPI*)(HANDLE, HANDLE);
    using Lock = BOOL(WINAPI*)(HANDLE, GLint, HANDLE*);
    using Close = BOOL(WINAPI*)(HANDLE);
    Open open; Register reg; Unregister unreg; Lock lock, unlock; Close close;
    void(APIENTRY* genR)(GLsizei, GLuint*);
    void(APIENTRY* genF)(GLsizei, GLuint*);
    void(APIENTRY* deleteR)(GLsizei, const GLuint*);
    void(APIENTRY* deleteF)(GLsizei, const GLuint*);
    void(APIENTRY* bindF)(GLenum, GLuint);
    void(APIENTRY* attach)(GLenum, GLenum, GLenum, GLuint);
    GLenum(APIENTRY* status)(GLenum);
    void(APIENTRY* blit)(GLint, GLint, GLint, GLint, GLint, GLint, GLint, GLint, GLbitfield, GLenum);

    // Pane closes these only while its owning WGL context is current.
    HRESULT reset() noexcept {
        if (object) {
            if (!unreg(interop, object)) return last_error();
            object = nullptr;
        }
        if (renderbuffer) { deleteR(1, &renderbuffer); renderbuffer = 0; }
        if (framebuffer) { deleteF(1, &framebuffer); framebuffer = 0; }
        if (interop) { if (!close(interop)) return last_error(); interop = nullptr; }
        shared = nullptr; swapchain = nullptr; context = nullptr; device = nullptr;
        return S_OK;
    }
    void initialize(const X::Controls::SwapChainPanel& panel, UINT w, UINT h) {
        open = gl_proc<Open>("wglDXOpenDeviceNV"); reg = gl_proc<Register>("wglDXRegisterObjectNV");
        unreg = gl_proc<Unregister>("wglDXUnregisterObjectNV");
        lock = gl_proc<Lock>("wglDXLockObjectsNV"); unlock = gl_proc<Lock>("wglDXUnlockObjectsNV");
        close = gl_proc<Close>("wglDXCloseDeviceNV");
#define GL_PROC(field, name) field = gl_proc<decltype(field)>(name)
        GL_PROC(genR, "glGenRenderbuffers"); GL_PROC(genF, "glGenFramebuffers");
        GL_PROC(deleteR, "glDeleteRenderbuffers"); GL_PROC(deleteF, "glDeleteFramebuffers");
        GL_PROC(bindF, "glBindFramebuffer"); GL_PROC(attach, "glFramebufferRenderbuffer");
        GL_PROC(status, "glCheckFramebufferStatus"); GL_PROC(blit, "glBlitFramebuffer");
#undef GL_PROC
        auto library = LoadLibraryExW(L"d3d11.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32);
        if (!library) winrt::throw_hresult(last_error());
        auto create = reinterpret_cast<PFN_D3D11_CREATE_DEVICE>(GetProcAddress(library, "D3D11CreateDevice"));
        HRESULT hr = create ? create(nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr, D3D11_CREATE_DEVICE_BGRA_SUPPORT,
            nullptr, 0, D3D11_SDK_VERSION, device.put(), nullptr, context.put()) : E_NOINTERFACE;
        HMODULE pinned;
        if (SUCCEEDED(hr) && !GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_PIN | GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS,
            reinterpret_cast<LPCWSTR>(library), &pinned)) hr = HRESULT_FROM_WIN32(GetLastError());
        if (FAILED(hr)) { context = nullptr; device = nullptr; }
        FreeLibrary(library); winrt::check_hresult(hr);
        interop = open(device.get()); if (!interop) winrt::throw_hresult(last_error());
        auto dxgi = device.as<IDXGIDevice>(); winrt::com_ptr<IDXGIAdapter> adapter;
        winrt::check_hresult(dxgi->GetAdapter(adapter.put()));
        winrt::com_ptr<IDXGIFactory2> factory;
        winrt::check_hresult(adapter->GetParent(__uuidof(IDXGIFactory2), factory.put_void()));
        DXGI_SWAP_CHAIN_DESC1 desc{};
        desc.Width = w; desc.Height = h; desc.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
        desc.SampleDesc.Count = 1; desc.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
        desc.BufferCount = 2; desc.SwapEffect = DXGI_SWAP_EFFECT_FLIP_SEQUENTIAL;
        desc.AlphaMode = DXGI_ALPHA_MODE_PREMULTIPLIED;
        winrt::check_hresult(factory->CreateSwapChainForComposition(device.get(), &desc, nullptr, swapchain.put()));
        D3D11_TEXTURE2D_DESC texture{};
        texture.Width = w; texture.Height = h; texture.MipLevels = texture.ArraySize = 1;
        texture.Format = desc.Format; texture.SampleDesc.Count = 1; texture.Usage = D3D11_USAGE_DEFAULT;
        texture.BindFlags = D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE;
        texture.MiscFlags = D3D11_RESOURCE_MISC_SHARED;
        winrt::check_hresult(device->CreateTexture2D(&texture, nullptr, shared.put()));
        genR(1, &renderbuffer); genF(1, &framebuffer);
        object = reg(interop, shared.get(), renderbuffer, 0x8d41, 1); // GL_RENDERBUFFER, WGL_ACCESS_READ_WRITE_NV
        if (!object) winrt::throw_hresult(last_error());
        if (panel) winrt::check_hresult(panel.as<ISwapChainPanelNative>()->SetSwapChain(swapchain.get()));
        width = w; height = h;
    }
    void resize(UINT w, UINT h) {
        if (width == w && height == h) return;
        if (object) { if (!unreg(interop, object)) winrt::throw_hresult(last_error()); object = nullptr; }
        shared = nullptr;
        winrt::check_hresult(swapchain->ResizeBuffers(2, w, h, DXGI_FORMAT_UNKNOWN, 0));
        D3D11_TEXTURE2D_DESC texture{};
        texture.Width = w; texture.Height = h; texture.MipLevels = texture.ArraySize = 1;
        texture.Format = DXGI_FORMAT_R8G8B8A8_UNORM; texture.SampleDesc.Count = 1;
        texture.Usage = D3D11_USAGE_DEFAULT;
        texture.BindFlags = D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE;
        texture.MiscFlags = D3D11_RESOURCE_MISC_SHARED;
        winrt::check_hresult(device->CreateTexture2D(&texture, nullptr, shared.put()));
        object = reg(interop, shared.get(), renderbuffer, 0x8d41, 1);
        if (!object) winrt::throw_hresult(last_error());
        width = w; height = h; dpi = 0;
    }
    void scale_for_dpi(UINT value) {
        if (!value) value = 96;
        if (dpi == value) return;
        // XAML adds a DPI transform; this frame already contains physical pixels.
        float scale = 96.0f / value;
        DXGI_MATRIX_3X2_F matrix{scale, 0, 0, scale, 0, 0};
        winrt::check_hresult(swapchain.as<IDXGISwapChain2>()->SetMatrixTransform(&matrix));
        dpi = value;
    }
    HRESULT present(bool vsync) {
        GLint read = 0, draw = 0, read_buffer = 0;
        glGetIntegerv(0x8caa, &read); glGetIntegerv(0x8ca6, &draw); glGetIntegerv(GL_READ_BUFFER, &read_buffer);
        bool scissor = glIsEnabled(GL_SCISSOR_TEST) != 0, srgb = glIsEnabled(0x8db9) != 0;
        if (!lock(interop, 1, &object)) return HRESULT_FROM_WIN32(GetLastError());
        bindF(0x8ca9, framebuffer); attach(0x8ca9, 0x8ce0, 0x8d41, renderbuffer);
        HRESULT hr = status(0x8ca9) == 0x8cd5 ? S_OK : E_FAIL;
        if (SUCCEEDED(hr)) {
            glDisable(GL_SCISSOR_TEST); glDisable(0x8db9);
            bindF(0x8ca8, 0); glReadBuffer(GL_BACK);
            blit(0, 0, width, height, 0, height, width, 0, GL_COLOR_BUFFER_BIT, GL_NEAREST);
            glFlush(); if (glGetError() != GL_NO_ERROR) hr = E_FAIL;
        }
        bindF(0x8ca8, read); glReadBuffer(read_buffer); bindF(0x8ca9, draw);
        if (scissor) glEnable(GL_SCISSOR_TEST);
        if (srgb) glEnable(0x8db9);
        if (!unlock(interop, 1, &object)) return HRESULT_FROM_WIN32(GetLastError());
        if (FAILED(hr)) return hr;
        winrt::com_ptr<ID3D11Texture2D> buffer;
        hr = swapchain->GetBuffer(0, __uuidof(ID3D11Texture2D), buffer.put_void());
        if (SUCCEEDED(hr)) { context->CopyResource(buffer.get(), shared.get()); hr = device->GetDeviceRemovedReason(); }
        return FAILED(hr) ? hr : swapchain->Present(vsync ? 1 : 0, 0);
    }
};

extern "C" HRESULT noctty_acrylic_probe(int* x, int* y, int width, int height, DWORD style) {
    probe_checked = true;
    HRESULT result = E_FAIL;
    HWND window = nullptr; HDC dc = nullptr, old_dc = nullptr; HGLRC context = nullptr, old_context = nullptr;
    Frame frame;
    try {
        ensure_xaml(); ensure_gl();
        old_dc = wglGetCurrentDC(); old_context = wglGetCurrentContext();
        WNDCLASSW type{}; type.style = CS_OWNDC; type.lpfnWndProc = DefWindowProcW;
        type.hInstance = GetModuleHandleW(nullptr); type.lpszClassName = L"noctty.acrylic.probe";
        if (!RegisterClassW(&type) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS) winrt::throw_hresult(last_error());
        window = CreateWindowExW(WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE, type.lpszClassName, L"", style,
            *x, *y, width, height, nullptr, nullptr, type.hInstance, nullptr);
        if (!window) winrt::throw_hresult(last_error());
        RECT placed;
        if (!GetWindowRect(window, &placed)) winrt::throw_hresult(last_error());
        *x = placed.left; *y = placed.top;
        dc = GetDC(window); if (!dc) winrt::throw_hresult(last_error());
        PIXELFORMATDESCRIPTOR format{}; format.nSize = sizeof(format); format.nVersion = 1;
        format.dwFlags = PFD_DRAW_TO_WINDOW | PFD_SUPPORT_OPENGL | PFD_DOUBLEBUFFER;
        format.iPixelType = PFD_TYPE_RGBA; format.cColorBits = 32; format.cAlphaBits = 8;
        int pixel = ChoosePixelFormat(dc, &format);
        if (!pixel || !SetPixelFormat(dc, pixel, &format)) winrt::throw_hresult(last_error());
        context = gl_api.create(dc);
        if (!context || !wglMakeCurrent(dc, context)) winrt::throw_hresult(last_error());
        frame.initialize(X::Controls::SwapChainPanel{nullptr}, 1, 1);
        result = S_OK;
    } catch (...) { result = winrt::to_hresult(); }
    if (gl_loaded && context && wglGetCurrentContext() == context) {
        HRESULT closed = frame.reset(); if (FAILED(closed)) result = closed;
        if (!wglMakeCurrent(old_dc, old_context)) result = last_error();
    }
    if (context) gl_api.destroy(context);
    if (dc) ReleaseDC(window, dc);
    if (window) DestroyWindow(window);
    probe_result = result;
    return result;
}

static const wchar_t island_property[] = L"noctty.acrylic.island";
static const wchar_t solid_property[] = L"noctty.acrylic.solid";
static bool composition_child(HWND hwnd) {
    wchar_t name[128]; GetClassNameW(hwnd, name, ARRAYSIZE(name));
    return wcscmp(name, L"noctty.win32") == 0 || wcsncmp(name, L"Windows.UI.", 11) == 0;
}
static bool layer_control(HWND hwnd) {
    if (composition_child(hwnd)) return false;
    LONG_PTR style = GetWindowLongPtrW(hwnd, GWL_EXSTYLE);
    if (style & WS_EX_LAYERED) return true;
    if (!SetPropW(hwnd, solid_property, reinterpret_cast<HANDLE>(1))) return false;
    SetWindowLongPtrW(hwnd, GWL_EXSTYLE, style | WS_EX_LAYERED);
    if (SetLayeredWindowAttributes(hwnd, 0, 255, LWA_ALPHA)) return true;
    RemovePropW(hwnd, solid_property); SetWindowLongPtrW(hwnd, GWL_EXSTYLE, style);
    return false;
}
static BOOL CALLBACK layer_controls(HWND hwnd, LPARAM) { layer_control(hwnd); return TRUE; }
static BOOL CALLBACK restore_controls(HWND hwnd, LPARAM) {
    if (!RemovePropW(hwnd, solid_property)) return TRUE;
    BYTE alpha; COLORREF key; DWORD flags;
    if (GetLayeredWindowAttributes(hwnd, &key, &alpha, &flags) && flags == LWA_ALPHA && alpha == 255)
        SetWindowLongPtrW(hwnd, GWL_EXSTYLE, GetWindowLongPtrW(hwnd, GWL_EXSTYLE) & ~WS_EX_LAYERED);
    return TRUE;
}
static LRESULT CALLBACK source_proc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp, UINT_PTR, DWORD_PTR) {
    if (msg == WM_NCHITTEST) return HTTRANSPARENT;
    if (msg == WM_NCDESTROY) RemoveWindowSubclass(hwnd, source_proc, subclass_id);
    return DefSubclassProc(hwnd, msg, wp, lp);
}
struct Chrome {
    HWND host, window = nullptr;
    HDC dc = nullptr;
    HBITMAP bitmap = nullptr;
    void* bits = nullptr;
    HGDIOBJ previous = nullptr;
    int width = 0, height = 0;
    bool active = false, buffered = false, uploading = false, upload_pending = false;
    HRESULT failure = S_OK;
    X::Hosting::DesktopWindowXamlSource source{nullptr};
    X::Controls::Canvas canvas{nullptr};
    X::Controls::Image image{nullptr};
    X::Media::Imaging::WriteableBitmap raster{nullptr};
    explicit Chrome(HWND hwnd) : host(hwnd) {}
    ~Chrome() {
        active = false;
        if (window) RemovePropW(window, island_property);
        try { if (source) source.Close(); } catch (...) {}
        if (dc) { SelectObject(dc, previous); DeleteObject(bitmap); DeleteDC(dc); }
        if (IsWindow(host)) {
            EnumChildWindows(host, restore_controls, 0);
            RedrawWindow(host, nullptr, nullptr, RDW_INVALIDATE | RDW_ALLCHILDREN);
        }
        if (buffered) BufferedPaintUnInit();
    }
    void place() {
        if (!window || !canvas) return;
        UINT dpi = GetDpiForWindow(host); double scale = 96.0 / (dpi ? dpi : 96);
        canvas.Width(width * scale); canvas.Height(height * scale);
        image.Width(width * scale); image.Height(height * scale);
        if (!SetWindowPos(window, HWND_BOTTOM, 0, 0, width, height, SWP_NOACTIVATE | SWP_SHOWWINDOW))
            winrt::throw_hresult(last_error());
    }
    void size() {
        RECT r; if (!GetClientRect(host, &r)) winrt::throw_hresult(last_error());
        if (r.right <= 0 || r.bottom <= 0) {
            if (dc) return;
            r.right = r.bottom = 1;
        }
        if (dc && width == r.right && height == r.bottom) { place(); return; }
        HDC next = CreateCompatibleDC(nullptr); if (!next) winrt::throw_hresult(last_error());
        BITMAPINFO info{}; info.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
        info.bmiHeader.biWidth = r.right; info.bmiHeader.biHeight = -r.bottom;
        info.bmiHeader.biPlanes = 1; info.bmiHeader.biBitCount = 32; info.bmiHeader.biCompression = BI_RGB;
        void* next_bits = nullptr;
        HBITMAP next_bitmap = CreateDIBSection(next, &info, DIB_RGB_COLORS, &next_bits, nullptr, 0);
        if (!next_bitmap) { DeleteDC(next); winrt::throw_hresult(last_error()); }
        auto selected = SelectObject(next, next_bitmap);
        if (!selected || selected == HGDI_ERROR) { DeleteObject(next_bitmap); DeleteDC(next); winrt::throw_hresult(E_FAIL); }
        ZeroMemory(next_bits, static_cast<size_t>(r.right) * r.bottom * 4);
        if (dc) { SelectObject(dc, previous); DeleteObject(bitmap); DeleteDC(dc); }
        dc = next; bitmap = next_bitmap; bits = next_bits; previous = selected; width = r.right; height = r.bottom;
        if (image) { raster = X::Media::Imaging::WriteableBitmap(width, height); image.Source(raster); }
        place(); InvalidateRect(host, nullptr, FALSE);
    }
    struct Mask { HWND host; BYTE* pixels; int width, height; };
    static BOOL CALLBACK mask_pane(HWND hwnd, LPARAM data) {
        wchar_t name[64]; GetClassNameW(hwnd, name, ARRAYSIZE(name));
        if (wcscmp(name, L"noctty.win32") != 0 || !IsWindowVisible(hwnd)) return TRUE;
        auto mask = reinterpret_cast<Mask*>(data); RECT r;
        if (!GetWindowRect(hwnd, &r)) return TRUE;
        MapWindowPoints(nullptr, mask->host, reinterpret_cast<POINT*>(&r), 2);
        if (r.left < 0) r.left = 0; if (r.top < 0) r.top = 0;
        if (r.right > mask->width) r.right = mask->width; if (r.bottom > mask->height) r.bottom = mask->height;
        if (r.right <= r.left || r.bottom <= r.top) return TRUE;
        for (int y = r.top; y < r.bottom; ++y)
            ZeroMemory(mask->pixels + (static_cast<size_t>(y) * mask->width + r.left) * 4, static_cast<size_t>(r.right - r.left) * 4);
        return TRUE;
    }
    void enable() {
        if (!(GetWindowLongPtrW(host, GWL_EXSTYLE) & WS_EX_NOREDIRECTIONBITMAP))
            winrt::throw_hresult(HRESULT_FROM_WIN32(ERROR_RESTART_APPLICATION));
        HWND previous_focus = GetFocus();
        ensure_xaml();
        winrt::check_hresult(BufferedPaintInit()); buffered = true;
        size();
        source = X::Hosting::DesktopWindowXamlSource();
        auto native = source.as<IDesktopWindowXamlSourceNative>();
        winrt::check_hresult(native->AttachToWindow(host));
        winrt::check_hresult(native->get_WindowHandle(&window));
        if (!SetPropW(window, island_property, this)) winrt::throw_hresult(last_error());
        if (!SetWindowSubclass(window, source_proc, subclass_id, 0)) winrt::throw_hresult(last_error());
        canvas = X::Controls::Canvas(); image = X::Controls::Image();
        canvas.IsHitTestVisible(false); image.Stretch(X::Media::Stretch::Fill);
        X::Controls::Canvas::SetZIndex(image, 1);
        X::Automation::AutomationProperties::SetAccessibilityView(canvas, X::Automation::Peers::AccessibilityView::Raw);
        X::Automation::AutomationProperties::SetAccessibilityView(image, X::Automation::Peers::AccessibilityView::Raw);
        raster = X::Media::Imaging::WriteableBitmap(width, height); image.Source(raster);
        canvas.Children().Append(image); source.Content(canvas);
        winrt::check_hresult(transparent_background(true));
        active = true;
        EnumChildWindows(host, layer_controls, 0);
        place(); InvalidateRect(host, nullptr, FALSE);
        HWND focus = GetFocus(); wchar_t focus_class[128]{};
        if (focus) GetClassNameW(focus, focus_class, ARRAYSIZE(focus_class));
        if (previous_focus && IsWindow(previous_focus) && IsChild(host, focus) && wcsncmp(focus_class, L"Windows.UI.", 11) == 0)
            SetFocus(previous_focus);
    }
    void present() {
        if (!raster) return;
        if (uploading) { upload_pending = true; return; }
        uploading = true;
        struct Reset {
            Chrome& owner;
            ~Reset() {
                owner.uploading = false;
                if (!owner.upload_pending) return;
                owner.upload_pending = false;
                auto host = static_cast<Host*>(GetPropW(owner.host, host_property));
                if (host && host->chrome.get() == &owner) queue_configuration(owner.host, *host);
            }
        } reset{*this};
        GdiFlush();
        BYTE* destination = nullptr;
        auto target = raster; int raster_width = width, raster_height = height;
        auto buffer = target.PixelBuffer();
        winrt::check_hresult(buffer.as<IBufferByteAccess>()->Buffer(&destination));
        if (target != raster || raster_width != width || raster_height != height) { upload_pending = true; return; }
        size_t length = static_cast<size_t>(width) * height * 4;
        if (buffer.Capacity() < length) winrt::throw_hresult(E_BOUNDS);
        CopyMemory(destination, bits, length);
        // Chrome must not become part of the backdrop sampled by the panes.
        Mask mask{host, destination, width, height};
        EnumChildWindows(host, mask_pane, reinterpret_cast<LPARAM>(&mask));
        target.Invalidate(); place();
    }
};
extern "C" bool noctty_acrylic_preserve_child(HWND child) {
    auto host = static_cast<Host*>(GetPropW(GetAncestor(child, GA_ROOT), host_property));
    return host && host->chrome && host->chrome->active && layer_control(child);
}
extern "C" HDC noctty_acrylic_begin_chrome(HWND hwnd, HDC fallback) {
    auto host = static_cast<Host*>(GetPropW(hwnd, host_property));
    if (!host || !host->chrome || !host->chrome->active) return fallback;
    auto chrome = host->chrome;
    try {
        chrome->size();
        auto current = static_cast<Host*>(GetPropW(hwnd, host_property));
        return current == host && current->chrome == chrome ? chrome->dc : fallback;
    } catch (...) {
        chrome->failure = winrt::to_hresult();
        auto current = static_cast<Host*>(GetPropW(hwnd, host_property));
        if (current == host && current->chrome == chrome && !current->recovering) recover_later(hwnd, *current, chrome->failure);
        return fallback;
    }
}
extern "C" HRESULT noctty_acrylic_end_chrome(HWND hwnd) {
    auto host = static_cast<Host*>(GetPropW(hwnd, host_property));
    if (!host || !host->chrome || !host->chrome->active) return S_OK;
    if (FAILED(host->chrome->failure)) {
        if (!host->recovering) recover_later(hwnd, *host, host->chrome->failure);
        return host->chrome->failure;
    }
    auto chrome = host->chrome;
    try { chrome->present(); return S_OK; } catch (...) {
        chrome->failure = winrt::to_hresult();
        host = static_cast<Host*>(GetPropW(hwnd, host_property));
        if (host && host->chrome == chrome) recover_later(hwnd, *host, chrome->failure);
        return chrome->failure;
    }
}
extern "C" bool noctty_acrylic_composes_host(HWND hwnd) {
    return (GetWindowLongPtrW(GetAncestor(hwnd, GA_ROOT), GWL_EXSTYLE) & WS_EX_NOREDIRECTIONBITMAP) != 0;
}

struct Pane {
    HWND window;
    HDC dc;
    HGLRC gl;
    UINT64 revision = 0;
    UINT64 material_revision = 0;
    RECT placed{};
    bool placed_valid = false, placed_shown = false, closing = false;
    UINT placed_dpi = 0;
    X::Controls::Canvas canvas{nullptr};
    X::Controls::Grid root{nullptr};
    X::Controls::SwapChainPanel panel{nullptr};
    X::Media::AcrylicBrush brush{nullptr};
    Frame frame;
    explicit Pane(HWND hwnd) : window(hwnd), dc(gl_loaded ? wglGetCurrentDC() : nullptr), gl(gl_loaded ? wglGetCurrentContext() : nullptr) {}
    void make_current() {
        if (wglGetCurrentContext() != gl || wglGetCurrentDC() != dc)
            if (!wglMakeCurrent(dc, gl)) winrt::throw_hresult(last_error());
    }
    HRESULT close() noexcept {
        if (closing) return S_OK;
        closing = true;
        auto old_dc = gl_loaded ? wglGetCurrentDC() : nullptr;
        auto old_gl = gl_loaded ? wglGetCurrentContext() : nullptr;
        bool current = gl_loaded && (old_gl == gl || wglMakeCurrent(dc, gl));
        HRESULT hr = !gl_loaded ? S_OK : current ? frame.reset() : last_error();
        try {
            if (panel) panel.as<ISwapChainPanelNative>()->SetSwapChain(nullptr);
            UINT32 index = 0;
            if (canvas && root && canvas.Children().IndexOf(root, index)) canvas.Children().RemoveAt(index);
        } catch (...) { hr = winrt::to_hresult(); }
        if (current && old_gl != gl && !wglMakeCurrent(old_dc, old_gl)) hr = HRESULT_FROM_WIN32(GetLastError());
        // A context that cannot be bound cannot safely unregister its GL
        // objects. Keep their driver handles until process cleanup instead.
        return hr;
    }
    ~Pane() {
        if (!closing && (frame.interop || canvas)) close();
    }
    void layout() {
        if (closing) winrt::throw_hresult(E_ABORT);
        if (!root) return;
        RECT r; if (!GetClientRect(window, &r)) return;
        POINT p{0, 0}; MapWindowPoints(window, GetParent(window), &p, 1);
        bool shown = IsWindowVisible(window) != 0;
        RECT next{p.x, p.y, p.x + r.right, p.y + r.bottom};
        UINT dpi = GetDpiForWindow(window);
        if (placed_valid && EqualRect(&placed, &next) && shown == placed_shown && dpi == placed_dpi) return;
        double scale = 96.0 / (dpi ? dpi : 96);
        X::Controls::Canvas::SetLeft(root, p.x * scale); X::Controls::Canvas::SetTop(root, p.y * scale);
        root.Width(r.right * scale); root.Height(r.bottom * scale);
        root.Visibility(shown ? X::Visibility::Visible : X::Visibility::Collapsed);
        placed = next; placed_valid = true; placed_shown = shown; placed_dpi = dpi;
        auto host = static_cast<Host*>(GetPropW(GetAncestor(window, GA_ROOT), host_property));
        auto chrome = host ? host->chrome : nullptr;
        if (chrome) chrome->present();
    }
    void initialize(const Host& host, UINT width, UINT height) {
        canvas = host.chrome->canvas;
        root = X::Controls::Grid(); panel = X::Controls::SwapChainPanel(); brush = X::Media::AcrylicBrush();
        brush.BackgroundSource(X::Media::AcrylicBackgroundSource::Backdrop);
        root.Children().Append(panel); root.IsHitTestVisible(false);
        X::Automation::AutomationProperties::SetAccessibilityView(root, X::Automation::Peers::AccessibilityView::Raw);
        X::Automation::AutomationProperties::SetAccessibilityView(panel, X::Automation::Peers::AccessibilityView::Raw);
        canvas.Children().Append(root);
        update(host); layout();
        if (closing) winrt::throw_hresult(E_ABORT);
        make_current(); frame.initialize(panel, width, height);
    }
    void update(const Host& host) {
        if (!brush || revision == host.revision) return;
        winrt::Windows::UI::Color color{255, static_cast<BYTE>(host.color), static_cast<BYTE>(host.color >> 8), static_cast<BYTE>(host.color >> 16)};
        brush.FallbackColor(color); brush.TintColor(color); brush.TintOpacity(host.tint);
        brush.TintLuminosityOpacity(host.luminosity);
        if (host.enabled) root.Background(brush);
        else root.Background(X::Media::SolidColorBrush(winrt::Windows::UI::Color{0, 0, 0, 0}));
        root.RequestedTheme(host.dark ? X::ElementTheme::Dark : X::ElementTheme::Light);
        revision = host.revision;
    }
};
using PaneOwner = std::shared_ptr<Pane>;
static PaneOwner get_pane(HWND hwnd) noexcept {
    auto owner = static_cast<PaneOwner*>(GetPropW(hwnd, pane_property));
    return owner ? *owner : nullptr;
}
extern "C" HRESULT noctty_acrylic_release_pane(HWND hwnd);
static LRESULT CALLBACK pane_proc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp, UINT_PTR, DWORD_PTR) {
    if (msg == WM_NCDESTROY) noctty_acrylic_release_pane(hwnd);
    else if (msg == WM_WINDOWPOSCHANGED || msg == WM_SHOWWINDOW) {
        LRESULT result = DefSubclassProc(hwnd, msg, wp, lp);
        if (auto current = get_pane(hwnd)) try { current->layout(); } catch (...) {
            auto root = GetAncestor(hwnd, GA_ROOT);
            if (auto host = static_cast<Host*>(GetPropW(root, host_property))) recover_later(root, *host, winrt::to_hresult());
        }
        return result;
    }
    return DefSubclassProc(hwnd, msg, wp, lp);
}
extern "C" HRESULT noctty_acrylic_release_pane(HWND hwnd) {
    auto owner = static_cast<PaneOwner*>(RemovePropW(hwnd, pane_property));
    if (!owner) return S_OK;
    auto pane = *owner; delete owner;
    RemoveWindowSubclass(hwnd, pane_proc, subclass_id);
    return pane->close();
}
static BOOL CALLBACK release_child(HWND hwnd, LPARAM) { noctty_acrylic_release_pane(hwnd); return TRUE; }
static void close_composition(HWND hwnd) {
    EnumChildWindows(hwnd, release_child, 0);
    if (auto host = static_cast<Host*>(GetPropW(hwnd, host_property))) {
        auto chrome = std::move(host->chrome); chrome.reset();
    }
}
static void recover_later(HWND hwnd, Host& host, HRESULT error) noexcept {
    host.failure = error; host.recovering = true;
    SetTimer(hwnd, recovery_timer, host.retry_delay, nullptr);
    host.retry_delay = host.retry_delay < 1000 ? host.retry_delay * 2 : 2000;
}
static void configure_host(HWND hwnd) noexcept {
    auto host = static_cast<Host*>(GetPropW(hwnd, host_property));
    if (!host) return;
    host->queued = false;
    if (FAILED(host->failure) || host->configuring) return;
    host->configuring = true;
    struct Configuration {
        HWND window; Host* identity;
        ~Configuration() {
            auto current = static_cast<Host*>(GetPropW(window, host_property));
            if (current == identity) {
                current->configuring = false;
                if (!current->chrome && SUCCEEDED(current->failure)) queue_configuration(window, *current);
            }
        }
    } configuration{hwnd, host};
    if (host->recovering) {
        // This message runs after the renderer has released its lock.
        EnumChildWindows(hwnd, release_child, 0);
        host = static_cast<Host*>(GetPropW(hwnd, host_property));
        if (!host) return;
        if (host->chrome && FAILED(host->chrome->failure)) {
            auto chrome = std::move(host->chrome); chrome.reset();
            host = static_cast<Host*>(GetPropW(hwnd, host_property));
            if (!host) return;
        }
        host->recovering = false;
    }
    if (!host->chrome) {
        UINT64 expected = host->revision;
        try {
            ensure_xaml();
            host = static_cast<Host*>(GetPropW(hwnd, host_property));
            if (!host) return;
            if (host->revision != expected) { queue_configuration(hwnd, *host); return; }
            auto chrome = std::make_shared<Chrome>(hwnd);
            chrome->enable();
            host = static_cast<Host*>(GetPropW(hwnd, host_property));
            if (!host) return;
            if (host->revision != expected) { queue_configuration(hwnd, *host); return; }
            host->chrome = std::move(chrome);
        } catch (...) {
            HRESULT hr = winrt::to_hresult();
            host = static_cast<Host*>(GetPropW(hwnd, host_property));
            if (!host) return;
            close_composition(hwnd);
            if (auto current = static_cast<Host*>(GetPropW(hwnd, host_property))) recover_later(hwnd, *current, hr);
        }
    }
    int backdrop = 1;
    DwmSetWindowAttribute(hwnd, 38, &backdrop, sizeof(backdrop));
    RedrawWindow(hwnd, nullptr, nullptr, RDW_INVALIDATE | RDW_ALLCHILDREN);
}
static LRESULT CALLBACK host_proc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp, UINT_PTR, DWORD_PTR) {
    if (configure_message && msg == configure_message) { configure_host(hwnd); return 0; }
    if (msg == WM_TIMER && wp == recovery_timer) {
        KillTimer(hwnd, recovery_timer);
        if (auto host = static_cast<Host*>(GetPropW(hwnd, host_property))) {
            if (FAILED(host->failure)) { host->failure = S_OK; queue_configuration(hwnd, *host); }
        }
        return 0;
    }
    if (msg == WM_NCDESTROY) {
        KillTimer(hwnd, recovery_timer);
        auto host = static_cast<Host*>(RemovePropW(hwnd, host_property));
        EnumChildWindows(hwnd, release_child, 0);
        if (host) delete host;
        RemoveWindowSubclass(hwnd, host_proc, subclass_id);
    }
    return DefSubclassProc(hwnd, msg, wp, lp);
}
extern "C" HRESULT noctty_acrylic_apply(HWND hwnd, bool enabled, bool dark, UINT32 color, float tint, float luminosity) {
    auto host = static_cast<Host*>(GetPropW(hwnd, host_property));
    bool composed = (GetWindowLongPtrW(hwnd, GWL_EXSTYLE) & WS_EX_NOREDIRECTIONBITMAP) != 0;
    if (!composed) {
        if (!enabled) return S_OK;
        return probe_checked && FAILED(probe_result) ? probe_result : HRESULT_FROM_WIN32(ERROR_RESTART_APPLICATION);
    }
    if (!host) {
        host = new(std::nothrow) Host{}; if (!host) return E_OUTOFMEMORY;
        if (!SetPropW(hwnd, host_property, host)) { delete host; return E_FAIL; }
        if (!SetWindowSubclass(hwnd, host_proc, subclass_id, 0)) { RemovePropW(hwnd, host_property); delete host; return E_FAIL; }
    }
    bool recover = host->recovering || FAILED(host->failure);
    KillTimer(hwnd, recovery_timer);
    *host = {enabled, dark, color, tint, luminosity, ++revision, host->chrome, S_OK, host->queued, false, 250, recover, host->configuring};
    int backdrop = 1;
    DwmSetWindowAttribute(hwnd, 38, &backdrop, sizeof(backdrop));
    return queue_configuration(hwnd, *host);
}
extern "C" HRESULT noctty_acrylic_present(HWND hwnd, bool vsync) {
    // XAML activation can pump a nested paint before its first frame is ready.
    if (presenting) return noctty_acrylic_composes_host(hwnd) ? 0x087a0007 : S_FALSE;
    struct Guard { Guard() { presenting = true; } ~Guard() { presenting = false; } } guard;
    auto host = static_cast<Host*>(GetPropW(GetAncestor(hwnd, GA_ROOT), host_property));
    if (!host) return noctty_acrylic_composes_host(hwnd) ? E_FAIL : S_FALSE;
    if (FAILED(host->failure) && !host->reported) { host->reported = true; return host->failure; }
    if (FAILED(host->failure) || host->recovering) return 0x087a0007;
    if (!host->chrome) { queue_configuration(GetAncestor(hwnd, GA_ROOT), *host); return 0x087a0007; }
    const Host config = *host;
    auto pane = get_pane(hwnd);
    RECT r; if (!GetClientRect(hwnd, &r) || r.right <= 0 || r.bottom <= 0) return 0x087a0007;
    struct Context {
        HDC dc; HGLRC gl;
        Context() : dc(gl_loaded ? wglGetCurrentDC() : nullptr), gl(gl_loaded ? wglGetCurrentContext() : nullptr) {}
        ~Context() { if (gl_loaded && gl && (wglGetCurrentContext() != gl || wglGetCurrentDC() != dc)) wglMakeCurrent(dc, gl); }
    } context;
    try {
        ensure_gl();
        if (!pane) {
            pane = std::make_shared<Pane>(hwnd);
            auto owner = std::make_unique<PaneOwner>(pane);
            if (!SetPropW(hwnd, pane_property, owner.get())) winrt::throw_hresult(E_FAIL);
            owner.release();
            if (!SetWindowSubclass(hwnd, pane_proc, subclass_id, 0)) {
                noctty_acrylic_release_pane(hwnd); winrt::throw_hresult(E_FAIL);
            }
            try { pane->initialize(config, r.right, r.bottom); }
            catch (...) { if (get_pane(hwnd) == pane) noctty_acrylic_release_pane(hwnd); throw; }
        }
        pane->update(config); pane->layout();
        host = static_cast<Host*>(GetPropW(GetAncestor(hwnd, GA_ROOT), host_property));
        if (pane->closing || get_pane(hwnd) != pane || !host || host->revision != config.revision) return 0x087a0007;
        pane->make_current(); pane->frame.resize(r.right, r.bottom);
        pane->frame.scale_for_dpi(GetDpiForWindow(hwnd));
        pane->make_current();
        winrt::check_hresult(config.chrome->failure);
        HRESULT hr = pane->frame.present(vsync); winrt::check_hresult(hr);
        host = static_cast<Host*>(GetPropW(GetAncestor(hwnd, GA_ROOT), host_property));
        if (!host || pane->closing || get_pane(hwnd) != pane) return 0x087a0007;
        if (hr == S_OK) { host->reported = false; host->retry_delay = 250; }
        if (hr == S_OK && pane->material_revision != config.revision) {
            int backdrop = 1;
            DwmSetWindowAttribute(GetAncestor(hwnd, GA_ROOT), 38, &backdrop, sizeof(backdrop));
            pane->material_revision = config.revision;
        }
        return hr;
    } catch (...) {
        HRESULT hr = winrt::to_hresult();
        host = static_cast<Host*>(GetPropW(GetAncestor(hwnd, GA_ROOT), host_property));
        bool report = !host || !host->reported;
        if (host) { host->reported = true; recover_later(GetAncestor(hwnd, GA_ROOT), *host, hr); }
        return report ? hr : 0x087a0007;
    }
}
extern "C" void noctty_acrylic_shutdown() {
    if (!manager) return;
    try { manager.Close(); } catch (...) {}
    manager = nullptr;
    if (apartment) { RoUninitialize(); apartment = false; }
}
