@echo off
setlocal
cd /d "%~dp0"

:MENU
cls
echo ===================================================================
echo   AMD Ryzen Per-Core Overclock ^& Undervolt Finder (7-Day Suite)
echo ===================================================================
echo.
echo   0) Start FRESH FULL 7-DAY Run (Archives old state - use after BIOS/RAM changes!)
echo   1) One-Time Setup ^& Hardware Self-Test (Installs PawnIO, builds SmuCtl)
echo   2) Enable AutoLogon for Unattended Crash Recovery (Local or Microsoft Acct)
echo   3) Start / Resume FULL 7-DAY Overclock Run (FullWeek profile)
echo   4) Start / Resume QUICK Verification Run (~2-4 hours, Quick profile)
echo   5) Show Live Progress ^& Open HTML Dashboard
echo   6) Pause AutoLogon ONLY (Switch back to your main Windows user safely)
echo   7) Run Offline Simulated Dry-Run (Isolated temp folder, no hardware changes)
echo   8) Verify AutoLogon + Resume Task Status ^& Trigger Test Reboot
echo   9) Full Post-Week Cleanup (Remove Resume Task, Disable AutoLogon ^& Unpause Updates)
echo   Q) Quit
echo.
set /p choice="Select an option: "

if /i "%choice%"=="0" (
    pwsh -NoProfile -Command "Start-Process pwsh -Verb RunAs -ArgumentList '-NoProfile -ExecutionPolicy Bypass -NoExit -File \"%~dp0scripts\Start-OverclockFinder.ps1\" -Profile FullWeek -Fresh -SkipBootGrace'"
    goto MENU
)
if /i "%choice%"=="1" (
    pwsh -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\Setup-Environment.ps1" -AutoElevate
    pause
    goto MENU
)
if /i "%choice%"=="2" (
    pwsh -NoProfile -Command "Start-Process pwsh -Verb RunAs -Wait -ArgumentList '-NoProfile -ExecutionPolicy Bypass -NoExit -File \"%~dp0scripts\Configure-AutoLogon.ps1\" -Enable'"
    goto MENU
)
if /i "%choice%"=="3" (
    pwsh -NoProfile -Command "Start-Process pwsh -Verb RunAs -ArgumentList '-NoProfile -ExecutionPolicy Bypass -NoExit -File \"%~dp0scripts\Start-OverclockFinder.ps1\" -Profile FullWeek -SkipBootGrace'"
    goto MENU
)
if /i "%choice%"=="4" (
    pwsh -NoProfile -Command "Start-Process pwsh -Verb RunAs -ArgumentList '-NoProfile -ExecutionPolicy Bypass -NoExit -File \"%~dp0scripts\Start-OverclockFinder.ps1\" -Profile Quick -SkipBootGrace'"
    goto MENU
)
if /i "%choice%"=="5" (
    pwsh -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\Show-Status.ps1" -OpenDashboard
    pause
    goto MENU
)
if /i "%choice%"=="6" (
    pwsh -NoProfile -Command "Start-Process pwsh -Verb RunAs -Wait -ArgumentList '-NoProfile -ExecutionPolicy Bypass -NoExit -File \"%~dp0scripts\Configure-AutoLogon.ps1\" -Disable'"
    goto MENU
)
if /i "%choice%"=="7" (
    pwsh -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\Start-OverclockFinder.ps1" -Profile Quick -Fresh -Simulate -RuntimeRootOverride "%TEMP%\undervolt-finder-sim"
    pause
    goto MENU
)
if /i "%choice%"=="8" (
    pwsh -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\Configure-AutoLogon.ps1" -Status
    echo.
    set /p confirm="Reboot now to verify AutoLogon + Startup Resume Task? (Y/N): "
    if /i "%confirm%"=="Y" (
        echo Rebooting in 5 seconds...
        shutdown /r /t 5 /c "Undervolt-Finder AutoLogon verification reboot"
        exit /b 0
    )
    pause
    goto MENU
)
if /i "%choice%"=="9" (
    pwsh -NoProfile -Command "Start-Process pwsh -Verb RunAs -Wait -ArgumentList '-NoProfile -ExecutionPolicy Bypass -NoExit -File \"%~dp0scripts\Restore-SystemSettings.ps1\"'"
    goto MENU
)
if /i "%choice%"=="Q" exit /b 0
goto MENU
