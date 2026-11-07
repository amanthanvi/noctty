#define UNICODE
#define _UNICODE
#include <windows.h>
#include <dwmapi.h>
#include <stdio.h>
#include <string>
#include <vector>
#include <cmath>

static ULONGLONG visible_deadline = 0;
static DWORD WINAPI visible_watchdog(void*) {
    Sleep(25000);
    TerminateProcess(GetCurrentProcess(),10);
    return 0;
}
static void pump(DWORD ms) {
    auto end = GetTickCount64() + ms;
    while (GetTickCount64() < end) {
        if (visible_deadline && GetTickCount64() >= visible_deadline) {
            fprintf(stderr, "Visible test exceeded its 25-second budget.\n");
            ExitProcess(10); // Closing the job handle terminates only fixture children.
        }
        MSG message;
        while (PeekMessageW(&message, nullptr, 0, 0, PM_REMOVE)) {
            TranslateMessage(&message); DispatchMessageW(&message);
        }
        MsgWaitForMultipleObjects(0, nullptr, FALSE, 10, QS_ALLINPUT);
    }
}
static COLORREF fixture_color=CLR_INVALID;
static LRESULT CALLBACK background_proc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    if (msg == WM_PAINT) {
        PAINTSTRUCT paint; HDC dc = BeginPaint(hwnd, &paint); RECT client; GetClientRect(hwnd, &client);
        if(fixture_color!=CLR_INVALID){auto brush=CreateSolidBrush(fixture_color);FillRect(dc,&client,brush);DeleteObject(brush);EndPaint(hwnd,&paint);return 0;}
        for (int x = 0; x < client.right; x += 4) {
            RECT stripe{x, 0, x + 4, client.bottom};
            FillRect(dc, &stripe, static_cast<HBRUSH>(GetStockObject((x / 4) % 2 ? WHITE_BRUSH : BLACK_BRUSH)));
        }
        EndPaint(hwnd, &paint); return 0;
    }
    return DefWindowProcW(hwnd, msg, wp, lp);
}
struct Find { DWORD pid; HWND hwnd = nullptr; };
static BOOL CALLBACK find_window(HWND hwnd, LPARAM lp) {
    auto state = reinterpret_cast<Find*>(lp); DWORD pid; GetWindowThreadProcessId(hwnd, &pid);
    wchar_t name[128]; GetClassNameW(hwnd, name, 128);
    if (pid == state->pid && wcscmp(name, L"noctty.win32.host") == 0) { state->hwnd = hwnd; return FALSE; }
    return TRUE;
}
static int prompt_pixels=0, all_prompt_pixels=0, caption_pixels=0;
static double sample_red=0,sample_blue=0;
static double capture(HWND hwnd, const std::wstring& path) {
    RECT r; GetWindowRect(hwnd, &r); int width = r.right-r.left, height = r.bottom-r.top;
    HDC screen = GetDC(nullptr), dc = CreateCompatibleDC(screen);
    BITMAPINFO info{}; info.bmiHeader.biSize=sizeof(BITMAPINFOHEADER); info.bmiHeader.biWidth=width;
    info.bmiHeader.biHeight=-height; info.bmiHeader.biPlanes=1; info.bmiHeader.biBitCount=32; info.bmiHeader.biCompression=BI_RGB;
    void* bits = nullptr; HBITMAP bitmap=CreateDIBSection(screen,&info,DIB_RGB_COLORS,&bits,nullptr,0);
    auto previous=SelectObject(dc,bitmap); BitBlt(dc,0,0,width,height,screen,r.left,r.top,SRCCOPY|CAPTUREBLT);
    BITMAPFILEHEADER file{}; file.bfType=0x4d42; file.bfOffBits=sizeof(file)+sizeof(info.bmiHeader);
    file.bfSize=file.bfOffBits+width*height*4;
    HANDLE output=CreateFileW(path.c_str(),GENERIC_WRITE,0,nullptr,CREATE_ALWAYS,FILE_ATTRIBUTE_NORMAL,nullptr);
    DWORD wrote; WriteFile(output,&file,sizeof(file),&wrote,nullptr); WriteFile(output,&info.bmiHeader,sizeof(info.bmiHeader),&wrote,nullptr);
    WriteFile(output,bits,width*height*4,&wrote,nullptr); CloseHandle(output);
    auto pixels=static_cast<unsigned char*>(bits); double sum=0; int count=0;
    prompt_pixels=all_prompt_pixels=caption_pixels=0; sample_red=sample_blue=0;
    UINT dpi=GetDpiForWindow(hwnd);
    for(int y=MulDiv(45,dpi,96);y<MulDiv(140,dpi,96) && y<height;++y) for(int x=MulDiv(10,dpi,96);x<width-MulDiv(10,dpi,96);++x) {
        auto px=pixels+(y*width+x)*4;
        if(px[0]>170 && px[1]>170 && px[2]>170) {
            ++all_prompt_pixels;if(x<MulDiv(220,dpi,96))++prompt_pixels;
        }
    }
    for(int y=MulDiv(5,dpi,96);y<MulDiv(38,dpi,96) && y<height;++y) for(int x=width-MulDiv(45,dpi,96);x<width-MulDiv(10,dpi,96);++x) {
        auto px=pixels+(y*width+x)*4;
        if(px[0]>100 && px[1]>100 && px[2]>100) ++caption_pixels;
    }
    for(int y=height/3;y<height*2/3;++y) for(int x=width/8;x<width*3/8-4;++x) {
        auto a=pixels+(y*width+x)*4, b=a+16;
        sum+=std::abs(int(a[0])-int(b[0]));sample_red+=a[2];sample_blue+=a[0]; ++count;
    }
    SelectObject(dc,previous); DeleteObject(bitmap); DeleteDC(dc); ReleaseDC(nullptr,screen);
    sample_red/=count;sample_blue/=count;return sum/count;
}
struct Display { RECT work{}; bool found=false; UINT dpi=0; };
static BOOL CALLBACK secondary(HMONITOR monitor,HDC,LPRECT,LPARAM data) {
    MONITORINFO info{sizeof(info)};
    if(GetMonitorInfoW(monitor,&info) && !(info.dwFlags&MONITORINFOF_PRIMARY)) {
        HWND probe=CreateWindowExW(WS_EX_TOOLWINDOW|WS_EX_NOACTIVATE,L"noctty.acrylic.stripes",L"",WS_POPUP,info.rcWork.left+32,info.rcWork.top+32,16,16,nullptr,nullptr,GetModuleHandleW(nullptr),nullptr);
        UINT dpi=probe?GetDpiForWindow(probe):96;if(probe)DestroyWindow(probe);
        auto display=reinterpret_cast<Display*>(data);
        if(!display->found || dpi>display->dpi){display->work=info.rcWork;display->found=true;display->dpi=dpi;}
    }
    return TRUE;
}
static BOOL CALLBACK count_panes(HWND hwnd,LPARAM data) {
    if(GetPropW(hwnd,L"noctty.microsoft.acrylic.pane")) ++*reinterpret_cast<int*>(data);
    return TRUE;
}
struct Panes { int visible=0; HWND first=nullptr; };
static BOOL CALLBACK visible_panes(HWND hwnd,LPARAM data) {
    wchar_t name[128];GetClassNameW(hwnd,name,128);
    if(wcscmp(name,L"noctty.win32")==0 && IsWindowVisible(hwnd)) {
        auto panes=reinterpret_cast<Panes*>(data);++panes->visible;panes->first=hwnd;
    }
    return TRUE;
}
static bool foreground(HWND window) {
    DWORD current=GetCurrentThreadId(), owner=GetWindowThreadProcessId(window,nullptr);
    for(int attempt=0;attempt<3;++attempt) {
        HWND previous=GetForegroundWindow();DWORD thread=previous?GetWindowThreadProcessId(previous,nullptr):0;
        BOOL joined=thread && thread!=current?AttachThreadInput(current,thread,TRUE):FALSE;
        BOOL target_joined=owner && owner!=current && owner!=thread?AttachThreadInput(current,owner,TRUE):FALSE;
        BringWindowToTop(window);SetForegroundWindow(window);
        if(target_joined)AttachThreadInput(current,owner,FALSE);
        if(joined)AttachThreadInput(current,thread,FALSE);
        pump(50);
        if(GetForegroundWindow()==window)return true;
    }
    return false;
}
static bool backdrop_response(HWND front,HWND bg,const std::wstring& output,const std::wstring& label) {
    SetWindowPos(bg,HWND_TOPMOST,0,0,0,0,SWP_NOMOVE|SWP_NOSIZE|SWP_NOACTIVATE);
    fixture_color=RGB(255,0,0);InvalidateRect(bg,nullptr,FALSE);UpdateWindow(bg);SetWindowPos(front,HWND_TOPMOST,0,0,0,0,SWP_NOMOVE|SWP_NOSIZE|SWP_NOACTIVATE);pump(350);
    capture(front,output+L"\\"+label+L"-red-backdrop.bmp");double red_r=sample_red,red_b=sample_blue;
    SetWindowPos(bg,HWND_TOPMOST,0,0,0,0,SWP_NOMOVE|SWP_NOSIZE|SWP_NOACTIVATE);
    fixture_color=RGB(0,0,255);InvalidateRect(bg,nullptr,FALSE);UpdateWindow(bg);SetWindowPos(front,HWND_TOPMOST,0,0,0,0,SWP_NOMOVE|SWP_NOSIZE|SWP_NOACTIVATE);pump(350);
    capture(front,output+L"\\"+label+L"-blue-backdrop.bmp");
    bool backdrop=red_r-sample_red>15 && sample_blue-red_b>15;
    printf("%ls live-backdrop=%d red-change=%.3f blue-change=%.3f\n",label.c_str(),backdrop,red_r-sample_red,sample_blue-red_b);

    SetWindowPos(bg,HWND_TOPMOST,0,0,0,0,SWP_NOMOVE|SWP_NOSIZE|SWP_NOACTIVATE);
    fixture_color=CLR_INVALID;InvalidateRect(bg,nullptr,FALSE);UpdateWindow(bg);SetWindowPos(front,HWND_TOPMOST,0,0,0,0,SWP_NOMOVE|SWP_NOSIZE|SWP_NOACTIVATE);pump(350);
    return backdrop;
}
static void key(HWND window,UINT vk) {
    PostMessageW(window,WM_KEYDOWN,vk,1);
    PostMessageW(window,WM_KEYUP,vk,0xc0000001);
    pump(500);
}
int wmain(int argc, wchar_t** argv) {
    if(argc!=3) return 2;
    SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    std::wstring folder=argv[1], output=argv[2];
    CreateDirectoryW(output.c_str(),nullptr);
    WNDCLASSW wc{}; wc.lpfnWndProc=background_proc; wc.hInstance=GetModuleHandleW(nullptr); wc.lpszClassName=L"noctty.acrylic.stripes";
    RegisterClassW(&wc);
    Display display; EnumDisplayMonitors(nullptr,nullptr,secondary,reinterpret_cast<LPARAM>(&display));
    if(!display.found){printf("No secondary monitor; visible run refused.\n");return 9;}
    RECT work=display.work;
    printf("secondary-monitor-dpi=%u bounds=%ld,%ld,%ld,%ld\n",display.dpi,work.left,work.top,work.right,work.bottom);
    HWND previous=GetForegroundWindow();
    int x=work.left+32,y=work.top+32,width=800,height=600;
    visible_deadline=GetTickCount64()+25000;
    HANDLE watchdog=CreateThread(nullptr,0,visible_watchdog,nullptr,0,nullptr);
    if(!watchdog)return 10;
    CloseHandle(watchdog);
    HWND bg=CreateWindowExW(WS_EX_TOOLWINDOW,wc.lpszClassName,L"Acrylic pixel probe",WS_POPUP|WS_VISIBLE,x-16,y-16,width+32,height+32,nullptr,nullptr,wc.hInstance,nullptr);
    foreground(bg);
    HANDLE job=CreateJobObjectW(nullptr,nullptr); JOBOBJECT_EXTENDED_LIMIT_INFORMATION limits{};
    limits.BasicLimitInformation.LimitFlags=JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    SetInformationJobObject(job,JobObjectExtendedLimitInformation,&limits,sizeof(limits));
    auto local=output+L"\\local",roaming=output+L"\\roaming"; CreateDirectoryW(local.c_str(),nullptr); CreateDirectoryW(roaming.c_str(),nullptr);
    SetEnvironmentVariableW(L"LOCALAPPDATA",local.c_str()); SetEnvironmentVariableW(L"APPDATA",roaming.c_str());
    SetEnvironmentVariableW(L"GHOSTTY_RESOURCES_DIR",(folder+L"\\share\\ghostty").c_str()); SetEnvironmentVariableW(L"GHOSTTY_LOG",L"stderr");
    DWORD clipboard=GetClipboardSequenceNumber(); bool good=true; double contrast[2][2]{};int initial_prompt[2]{};
    for(int blur=0;blur<2;++blur) {
        auto label=std::wstring(blur?L"blur":L"clear");
        auto config=output+L"\\"+label+L".conf";
        FILE* cfg=nullptr; _wfopen_s(&cfg,config.c_str(),L"wb");
        fprintf(cfg,"renderer = opengl\nbackground-opacity = 0.65\nbackground-blur = %s\nbackground = #161b22\nwindow-save-state = never\nsingle-instance = false\nauto-update = off\ncommand = cmd.exe /D\nconfirm-close-surface = false\nclass = io.github.adams.noctty.pixel-probe\nkeybind = f5=new_split:right\nkeybind = f6=new_tab\n",blur?"true":"false"); fprintf(cfg,"window-position-x = %d\nwindow-position-y = %d\nwindow-width = 75\nwindow-height = 20\n",x,y); fclose(cfg);
        SECURITY_ATTRIBUTES security{sizeof(security),nullptr,TRUE};
        auto log=CreateFileW((output+L"\\"+label+L".log").c_str(),GENERIC_WRITE,FILE_SHARE_READ,&security,CREATE_ALWAYS,FILE_ATTRIBUTE_NORMAL,nullptr);
        auto input=CreateFileW(L"NUL",GENERIC_READ,FILE_SHARE_READ|FILE_SHARE_WRITE,&security,OPEN_EXISTING,0,nullptr);
        STARTUPINFOW si{}; si.cb=sizeof(si); wchar_t desktop[]=L"WinSta0\\Default"; si.lpDesktop=desktop;
        si.dwFlags=STARTF_USESTDHANDLES; si.hStdError=si.hStdOutput=log; si.hStdInput=input;
        PROCESS_INFORMATION process{}; auto exe=folder+L"\\noctty.exe";
        auto command=L"\""+exe+L"\" --config-default-files=false --config-file=\""+config+L"\"";
        if(!CreateProcessW(exe.c_str(),command.data(),nullptr,nullptr,TRUE,CREATE_NO_WINDOW|CREATE_SUSPENDED,nullptr,folder.c_str(),&si,&process)) return 3;
        if(!AssignProcessToJobObject(job,process.hProcess)) {TerminateProcess(process.hProcess,1);return 4;}
        AllowSetForegroundWindow(process.dwProcessId); ResumeThread(process.hThread); CloseHandle(process.hThread);
        Find find{process.dwProcessId};
        for(int i=0;i<150 && !find.hwnd;++i){pump(100);EnumWindows(find_window,reinterpret_cast<LPARAM>(&find));}
        if(!find.hwnd) return 5;
        SetWindowPos(find.hwnd,HWND_TOPMOST,x,y,width,height,SWP_SHOWWINDOW);
        foreground(find.hwnd); pump(2000);
        bool active=GetForegroundWindow()==find.hwnd;
        GUITHREADINFO input_info{sizeof(input_info)};
        GetGUIThreadInfo(GetWindowThreadProcessId(find.hwnd,nullptr),&input_info);
        wchar_t focus_class[128]{};if(input_info.hwndFocus)GetClassNameW(input_info.hwndFocus,focus_class,128);
        bool terminal_focus=wcscmp(focus_class,L"noctty.win32")==0;
        printf("%ls terminal-focus=%d\n",label.c_str(),terminal_focus);
        good=good&&terminal_focus;
        double a=capture(find.hwnd,output+L"\\"+label+L"-active.bmp");
        initial_prompt[blur]=prompt_pixels;
        printf("%ls prompt-pixels=%d caption-pixels=%d\n",label.c_str(),prompt_pixels,caption_pixels);
        good=good && prompt_pixels>50 && prompt_pixels<5000 && caption_pixels>5 && caption_pixels<200;
        bool live_active=backdrop_response(find.hwnd,bg,output,label+L"-active");
        good=good&&live_active;
        if(blur) {
            RECT rect;GetWindowRect(find.hwnd,&rect);UINT dpi=GetDpiForWindow(find.hwnd);int button=MulDiv(46,dpi,96),cy=rect.top+MulDiv(20,dpi,96);
            int hits[3];for(int i=0;i<3;++i)hits[i]=static_cast<int>(SendMessageW(find.hwnd,WM_NCHITTEST,0,MAKELPARAM(rect.right-button/2-i*button,cy)));
            bool captions=hits[0]==HTCLOSE && hits[1]==HTMAXBUTTON && hits[2]==HTMINBUTTON;
            POINT hit{rect.left+100,rect.top+180};wchar_t input_class[128];
            GetClassNameW(WindowFromPoint(hit),input_class,128);
            bool input=wcscmp(input_class,L"noctty.win32")==0;
            Panes panes;EnumChildWindows(find.hwnd,visible_panes,reinterpret_cast<LPARAM>(&panes));key(panes.first,VK_F5);
            panes={};EnumChildWindows(find.hwnd,visible_panes,reinterpret_cast<LPARAM>(&panes));bool split=panes.visible==2;key(panes.first,VK_F6);
            panes={};EnumChildWindows(find.hwnd,visible_panes,reinterpret_cast<LPARAM>(&panes));bool tab=panes.visible==1;
            SendMessageW(find.hwnd,WM_COMMAND,1907,0);pump(500);
            panes={};EnumChildWindows(find.hwnd,visible_panes,reinterpret_cast<LPARAM>(&panes));bool restored=panes.visible==2;
            SendMessageW(find.hwnd,WM_SYSCOMMAND,SC_MAXIMIZE,0);pump(300);bool maximized=IsZoomed(find.hwnd)!=0;
            SendMessageW(find.hwnd,WM_SYSCOMMAND,SC_RESTORE,0);pump(400);bool normal=IsZoomed(find.hwnd)==0;
            double after=capture(find.hwnd,output+L"\\blur-restored.bmp");
            bool content=all_prompt_pixels>50 && caption_pixels>5;
            good=good&&captions&&input&&split&&tab&&restored&&maximized&&normal&&content&&after<3;
            printf("caption-hit-tests=%d input-target=%d split=%d new-tab=%d previous-tab=%d maximize=%d restore=%d content=%d restored-contrast=%.3f\n",captions,input,split,tab,restored,maximized,normal,content,after);
        }
        foreground(bg);
        SetWindowPos(find.hwnd,HWND_TOPMOST,0,0,0,0,SWP_NOMOVE|SWP_NOSIZE|SWP_NOACTIVATE);
        pump(700); bool inactive=GetForegroundWindow()==bg;
        double b=capture(find.hwnd,output+L"\\"+label+L"-inactive.bmp");
        int panes=0;EnumChildWindows(find.hwnd,count_panes,reinterpret_cast<LPARAM>(&panes));
        contrast[blur][0]=a;contrast[blur][1]=b;
        printf("%ls active=%d inactive=%d pane-resources=%d contrast-active=%.3f contrast-inactive=%.3f\n",label.c_str(),active,inactive,panes,a,b);fflush(stdout);
        bool live_inactive=backdrop_response(find.hwnd,bg,output,label+L"-inactive");
        good=good&&active&&inactive&&live_inactive&&GetForegroundWindow()==bg&&(!blur || panes>0);
        PostMessageW(find.hwnd,WM_CLOSE,0,0);
        for(int i=0;i<100 && WaitForSingleObject(process.hProcess,0)!=WAIT_OBJECT_0;++i)pump(100);
        if(WaitForSingleObject(process.hProcess,0)!=WAIT_OBJECT_0)return 6;
        CloseHandle(process.hProcess);CloseHandle(log);CloseHandle(input);
    }
    DestroyWindow(bg);CloseHandle(job);if(IsWindow(previous))SetForegroundWindow(previous);
    printf("clipboard-unchanged=%d verification-checks=%d\n",GetClipboardSequenceNumber()==clipboard,good);
    bool glyphs=initial_prompt[0]>0 && initial_prompt[1]>initial_prompt[0]*0.6 && initial_prompt[1]<initial_prompt[0]*1.6;
    printf("glyph-size-and-opacity=%d\n",glyphs);
    bool pixels=contrast[0][0]>20 && contrast[0][1]>20 && contrast[1][0]<3 && contrast[1][1]<3;
    printf("pixel-blur-check=%d\n",pixels);
    return good && pixels && glyphs && GetClipboardSequenceNumber()==clipboard ? 0:7;
}
