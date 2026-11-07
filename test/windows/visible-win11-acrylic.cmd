@echo off
setlocal
if not defined WindowsSdkDir exit /b 1
if "%~2"=="" (
    echo Usage: visible-win11-acrylic.cmd portable-folder output-folder
    echo Opens test windows only on a secondary monitor. Requires permission for visible testing.
    exit /b 1
)
set "probe="
for /f %%G in ('powershell.exe -NoProfile -NonInteractive -Command "[guid]::NewGuid().ToString()"') do set "probe=%TEMP%\noctty-acrylic-%%G"
if not defined probe exit /b 1
mkdir "%probe%" || exit /b 1
cl /nologo /std:c++17 /EHsc /MT "%~dp0acrylic-pixels.cpp" /Fo:"%probe%\probe.obj" /Fe:"%probe%\probe.exe" /link user32.lib gdi32.lib dwmapi.lib
if errorlevel 1 exit /b 1
"%probe%\probe.exe" "%~1" "%~2"
exit /b %ERRORLEVEL%
