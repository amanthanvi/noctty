#include <stdio.h>
#include <string>
#include <vector>
#include "../../src/apprt/win32_acrylic.cpp"

struct FindHost { DWORD pid; HWND window = nullptr; };
static BOOL CALLBACK find_host(HWND hwnd, LPARAM parameter) {
    auto state = reinterpret_cast<FindHost*>(parameter);
    DWORD pid; GetWindowThreadProcessId(hwnd, &pid);
    wchar_t name[128]; GetClassNameW(hwnd, name, ARRAYSIZE(name));
    if (pid == state->pid && wcscmp(name, L"noctty.win32.host") == 0) {
        state->window = hwnd; return FALSE;
    }
    return TRUE;
}
template<typename T> static bool read(HANDLE process, const void* base, size_t offset, T& value) {
    SIZE_T got = 0;
    return ReadProcessMemory(process, static_cast<const char*>(base) + offset, &value, sizeof(value), &got) && got == sizeof(value);
}
int wmain(int argc, wchar_t** argv) {
    if (argc != 3 && argc != 4) return 2;
    bool opaque = argc == 4 && wcscmp(argv[3], L"opaque") == 0;
    if (argc == 4 && !opaque) return 2;
    std::wstring folder = argv[1], output = argv[2];
    if (GetFileAttributesW((folder + L"\\noctty.portable").c_str()) == INVALID_FILE_ATTRIBUTES) return 9;
    CreateDirectoryW(output.c_str(), nullptr);
    auto local = output + L"\\local", roaming = output + L"\\roaming";
    CreateDirectoryW(local.c_str(), nullptr); CreateDirectoryW(roaming.c_str(), nullptr);
    SetEnvironmentVariableW(L"LOCALAPPDATA", local.c_str());
    SetEnvironmentVariableW(L"APPDATA", roaming.c_str());
    SetEnvironmentVariableW(L"GHOSTTY_RESOURCES_DIR", (folder + L"\\share\\ghostty").c_str());
    auto config = output + L"\\chrome.conf";
    FILE* file = nullptr; _wfopen_s(&file, config.c_str(), L"wb");
    if (!file) return 3;
    fprintf(file, "background-opacity = %s\n", opaque ? "1" : "0.65");
    fputs("renderer = opengl\nbackground-blur = true\nwindow-save-state = never\nsingle-instance = false\nauto-update = off\ncommand = cmd.exe /D\nconfirm-close-surface = false\nclass = io.github.adams.noctty.chrome-probe\nkeybind = f7=toggle_command_palette\n", file);
    fclose(file);
    wchar_t name[80]; swprintf_s(name, L"noctty-acrylic-chrome-%lu", GetCurrentProcessId());
    HDESK desktop = CreateDesktopW(name, nullptr, nullptr, 0, GENERIC_ALL, nullptr);
    if (!desktop) return 4;
    auto desktop_path = std::wstring(L"WinSta0\\") + name;
    HANDLE job = CreateJobObjectW(nullptr, nullptr);
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION limits{};
    limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    if (!job || !SetInformationJobObject(job, JobObjectExtendedLimitInformation, &limits, sizeof(limits))) return 5;
    STARTUPINFOW startup{sizeof(startup)}; startup.lpDesktop = desktop_path.data();
    PROCESS_INFORMATION process{};
    auto exe = folder + L"\\noctty.exe";
    auto command = L"\"" + exe + L"\" --config-default-files=false --config-file=\"" + config + L"\"";
    DWORD clipboard = GetClipboardSequenceNumber();
    if (!CreateProcessW(exe.c_str(), command.data(), nullptr, nullptr, FALSE, CREATE_NO_WINDOW | CREATE_SUSPENDED,
        nullptr, folder.c_str(), &startup, &process)) return 6;
    if (!AssignProcessToJobObject(job, process.hProcess)) { TerminateProcess(process.hProcess, 1); return 7; }
    ResumeThread(process.hThread); CloseHandle(process.hThread);
    FindHost found{process.dwProcessId};
    for (int i = 0; i < 100 && !found.window; ++i) {
        Sleep(100); EnumDesktopWindows(desktop, find_host, reinterpret_cast<LPARAM>(&found));
    }
    bool good = false, ordered = false, lazy_layered = !opaque;
    if (found.window) {
        Sleep(800);
        // Force the real Zig painter. Read only this fixture child's DIB;
        // a private desktop cannot supply composed DWM screenshots.
        InvalidateRect(found.window, nullptr, FALSE);
        SendMessageTimeoutW(found.window, WM_PAINT, 0, 0, SMTO_ABORTIFHUNG, 2000, nullptr);
        auto host = GetPropW(found.window, host_property);
        Chrome* chrome = nullptr; HWND carrier = nullptr; void* bits = nullptr; int width = 0, height = 0;
        for (HWND child = GetWindow(found.window, GW_CHILD); child; child = GetWindow(child, GW_HWNDNEXT)) {
            if (auto owner = GetPropW(child, island_property)) { carrier = child; chrome = static_cast<Chrome*>(owner); break; }
        }
        bool got = host && chrome &&
            read(process.hProcess, chrome, offsetof(Chrome, window), carrier) && carrier &&
            read(process.hProcess, chrome, offsetof(Chrome, bits), bits) && bits &&
            read(process.hProcess, chrome, offsetof(Chrome, width), width) &&
            read(process.hProcess, chrome, offsetof(Chrome, height), height);
        if (got) {
            int islands = 0; ordered = true;
            for (HWND child = GetWindow(found.window, GW_CHILD); child; child = GetWindow(child, GW_HWNDNEXT)) {
                if (GetPropW(child, island_property)) { ++islands; ordered = ordered && child == carrier; }
            }
            ordered = ordered && islands > 0;
            printf("single-xaml-root=%d island-count=%d\n", ordered, islands);
        }
        if (got && width > 100 && width < 10000 && height > 40 && height < 10000) {
            std::vector<UINT32> pixels(static_cast<size_t>(width) * height);
            SIZE_T count = 0;
            if (ReadProcessMemory(process.hProcess, bits, pixels.data(), pixels.size() * 4, &count) && count == pixels.size() * 4) {
                int opaque = 0, ink = 0;
                for (int y = 5; y < 35; ++y) for (int x = width - 45; x < width - 10; ++x) {
                    UINT32 color = pixels[y * width + x];
                    opaque += (color >> 24) == 255;
                    ink += (color & 255) > 100 && ((color >> 8) & 255) > 100 && ((color >> 16) & 255) > 100;
                }
                good = opaque == 1050 && ink > 5 && ink < 200;
                printf("caption-opaque=%d/1050 caption-ink=%d\n", opaque, ink);
            }
        }
        if (opaque) {
            for (HWND child = GetWindow(found.window, GW_CHILD); child; child = GetWindow(child, GW_HWNDNEXT)) {
                wchar_t name[128]; GetClassNameW(child, name, ARRAYSIZE(name));
                if (wcscmp(name, L"noctty.win32") != 0 || !IsWindowVisible(child)) continue;
                PostMessageW(child, WM_KEYDOWN, VK_F7, 1); PostMessageW(child, WM_KEYUP, VK_F7, 0xc0000001);
                break;
            }
            HWND edit = nullptr;
            for (int i = 0; i < 40 && !edit; ++i) { Sleep(50); edit = GetDlgItem(found.window, 1904); }
            lazy_layered = edit && IsWindowVisible(edit) && (GetWindowLongPtrW(edit, GWL_EXSTYLE) & WS_EX_LAYERED);
            printf("opaque-lazy-edit-layered=%d\n", lazy_layered);
        }
        PostMessageW(found.window, WM_CLOSE, 0, 0);
    }
    bool closed = WaitForSingleObject(process.hProcess, 5000) == WAIT_OBJECT_0;
    CloseHandle(process.hProcess); CloseHandle(job); CloseDesktop(desktop);
    bool clipboard_unchanged = GetClipboardSequenceNumber() == clipboard;
    printf("hidden-chrome=%d closed=%d clipboard-unchanged=%d\n", good, closed, clipboard_unchanged);
    return good && ordered && lazy_layered && closed && clipboard_unchanged ? 0 : 8;
}
