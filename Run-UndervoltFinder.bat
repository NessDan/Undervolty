@echo off
setlocal EnableExtensions
cd /d "%~dp0"

where pwsh >nul 2>&1
if errorlevel 1 (
    echo [ERROR] PowerShell 7 ^(pwsh^) is required but was not found in PATH.
    echo Install it with: winget install --id Microsoft.PowerShell -e
    pause
    exit /b 1
)

:MENU
cls
echo ===========================================================================
echo   AMD Ryzen AM5 Per-Core Overclock ^& Undervolt Finder  ^(Zen 4 / Zen 5^)
echo   Zero-AutoLogon SYSTEM Recovery  ^|  X3D Safe  ^|  Multi-Vendor BIOS Guides
echo ===========================================================================
echo.
echo   1) One-Time Setup + Pre-Flight Doctor   ^(PawnIO, SmuCtl, Stress Tools^)
echo   2) Live Web Control Center              ^(http://127.0.0.1:8484^)
echo.
echo   --- Start / Resume Tuning Profiles ^(Elevated^) ---
echo   3) Express   ^(~30 min^)    Fast per-core CO + PBO discovery ^(+2 buf^)
echo   4) Standard  ^(~2.5 hrs^)   Recommended daily-driver profile ^(+2 buf^)
echo   5) Overnight ^(~8-10 hrs^)  Deep multi-workload validation ^(+1 buf^)
echo   6) FullWeek  ^(~5-6 days^)  Enthusiast 42h soak + Cinebench ^(+1 buf^)
echo   7) Start FRESH Run        ^(Interactive profile picker ^& Refine CO option^)
echo.
echo   --- Utilities ^& Maintenance ---
echo   8) Install / Manage Boot Overclock      ^(A620 / locked OEM boards^)
echo   9) Cleanup ^& Restore System Settings    ^(Remove tasks ^& reset SMU CO^)
echo   D) Pre-Flight AM5 System Doctor         ^(Hardware ^& readiness check^)
echo   Q) Quit
echo.
set "choice="
set /p "choice=Select an option: "

if /i "%choice%"=="1" (
    pwsh -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\Setup-Environment.ps1" -AutoElevate
    pause
    goto MENU
)
if /i "%choice%"=="2" (
    echo Starting Live Web Control Center on http://127.0.0.1:8484 ...
    echo Press Ctrl+C in this window to stop the server and return to the menu.
    pwsh -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\Start-WebDashboard.ps1"
    goto MENU
)
if /i "%choice%"=="3" (
    pwsh -NoProfile -Command "Start-Process pwsh -Verb RunAs -ArgumentList '-NoProfile -ExecutionPolicy Bypass -NoExit -File \"%~dp0scripts\Start-OverclockFinder.ps1\" -Profile Express -SkipBootGrace'"
    goto MENU
)
if /i "%choice%"=="4" (
    pwsh -NoProfile -Command "Start-Process pwsh -Verb RunAs -ArgumentList '-NoProfile -ExecutionPolicy Bypass -NoExit -File \"%~dp0scripts\Start-OverclockFinder.ps1\" -Profile Standard -SkipBootGrace'"
    goto MENU
)
if /i "%choice%"=="5" (
    pwsh -NoProfile -Command "Start-Process pwsh -Verb RunAs -ArgumentList '-NoProfile -ExecutionPolicy Bypass -NoExit -File \"%~dp0scripts\Start-OverclockFinder.ps1\" -Profile Overnight -SkipBootGrace'"
    goto MENU
)
if /i "%choice%"=="6" (
    pwsh -NoProfile -Command "Start-Process pwsh -Verb RunAs -ArgumentList '-NoProfile -ExecutionPolicy Bypass -NoExit -File \"%~dp0scripts\Start-OverclockFinder.ps1\" -Profile FullWeek -SkipBootGrace'"
    goto MENU
)
if /i "%choice%"=="7" goto FRESH_PICKER
if /i "%choice%"=="8" goto BOOT_OC_MENU
if /i "%choice%"=="9" (
    pwsh -NoProfile -Command "Start-Process pwsh -Verb RunAs -Wait -ArgumentList '-NoProfile -ExecutionPolicy Bypass -NoExit -File \"%~dp0scripts\Restore-SystemSettings.ps1\"'"
    goto MENU
)
if /i "%choice%"=="D" goto DOCTOR_MENU
if /i "%choice%"=="Q" exit /b 0
goto MENU

:FRESH_PICKER
cls
echo ===========================================================================
echo   Start FRESH Run ^(Archives previous state.json automatically^)
echo ===========================================================================
echo.
echo   1) Express   ^(~30 min^)
echo   2) Standard  ^(~2.5 hrs - Recommended^)
echo   3) Overnight ^(~8-10 hrs^)
echo   4) FullWeek  ^(~5-6 days^)
echo   B) Back to Main Menu
echo.
set "fchoice="
set /p "fchoice=Choose profile for FRESH run: "
set "fprof="
if /i "%fchoice%"=="1" set "fprof=Express"
if /i "%fchoice%"=="2" set "fprof=Standard"
if /i "%fchoice%"=="3" set "fprof=Overnight"
if /i "%fchoice%"=="4" set "fprof=FullWeek"
if /i "%fchoice%"=="B" goto MENU
if "%fprof%"=="" goto FRESH_PICKER

set "refine="
set /p "refine=Refine from current BIOS CO instead of starting at CO=0? (y/N): "
set "extraFlags="
if /i "%refine%"=="Y" set "extraFlags=-StartFromCurrentCo"

pwsh -NoProfile -Command "Start-Process pwsh -Verb RunAs -ArgumentList '-NoProfile -ExecutionPolicy Bypass -NoExit -File \"%~dp0scripts\Start-OverclockFinder.ps1\" -Profile %fprof% -Fresh -SkipBootGrace %extraFlags%'"
goto MENU

:BOOT_OC_MENU
cls
echo ===========================================================================
echo   Boot-Time Overclock Auto-Apply  ^(A620 / Locked OEM Boards^)
echo   Uses silent SYSTEM AtStartup + 3-minute Anti-Bootloop Safety Guard
echo ===========================================================================
echo.
pwsh -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\Install-BootOverclock.ps1" -Status
echo   1) Install / Re-arm Boot Auto-Apply ^(Elevated^)
echo   2) Uninstall Boot Auto-Apply        ^(Elevated^)
echo   B) Back to Main Menu
echo.
set "bchoice="
set /p "bchoice=Select an option: "
if /i "%bchoice%"=="1" (
    pwsh -NoProfile -Command "Start-Process pwsh -Verb RunAs -Wait -ArgumentList '-NoProfile -ExecutionPolicy Bypass -NoExit -File \"%~dp0scripts\Install-BootOverclock.ps1\" -Install'"
    goto BOOT_OC_MENU
)
if /i "%bchoice%"=="2" (
    pwsh -NoProfile -Command "Start-Process pwsh -Verb RunAs -Wait -ArgumentList '-NoProfile -ExecutionPolicy Bypass -NoExit -File \"%~dp0scripts\Install-BootOverclock.ps1\" -Uninstall'"
    goto BOOT_OC_MENU
)
if /i "%bchoice%"=="B" goto MENU
goto BOOT_OC_MENU

:DOCTOR_MENU
cls
pwsh -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\Test-SystemDoctor.ps1"
echo.
set "elev="
set /p "elev=Run Doctor ELEVATED for live AM5 SMU / X3D / BIOS CO checks? (y/N): "
if /i "%elev%"=="Y" (
    pwsh -NoProfile -Command "Start-Process pwsh -Verb RunAs -Wait -ArgumentList '-NoProfile -ExecutionPolicy Bypass -NoExit -File \"%~dp0scripts\Test-SystemDoctor.ps1\"'"
)
goto MENU
