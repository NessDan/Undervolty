@echo off
setlocal EnableExtensions
cd /d "%~dp0"

where pwsh >nul 2>&1
if errorlevel 1 (
    if exist "%ProgramFiles%\PowerShell\7\pwsh.exe" set "PATH=%ProgramFiles%\PowerShell\7;%PATH%"
)
where pwsh >nul 2>&1
if errorlevel 1 (
    echo [INFO] PowerShell 7 ^(pwsh^) was not found on this PC.
    where winget >nul 2>&1
    if not errorlevel 1 (
        set "instPwsh="
        set /p "instPwsh=Install PowerShell 7 automatically now via winget? (Y/n): "
        if /i not "%instPwsh%"=="N" (
            winget install --id Microsoft.PowerShell -e --accept-source-agreements --accept-package-agreements
            if exist "%ProgramFiles%\PowerShell\7\pwsh.exe" set "PATH=%ProgramFiles%\PowerShell\7;%PATH%"
        )
    )
)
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
echo   Undervolty  --  AMD Ryzen AM5 Per-Core Curve Optimizer ^& PBO2 Tuner
echo   Auto-Setup  ^|  Crash-Reboot Recovery  ^|  Live Phone/LAN Web Dashboard
echo ===========================================================================
pwsh -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\Show-MenuBanner.ps1"
echo ===========================================================================
echo.
echo   --- Choose a Tuning Speed ^(Auto-sets up drivers ^& tools on first run^) ---
echo   1^) Express    ^(~30 min^)    Fast per-core undervolt + PBO tune ^(+2 buf^)
echo   2^) Standard   ^(~2.5 hrs^)   Recommended daily-driver stability ^(+2 buf^)
echo   3^) Overnight  ^(~8-10 hrs^)  Deep multi-workload validation ^(+1 buf^)
echo   4^) FullWeek   ^(~5-6 days^)  Maximum 42h soak + Cinebench ^(+1 buf^)
echo.
echo   --- Monitor, Rank ^& Maintain ---
echo   W^) Open Live Web Dashboard in Browser  ^(Graphs, BIOS table ^& LAN link^)
echo   S^) Silicon Lottery Rank ^& Analytics    ^(Opt-in CPU percentile ^& JSON preview^)
echo   B^) Boot Auto-Apply for Locked Boards   ^(A620 / OEM boards without BIOS CO^)
echo   D^) Run AM5 System Health Check         ^(Hardware ^& BIOS pre-flight doctor^)
echo   R^) Reset ^& Restore Windows Settings    ^(Remove boot tasks ^& reset CO=0^)
echo   Q^) Quit
echo.
echo   ^(Press Enter anytime to refresh live status above^)
set "choice="
set /p "choice=Select an option: "

if /i "%choice%"=="1" (set "selProf=Express" & goto LAUNCH_PROFILE)
if /i "%choice%"=="2" (set "selProf=Standard" & goto LAUNCH_PROFILE)
if /i "%choice%"=="3" (set "selProf=Overnight" & goto LAUNCH_PROFILE)
if /i "%choice%"=="4" (set "selProf=FullWeek" & goto LAUNCH_PROFILE)
if /i "%choice%"=="W" goto OPEN_WEB
if /i "%choice%"=="S" goto SILICON_LOTTERY_MENU
if /i "%choice%"=="B" goto BOOT_OC_MENU
if /i "%choice%"=="D" goto DOCTOR_MENU
if /i "%choice%"=="R" (
    pwsh -NoProfile -Command "Start-Process pwsh -Verb RunAs -Wait -ArgumentList '-NoProfile -ExecutionPolicy Bypass -NoExit -File \"%~dp0scripts\Restore-SystemSettings.ps1\"'"
    goto MENU
)
if /i "%choice%"=="Q" exit /b 0
goto MENU

:LAUNCH_PROFILE
set "extraFlags="
set "skipRefinePrompt=0"
pwsh -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\Show-MenuBanner.ps1" -CheckResumableProfile "%selProf%"
if not errorlevel 1 (
    echo.
    set "resChoice="
    set /p "resChoice=Found an unfinished %selProf% run. [R]esume where it left off, or start [F]resh? (R/f): "
    if /i "%resChoice%"=="F" set "extraFlags=-Fresh"
) else (
    pwsh -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\Show-MenuBanner.ps1" -CheckUpgradableToProfile "%selProf%"
    if not errorlevel 1 (
        echo.
        set "upgChoice="
        set /p "upgChoice=[D]eepen your existing tune into %selProf% ^(skips Phases 0-3!^), or start [F]resh from 0? (D/f): "
        if /i "%upgChoice%"=="F" (
            set "extraFlags=-Fresh"
        ) else (
            set "extraFlags=-UpgradeFromPrevious"
            set "skipRefinePrompt=1"
        )
    )
)
if "%skipRefinePrompt%"=="0" (
    pwsh -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\Show-MenuBanner.ps1" -ShowPreLaunchAdvisory
    if errorlevel 2 (
        echo.
        set "advContinue="
        set /p "advContinue=Press Enter to continue with current BIOS/RAM settings ^(or Ctrl+C to adjust BIOS first^): "
    )
    echo.
    set "refine="
    set /p "refine=Refine on top of existing BIOS CO instead of starting at CO=0? (y/N): "
    if /i "%refine%"=="Y" set "extraFlags=%extraFlags% -StartFromCurrentCo"
)

pwsh -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\Submit-Telemetry.ps1" -PromptOnce

echo.
echo Launching elevated %selProf% run ^(auto-setup runs first if needed^)...
echo A scannable phone QR code ^& LAN link will appear inside the run window.
pwsh -NoProfile -Command "Start-Process pwsh -Verb RunAs -ArgumentList '-NoProfile -ExecutionPolicy Bypass -NoExit -File \"%~dp0scripts\Start-OverclockFinder.ps1\" -Profile %selProf% -SkipBootGrace %extraFlags%'"
pwsh -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\Show-MenuBanner.ps1" -WaitForStart -TimeoutSec 12
goto MENU

:SILICON_LOTTERY_MENU
pwsh -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\Submit-Telemetry.ps1"
goto MENU

:OPEN_WEB
echo Opening Undervolty Live Web Dashboard (http://localhost:8484)...
echo Press Ctrl+C in this window if a local server starts here and you want to return to the menu.
pwsh -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\Start-WebDashboard.ps1"
pause
goto MENU

:BOOT_OC_MENU
cls
echo ===========================================================================
echo   Boot-Time Overclock Auto-Apply  ^(A620 / Locked OEM Boards^)
echo   Uses silent SYSTEM AtStartup + 3-minute Anti-Bootloop Safety Guard
echo ===========================================================================
echo.
pwsh -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\Install-BootOverclock.ps1" -Status
echo   1^) Install / Re-arm Boot Auto-Apply ^(Elevated^)
echo   2^) Uninstall Boot Auto-Apply        ^(Elevated^)
echo   B^) Back to Main Menu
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
goto MENU

:DOCTOR_MENU
cls
pwsh -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\Test-SystemDoctor.ps1"
echo.
echo Tip: For full live SMU ^& BitLocker checks, run elevated:
echo      pwsh -File .\scripts\Test-SystemDoctor.ps1
echo.
pause
goto MENU
