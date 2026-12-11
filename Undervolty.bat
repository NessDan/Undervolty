@echo off
setlocal EnableExtensions
set "UV_ROOT=%~dp0"
if "%UV_ROOT:~-1%"=="\" set "UV_ROOT=%UV_ROOT:~0,-1%"
set "UV_SRC=%UV_ROOT%\src\UndervoltyApp"
set "UV_BIN=%UV_ROOT%\bin\Undervolty"
set "UV_EXE=%UV_BIN%\Undervolty.exe"
set "UV_ICO=%UV_BIN%\Undervolty.ico"
set "UV_SRC_ICO=%UV_SRC%\Undervolty.ico"
set "UV_MANIFEST=%UV_SRC%\app.manifest"
set "UV_CSC=%SystemRoot%\Microsoft.NET\Framework64\v4.0.30319\csc.exe"

set "NEED_BUILD=0"
if not exist "%UV_EXE%" set "NEED_BUILD=1"

if "%NEED_BUILD%"=="0" (
    if exist "%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" (
        "%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -Command "$exe = Get-Item -LiteralPath $env:UV_EXE -ErrorAction SilentlyContinue; $newest = (Get-ChildItem -LiteralPath $env:UV_SRC -Filter '*.cs' | Measure-Object LastWriteTimeUtc -Maximum).Maximum; if ($null -eq $exe -or $newest -gt $exe.LastWriteTimeUtc) { exit 2 } else { exit 0 }" >nul 2>&1
        if errorlevel 2 set "NEED_BUILD=1"
    )
)

if "%NEED_BUILD%"=="1" (
    if not exist "%UV_CSC%" (
        echo [ERROR] Built-in .NET Framework 4.x x64 compiler not found:
        echo         %UV_CSC%
        pause
        exit /b 1
    )
    if not exist "%UV_BIN%" mkdir "%UV_BIN%" >nul 2>&1
    if exist "%UV_SRC_ICO%" (
        copy /y "%UV_SRC_ICO%" "%UV_ICO%" >nul 2>&1
        "%UV_CSC%" /nologo /target:winexe /platform:x64 /optimize+ /warnaserror+ "/win32manifest:%UV_MANIFEST%" "/win32icon:%UV_ICO%" "/out:%UV_EXE%" /r:System.dll /r:System.Core.dll /r:System.Drawing.dll /r:System.Windows.Forms.dll /r:System.Management.dll /r:System.Web.Extensions.dll "%UV_SRC%\*.cs"
    ) else (
        "%UV_CSC%" /nologo /target:winexe /platform:x64 /optimize+ /warnaserror+ "/win32manifest:%UV_MANIFEST%" "/out:%UV_EXE%" /r:System.dll /r:System.Core.dll /r:System.Drawing.dll /r:System.Windows.Forms.dll /r:System.Management.dll /r:System.Web.Extensions.dll "%UV_SRC%\*.cs"
    )
    if errorlevel 1 (
        echo [ERROR] Failed to compile Undervolty.exe.
        pause
        exit /b 1
    )
)

set "WAIT_CLI=0"
if /i "%~1"=="--selftest" set "WAIT_CLI=1"
if /i "%~1"=="--screenshot" set "WAIT_CLI=1"
if /i "%~1"=="--generate-ico" set "WAIT_CLI=1"

if "%WAIT_CLI%"=="1" (
    "%UV_EXE%" %*
    exit /b %ERRORLEVEL%
)

start "" "%UV_EXE%" %*
exit /b 0
