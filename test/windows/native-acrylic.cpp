#include <stdio.h>
#include "../../src/apprt/win32_acrylic.cpp"

static int wrong_context_calls = 0;
static BOOL WINAPI cannot_bind(HDC, HGLRC) { SetLastError(ERROR_INVALID_HANDLE); return FALSE; }
static BOOL WINAPI unregister_wrong(HANDLE, HANDLE) { ++wrong_context_calls; return TRUE; }
static BOOL WINAPI close_wrong(HANDLE) { ++wrong_context_calls; return TRUE; }
static void APIENTRY delete_wrong(GLsizei, const GLuint*) { ++wrong_context_calls; }
static void drain() {
    MSG message;
    while (PeekMessageW(&message, nullptr, 0, 0, PM_REMOVE)) { TranslateMessage(&message); DispatchMessageW(&message); }
}

struct Run { HDESK desktop; const wchar_t* helper; };
static DWORD WINAPI run(void* parameter) {
    auto& fixture = *static_cast<Run*>(parameter);
    if (!SetThreadDesktop(fixture.desktop)) return 1;
    WNDCLASSW type{}; type.lpfnWndProc = DefWindowProcW; type.hInstance = GetModuleHandleW(nullptr);
    type.style = CS_HREDRAW | CS_VREDRAW; type.lpszClassName = L"noctty.acrylic.test.host";
    if (!RegisterClassW(&type)) return 24;
    HWND host = CreateWindowExW(WS_EX_NOREDIRECTIONBITMAP, type.lpszClassName, L"", WS_OVERLAPPEDWINDOW,
        0, 0, 640, 480, nullptr, nullptr, GetModuleHandleW(nullptr), nullptr);
    HWND pane = CreateWindowExW(0, L"STATIC", L"", WS_CHILD,
        0, 40, 640, 400, host, nullptr, GetModuleHandleW(nullptr), nullptr);
    if (!host || !pane) return 2;
    if (FAILED(noctty_acrylic_apply(host, false, true, 0, 0, 0))) return 3;
    if (FAILED(noctty_acrylic_apply(host, true, true, 0x221b16, 0.3f, 0.7f))) return 4;
    auto settings = static_cast<Host*>(GetPropW(host, host_property));
    if (!settings || settings->tint != 0.3f || settings->luminosity != 0.7f) return 5;
    SendMessageW(host, WM_ACTIVATE, WA_INACTIVE, 0);
    if (!settings->enabled) return 6;
    drain();
    // The test exe has no helper DLL. A real pane must fail closed, cache that
    // failure, retain its host HWND, and allow normal teardown.
    HRESULT hr = noctty_acrylic_present(pane, false);
    printf("missing-helper=%08lx\n", static_cast<unsigned long>(hr));
    if (hr != HRESULT_FROM_WIN32(ERROR_MOD_NOT_FOUND)) return 7;
    if (noctty_acrylic_present(pane, false) <= 1 || !IsWindow(pane)) return 8;
    if (FAILED(noctty_acrylic_apply(host, false, true, 0, 0, 0))) return 9;
    drain();
    if (GetPropW(pane, pane_property)) return 10;

    ensure_gl();
    auto saved = gl_api;
    auto bad = std::make_shared<Pane>(pane);
    bad->gl = reinterpret_cast<HGLRC>(1); bad->dc = reinterpret_cast<HDC>(2);
    bad->frame.object = reinterpret_cast<HANDLE>(3); bad->frame.interop = reinterpret_cast<HANDLE>(4);
    bad->frame.renderbuffer = 5; bad->frame.framebuffer = 6;
    bad->frame.unreg = unregister_wrong; bad->frame.close = close_wrong;
    bad->frame.deleteR = bad->frame.deleteF = delete_wrong;
    gl_api.current = cannot_bind;
    SetPropW(pane, pane_property, new PaneOwner(bad));
    hr = noctty_acrylic_release_pane(pane);
    gl_api = saved;
    if (hr != HRESULT_FROM_WIN32(ERROR_INVALID_HANDLE) || wrong_context_calls != 0) return 12;
    gl_loaded = false; gl_api = {};
    delete new Pane(pane); // An empty pane must not require a loaded GL table.
    gl_api = saved; gl_loaded = true;
    if (FAILED(noctty_acrylic_apply(host, true, true, 0x221b16, 0, 0))) return 13;
    settings = static_cast<Host*>(GetPropW(host, host_property));
    wchar_t helper_path[32768]; GetModuleFileNameW(nullptr, helper_path, ARRAYSIZE(helper_path));
    auto slash = wcsrchr(helper_path, L'\\'); if (!slash) return 28;
    wcscpy_s(slash + 1, ARRAYSIZE(helper_path) - (slash + 1 - helper_path), L"TerminalThemeHelpers.dll");
    if (!CopyFileW(fixture.helper, helper_path, FALSE)) return 29;
    settings->chrome = std::make_shared<Chrome>(host); settings->chrome->enable();
    if (SendMessageW(settings->chrome->window, WM_NCHITTEST, 0, 0) != HTTRANSPARENT) return 34;
    if (!(GetWindowLongPtrW(host, GWL_EXSTYLE) & WS_EX_NOREDIRECTIONBITMAP)) {
        printf("chrome ex-style=%llx last-error=%lu\n", static_cast<unsigned long long>(GetWindowLongPtrW(host,GWL_EXSTYLE)),GetLastError());
        return 14;
    }
    HDC target = GetDC(host), memory = noctty_acrylic_begin_chrome(host, target);
    if (!memory || memory == target) return 15;
    auto bitmap = static_cast<HBITMAP>(GetCurrentObject(memory, OBJ_BITMAP));
    DIBSECTION image{};
    if (!GetObjectW(bitmap, sizeof(image), &image) || !image.dsBm.bmBits) return 16;
    static_cast<UINT32*>(image.dsBm.bmBits)[0] = 0xff223344;
    if (FAILED(noctty_acrylic_end_chrome(host))) return 17;
    BYTE* uploaded = nullptr;
    settings->chrome->raster.PixelBuffer().as<IBufferByteAccess>()->Buffer(&uploaded);
    if (!uploaded || reinterpret_cast<UINT32*>(uploaded)[0] != 0xff223344) return 26;
    WNDCLASSW terminal{}; terminal.lpfnWndProc = DefWindowProcW;
    terminal.hInstance = GetModuleHandleW(nullptr); terminal.lpszClassName = L"noctty.win32";
    if (!RegisterClassW(&terminal)) return 27;
    HWND masked = CreateWindowExW(0, terminal.lpszClassName, L"", WS_CHILD | WS_VISIBLE,
        20, 100, 100, 100, host, nullptr, terminal.hInstance, nullptr);
    if (!masked) return 30;
    // A hidden parent still makes IsWindowVisible false. Show the fixture
    // on its private desktop to exercise the actual pane mask.
    static_cast<UINT32*>(image.dsBm.bmBits)[120 * settings->chrome->width + 30] = 0xff667788;
    ShowWindow(host, SW_SHOWNOACTIVATE);
    if (FAILED(noctty_acrylic_end_chrome(host))) return 31;
    if (reinterpret_cast<UINT32*>(uploaded)[120 * settings->chrome->width + 30] != 0 ||
        static_cast<UINT32*>(image.dsBm.bmBits)[120 * settings->chrome->width + 30] != 0xff667788) return 32;
    DestroyWindow(masked);
    {
        Host material_config = *settings;
        material_config.tint = 0.3f; material_config.luminosity = 0.7f;
        auto material = std::make_shared<Pane>(pane);
        try { material->initialize(material_config, 64, 64); return 36; }
        catch (...) { if (winrt::to_hresult() != E_NOTIMPL) return 37; }
        if (!material->brush || material->brush.BackgroundSource() != X::Media::AcrylicBackgroundSource::Backdrop ||
            material->brush.TintOpacity() != static_cast<double>(material_config.tint) ||
            material->brush.TintLuminosityOpacity().Value() != static_cast<double>(material_config.luminosity)) return 38;
        material_config.enabled = false; ++material_config.revision;
        material->update(material_config);
        if (material->root.Background().as<X::Media::SolidColorBrush>().Color().A != 0) return 39;
        material_config.enabled = true; ++material_config.revision;
        material->update(material_config);
        if (!material->root.Background().try_as<X::Media::AcrylicBrush>()) return 40;
        material->close();
    }
    ReleaseDC(host, target);
    int retained_width = settings->chrome->width;
    ShowWindow(host, SW_MINIMIZE); settings->chrome->size();
    if (settings->chrome->dc != memory || settings->chrome->width != retained_width) return 41;
    ShowWindow(host, SW_RESTORE); settings->chrome->size();
    if (!noctty_acrylic_preserve_child(pane)) return 18;
    if (FAILED(noctty_acrylic_apply(host, false, true, 0, 0, 0))) return 19;
    drain();
    if (!(GetWindowLongPtrW(host, GWL_EXSTYLE) & WS_EX_NOREDIRECTIONBITMAP) || !settings->chrome) return 22;
    settings->chrome->failure = E_FAIL;
    if (noctty_acrylic_end_chrome(host) != E_FAIL || !settings->recovering || settings->failure != E_FAIL) return 35;
    settings->chrome->failure = S_OK;
    KillTimer(host, recovery_timer);
    settings->failure = S_OK; settings->recovering = false;
    auto stale = std::make_shared<Pane>(pane); SetPropW(pane, pane_property, new PaneOwner(stale));
    recover_later(host, *settings, E_FAIL);
    SendMessageW(host, WM_TIMER, recovery_timer, 0);
    drain();
    if (FAILED(settings->failure) || settings->recovering || GetPropW(pane, pane_property) || !settings->chrome) return 25;
    auto chrome = std::move(settings->chrome); chrome.reset();
    if (GetWindowLongPtrW(pane, GWL_EXSTYLE) & WS_EX_LAYERED) return 23;
    DestroyWindow(host); noctty_acrylic_shutdown();
    printf("PASS settings, inactivity, missing helper, context-safe teardown, chrome DIB, recovery and child-style restoration\n");
    return 0;
}
int wmain(int argc, wchar_t** argv) {
    if (argc != 2) return 33;
    wchar_t name[80]; swprintf_s(name, L"noctty-acrylic-%lu", GetCurrentProcessId());
    HDESK desktop = CreateDesktopW(name, nullptr, nullptr, 0, GENERIC_ALL, nullptr);
    if (!desktop) return 20;
    Run fixture{desktop, argv[1]};
    HANDLE thread = CreateThread(nullptr, 0, run, &fixture, 0, nullptr);
    if (!thread || WaitForSingleObject(thread, 30000) != WAIT_OBJECT_0) return 21;
    DWORD code = 22; GetExitCodeThread(thread, &code); CloseHandle(thread); CloseDesktop(desktop);
    return static_cast<int>(code);
}
