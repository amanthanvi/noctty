#include <stdio.h>
#include "../../src/apprt/win32_acrylic.cpp"

static DWORD WINAPI run(void* desktop) {
    if (!SetThreadDesktop(static_cast<HDESK>(desktop))) return 1;
    HWND hwnd = CreateWindowExW(0, L"STATIC", L"", WS_OVERLAPPEDWINDOW,
        0, 0, 640, 480, nullptr, nullptr, GetModuleHandleW(nullptr), nullptr);
    if (!hwnd) return 2;
    HRESULT hr = noctty_acrylic_apply(hwnd, true, true, 0x221b16, 0, 0);
    printf("apply=%08lx\n", static_cast<unsigned long>(hr));
    if (FAILED(hr)) { DestroyWindow(hwnd); return 3; }
    auto state = static_cast<Acrylic*>(GetPropW(hwnd, property_name));
    if (!state) return 4;
    boolean active = false;
    hr = state->configuration->get_IsInputActive(&active);
    if (FAILED(hr) || !active) return 5;
    SendMessageW(hwnd, WM_ACTIVATE, WA_INACTIVE, 0);
    hr = state->configuration->get_IsInputActive(&active);
    if (FAILED(hr) || !active) return 6;
    hr = noctty_acrylic_apply(hwnd, true, false, 0xffffff, 0.3f, 0.7f);
    if (FAILED(hr)) return 7;
    float tint = 0, luminosity = 0;
    if (FAILED(state->properties->get_TintOpacity(&tint))) return 8;
    if (FAILED(state->properties->get_LuminosityOpacity(&luminosity))) return 9;
    printf("inactive=%d tint=%f luminosity=%f\n", active, tint, luminosity);
    if (tint != 0.3f || luminosity != 0.7f) return 10;
    hr = noctty_acrylic_apply(hwnd, false, true, 0, 0, 0);
    if (FAILED(hr) || GetPropW(hwnd, property_name)) return 11;
    hr = noctty_acrylic_apply(hwnd, true, true, 0, 0, 0);
    if (FAILED(hr)) return 12;
    if (!DestroyWindow(hwnd)) return 13;
    noctty_acrylic_shutdown();
    printf("PASS real controller: attach, inactive config, properties, remove, recreate, shutdown\n");
    return 0;
}

int main() {
    wchar_t name[80];
    swprintf_s(name, L"noctty-ms-acrylic-%lu", GetCurrentProcessId());
    HDESK desktop = CreateDesktopW(name, nullptr, nullptr, 0, GENERIC_ALL, nullptr);
    if (!desktop) return 20;
    HANDLE thread = CreateThread(nullptr, 0, run, desktop, 0, nullptr);
    if (!thread) { CloseDesktop(desktop); return 21; }
    if (WaitForSingleObject(thread, 30000) != WAIT_OBJECT_0) return 22;
    DWORD code = 23;
    GetExitCodeThread(thread, &code);
    CloseHandle(thread);
    CloseDesktop(desktop);
    return static_cast<int>(code);
}
