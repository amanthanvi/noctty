@echo off
setlocal
if "%~1"=="" (
    echo Usage: hidden-win11-acrylic.cmd path-to-TerminalThemeHelpers.dll
    exit /b 2
)
set "probe="
for /f %%G in ('powershell.exe -NoProfile -NonInteractive -Command "[guid]::NewGuid().ToString()"') do set "probe=%TEMP%\noctty-acrylic-%%G"
if not defined probe exit /b 1
mkdir "%probe%" || exit /b 1
copy /y "%~dp0..\..\dist\windows\noctty.manifest" "%probe%\app.manifest" >nul || exit /b 1
cl /nologo /std:c++20 /EHsc /MT /GR- /I "%WindowsSdkDir%Include\%WindowsSDKVersion%cppwinrt" /I "%WindowsSdkDir%Include\%WindowsSDKVersion%winrt" "%~dp0native-acrylic.cpp" /Fo:"%probe%\probe.obj" /Fe:"%probe%\probe.exe" /link user32.lib gdi32.lib comctl32.lib dwmapi.lib uxtheme.lib opengl32.lib runtimeobject.lib windowsapp.lib /MANIFEST:EMBED /MANIFESTINPUT:"%probe%\app.manifest"
if errorlevel 1 exit /b 1
"%probe%\probe.exe" "%~1"
exit /b %ERRORLEVEL%
