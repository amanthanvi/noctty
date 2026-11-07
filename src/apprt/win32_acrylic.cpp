// Hosts Microsoft's DesktopAcrylicController on an OS composition target.
// The material and its system-policy handling stay in Windows App SDK.
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <commctrl.h>
#include <appmodel.h>
#include <roapi.h>
#include <windows.foundation.h>
#include <windows.system.h>
#include <windows.ui.composition.h>
#include <windows.ui.composition.desktop.h>
#include <windows.ui.composition.interop.h>
#include <DispatcherQueue.h>
#include <wrl/client.h>
#include "win32_acrylic_interfaces.h"

using Microsoft::WRL::ComPtr;
namespace C = ABI::Windows::UI::Composition;
namespace F = ABI::Windows::Foundation;
namespace S = ABI::Windows::System;

static const wchar_t property_name[] = L"noctty.microsoft.acrylic";
static const UINT_PTR subclass_id = 0x4e414352;

struct Runtime {
    HMODULE bootstrap = nullptr;
    HRESULT (WINAPI* initialize)(RO_INIT_TYPE) = nullptr;
    void (WINAPI* uninitialize)() = nullptr;
    HRESULT (WINAPI* activate)(HSTRING, IInspectable**) = nullptr;
    HRESULT (WINAPI* factory)(HSTRING, REFIID, void**) = nullptr;
    HRESULT (WINAPI* string_create)(PCNZWCH, UINT32, HSTRING*) = nullptr;
    HRESULT (WINAPI* string_delete)(HSTRING) = nullptr;
    void (WINAPI* bootstrap_shutdown)() = nullptr;
    HRESULT (WINAPI* create_queue)(DispatcherQueueOptions, S::IDispatcherQueueController**) = nullptr;
    ComPtr<S::IDispatcherQueueController> queue;
    bool initialized = false;
};
// The window owner calls every entry point on its UI thread.
static Runtime runtime;

struct String {
    HSTRING value = nullptr;
    ~String() { if (value) runtime.string_delete(value); }
    HRESULT set(const wchar_t* text) {
        return runtime.string_create(text, static_cast<UINT32>(wcslen(text)), &value);
    }
};

static HRESULT activate(const wchar_t* name, IInspectable** out) {
    String text;
    HRESULT hr = text.set(name);
    return FAILED(hr) ? hr : runtime.activate(text.value, out);
}

static HRESULT ensure_runtime() {
    if (runtime.initialized) return S_OK;
    HMODULE combase = LoadLibraryExW(L"combase.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32);
    if (!combase) return HRESULT_FROM_WIN32(GetLastError());
#define RESOLVE(field, name) runtime.field = reinterpret_cast<decltype(runtime.field)>(GetProcAddress(combase, name)); \
    if (!runtime.field) { FreeLibrary(combase); return HRESULT_FROM_WIN32(ERROR_PROC_NOT_FOUND); }
    RESOLVE(initialize, "RoInitialize");
    RESOLVE(uninitialize, "RoUninitialize");
    RESOLVE(activate, "RoActivateInstance");
    RESOLVE(factory, "RoGetActivationFactory");
    RESOLVE(string_create, "WindowsCreateString");
    RESOLVE(string_delete, "WindowsDeleteString");
#undef RESOLVE
    HMODULE pinned;
    if (!GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_PIN | GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS,
        reinterpret_cast<LPCWSTR>(combase), &pinned)) {
        DWORD error = GetLastError(); FreeLibrary(combase); return HRESULT_FROM_WIN32(error);
    }
    FreeLibrary(combase);
    auto path = static_cast<wchar_t*>(HeapAlloc(GetProcessHeap(), 0, 32768 * sizeof(wchar_t)));
    if (!path) return E_OUTOFMEMORY;
    DWORD length = GetModuleFileNameW(nullptr, path, 32768);
    auto slash = length && length < 32768 ? wcsrchr(path, L'\\') : nullptr;
    if (!slash || static_cast<size_t>(slash - path) + 64 >= 32768) {
        HeapFree(GetProcessHeap(), 0, path); return HRESULT_FROM_WIN32(ERROR_BAD_PATHNAME);
    }
    wcscpy_s(slash + 1, 32768 - (slash + 1 - path), L"Microsoft.WindowsAppRuntime.Bootstrap.dll");
    HMODULE bootstrap = LoadLibraryExW(path, nullptr, LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_SYSTEM32);
    DWORD error = GetLastError();
    HeapFree(GetProcessHeap(), 0, path);
    if (!bootstrap) return HRESULT_FROM_WIN32(error);
    using BootstrapInitialize = HRESULT (WINAPI*)(UINT32, PCWSTR, PACKAGE_VERSION, UINT32);
    auto initialize = reinterpret_cast<BootstrapInitialize>(GetProcAddress(bootstrap, "MddBootstrapInitialize2"));
    auto shutdown = reinterpret_cast<void (WINAPI*)()>(GetProcAddress(bootstrap, "MddBootstrapShutdown"));
    if (!initialize || !shutdown) { FreeLibrary(bootstrap); return HRESULT_FROM_WIN32(ERROR_PROC_NOT_FOUND); }
    PACKAGE_VERSION minimum{};
    // No installation or error dialog. Only this process joins the runtime graph.
    HRESULT hr = initialize(0x00010008, nullptr, minimum, 0);
    if (FAILED(hr)) hr = initialize(0x00020000, nullptr, minimum, 0);
    if (FAILED(hr)) { FreeLibrary(bootstrap); return hr; }
    hr = runtime.initialize(RO_INIT_SINGLETHREADED);
    if (FAILED(hr)) { shutdown(); FreeLibrary(bootstrap); return hr; }
    String name;
    hr = name.set(RuntimeClass_Windows_System_DispatcherQueue);
    ComPtr<S::IDispatcherQueueStatics> statics;
    if (SUCCEEDED(hr)) hr = runtime.factory(name.value, IID_PPV_ARGS(&statics));
    ComPtr<S::IDispatcherQueue> current;
    if (SUCCEEDED(hr)) hr = statics->GetForCurrentThread(&current);
    if (SUCCEEDED(hr) && !current) {
        DispatcherQueueOptions options{sizeof(options), DQTYPE_THREAD_CURRENT, DQTAT_COM_NONE};
        HMODULE messaging = LoadLibraryExW(L"CoreMessaging.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32);
        if (messaging) {
            runtime.create_queue = reinterpret_cast<decltype(runtime.create_queue)>(
                GetProcAddress(messaging, "CreateDispatcherQueueController"));
            HMODULE messaging_pinned;
            if (!runtime.create_queue || !GetModuleHandleExW(
                GET_MODULE_HANDLE_EX_FLAG_PIN | GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS,
                reinterpret_cast<LPCWSTR>(messaging), &messaging_pinned)) {
                hr = HRESULT_FROM_WIN32(ERROR_PROC_NOT_FOUND);
            } else hr = runtime.create_queue(options, &runtime.queue);
            FreeLibrary(messaging);
        } else hr = HRESULT_FROM_WIN32(GetLastError());
    }
    if (FAILED(hr)) {
        current.Reset();
        statics.Reset();
        runtime.queue.Reset();
        runtime.uninitialize();
        shutdown();
        FreeLibrary(bootstrap);
        return hr;
    }
    runtime.bootstrap = bootstrap;
    runtime.bootstrap_shutdown = shutdown;
    runtime.initialized = true;
    return S_OK;
}

struct Acrylic {
    ComPtr<C::ICompositor> compositor;
    ComPtr<C::ICompositionTarget> target;
    ComPtr<AcrylicProperties> properties;
    ComPtr<BackdropControllerTargets> controller;
    ComPtr<BackdropConfiguration> configuration;
};

static void release_acrylic(Acrylic* value) {
    ComPtr<F::IClosable> close;
    if (value->controller && SUCCEEDED(value->controller.As(&close))) close->Close();
    close.Reset();
    if (value->target && SUCCEEDED(value->target.As(&close))) close->Close();
    value->~Acrylic();
    HeapFree(GetProcessHeap(), 0, value);
}

static LRESULT CALLBACK acrylic_proc(HWND hwnd, UINT message, WPARAM wp, LPARAM lp,
    UINT_PTR, DWORD_PTR reference) {
    if (message == WM_NCDESTROY) {
        RemoveWindowSubclass(hwnd, acrylic_proc, subclass_id);
        RemovePropW(hwnd, property_name);
        release_acrylic(reinterpret_cast<Acrylic*>(reference));
    }
    return DefSubclassProc(hwnd, message, wp, lp);
}

static void remove_acrylic(HWND hwnd) {
    auto value = static_cast<Acrylic*>(RemovePropW(hwnd, property_name));
    if (value) {
        RemoveWindowSubclass(hwnd, acrylic_proc, subclass_id);
        release_acrylic(value);
    }
}

extern "C" HRESULT noctty_acrylic_apply(HWND hwnd, bool enabled, bool dark,
    UINT32 color, float tint, float luminosity) {
    if (!enabled) { remove_acrylic(hwnd); return S_OK; }
    HRESULT hr = ensure_runtime();
    if (FAILED(hr)) return hr;
    auto existing = static_cast<Acrylic*>(GetPropW(hwnd, property_name));
    Acrylic* value = existing;
    if (!value) {
        void* memory = HeapAlloc(GetProcessHeap(), 0, sizeof(Acrylic));
        if (!memory) return E_OUTOFMEMORY;
        value = new (memory) Acrylic{};
        ComPtr<IInspectable> object;
        hr = activate(RuntimeClass_Windows_UI_Composition_Compositor, &object);
        if (SUCCEEDED(hr)) hr = object.As(&value->compositor);
        ComPtr<C::Desktop::ICompositorDesktopInterop> desktop;
        if (SUCCEEDED(hr)) hr = object.As(&desktop);
        ComPtr<C::Desktop::IDesktopWindowTarget> target;
        if (SUCCEEDED(hr)) hr = desktop->CreateDesktopWindowTarget(hwnd, FALSE, &target);
        if (SUCCEEDED(hr)) hr = target.As(&value->target);
        ComPtr<C::IContainerVisual> root;
        if (SUCCEEDED(hr)) hr = value->compositor->CreateContainerVisual(&root);
        ComPtr<C::IVisual> visual;
        if (SUCCEEDED(hr)) hr = root.As(&visual);
        if (SUCCEEDED(hr)) hr = value->target->put_Root(visual.Get());
        object.Reset();
        if (SUCCEEDED(hr)) hr = activate(L"Microsoft.UI.Composition.SystemBackdrops.DesktopAcrylicController", &object);
        if (SUCCEEDED(hr)) hr = object.As(&value->properties);
        if (SUCCEEDED(hr)) hr = object.As(&value->controller);
        ComPtr<BackdropController> attachment;
        if (SUCCEEDED(hr)) hr = object.As(&attachment);
        object.Reset();
        if (SUCCEEDED(hr)) hr = activate(L"Microsoft.UI.Composition.SystemBackdrops.SystemBackdropConfiguration", &object);
        if (SUCCEEDED(hr)) hr = object.As(&value->configuration);
        // Activation of the terminal never changes this material policy.
        if (SUCCEEDED(hr)) hr = value->configuration->put_IsInputActive(true);
        if (SUCCEEDED(hr)) hr = value->controller->SetSystemBackdropConfiguration(value->configuration.Get());
        boolean attached = false;
        if (SUCCEEDED(hr)) hr = attachment->SetTargetWithWindowId({reinterpret_cast<UINT64>(hwnd)}, value->target.Get(), &attached);
        if (SUCCEEDED(hr) && !attached) hr = E_NOTIMPL;
    }
    ABI::Windows::UI::Color background{255, static_cast<BYTE>(color), static_cast<BYTE>(color >> 8), static_cast<BYTE>(color >> 16)};
    if (SUCCEEDED(hr)) hr = value->configuration->put_Theme(dark ? 2 : 1);
    if (SUCCEEDED(hr)) hr = value->properties->put_FallbackColor(background);
    if (SUCCEEDED(hr)) hr = value->properties->put_TintColor(background);
    if (SUCCEEDED(hr)) hr = value->properties->put_TintOpacity(tint);
    if (SUCCEEDED(hr)) hr = value->properties->put_LuminosityOpacity(luminosity);
    if (SUCCEEDED(hr) && !existing && !SetPropW(hwnd, property_name, value)) hr = E_FAIL;
    if (SUCCEEDED(hr) && !existing && !SetWindowSubclass(hwnd, acrylic_proc, subclass_id,
        reinterpret_cast<DWORD_PTR>(value))) hr = E_FAIL;
    if (FAILED(hr)) {
        if (existing) remove_acrylic(hwnd);
        else { RemovePropW(hwnd, property_name); release_acrylic(value); }
    }
    return hr;
}

extern "C" void noctty_acrylic_shutdown() {
    if (!runtime.initialized) return;
    if (runtime.queue) {
        ComPtr<F::IAsyncAction> shutdown;
        if (SUCCEEDED(runtime.queue->ShutdownQueueAsync(&shutdown))) {
            ComPtr<F::IAsyncInfo> info;
            if (SUCCEEDED(shutdown.As(&info))) {
                ULONGLONG deadline = GetTickCount64() + 1000;
                AsyncStatus status = Started;
                bool quit = false;
                while (SUCCEEDED(info->get_Status(&status)) && status == Started && GetTickCount64() < deadline) {
                    MSG message;
                    while (GetTickCount64() < deadline && PeekMessageW(&message, nullptr, 0, 0, PM_REMOVE)) {
                        if (message.message == WM_QUIT) quit = true;
                        else { TranslateMessage(&message); DispatchMessageW(&message); }
                    }
                    MsgWaitForMultipleObjectsEx(0, nullptr, 10, QS_ALLINPUT, MWMO_INPUTAVAILABLE);
                }
                if (quit) PostQuitMessage(0);
            }
        }
        runtime.queue.Reset();
    }
    runtime.uninitialize();
    runtime.bootstrap_shutdown();
    // WinRT activation caches may retain runtime vtables until thread exit.
    // Keep the bootstrap module loaded for the remainder of this process.
    runtime.initialized = false;
}
