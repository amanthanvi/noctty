@echo off
setlocal
if not defined WindowsSdkDir exit /b 1
if not exist "%~1" (
    echo Pass the staged Microsoft.WindowsAppRuntime.Bootstrap.dll as the first argument.
    exit /b 1
)
set "ACRYLIC_TEST_DIR=%TEMP%\noctty-acrylic-%RANDOM%-%RANDOM%"
mkdir "%ACRYLIC_TEST_DIR%" || exit /b 1
cl /nologo /std:c++17 /MT /GR- /I "%WindowsSdkDir%Include\%WindowsSDKVersion%winrt" "%~dp0native-acrylic.cpp" /Fo:"%ACRYLIC_TEST_DIR%\test.obj" /Fe:"%ACRYLIC_TEST_DIR%\test.exe" /link user32.lib comctl32.lib || exit /b 1
rem A missing bootstrap must be a recoverable HRESULT, without runtime UI.
"%ACRYLIC_TEST_DIR%\test.exe"
if not "%errorlevel%"=="3" exit /b 1
copy /y "%~1" "%ACRYLIC_TEST_DIR%\Microsoft.WindowsAppRuntime.Bootstrap.dll" >nul || exit /b 1
"%ACRYLIC_TEST_DIR%\test.exe"
exit /b %errorlevel%
