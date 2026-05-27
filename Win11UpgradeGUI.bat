@echo off
REM Launcher for the Windows 11 Upgrade GUI tool.
REM Self-elevates and runs the PowerShell script with bypass policy.

setlocal
set "SCRIPT_DIR=%~dp0"
set "PS_SCRIPT=%SCRIPT_DIR%Win11UpgradeGUI.ps1"

if not exist "%PS_SCRIPT%" (
    echo Could not find %PS_SCRIPT%
    pause
    exit /b 1
)

REM Check for admin; if not, re-launch elevated
net session >nul 2>&1
if %errorLevel% neq 0 (
    echo Requesting elevation...
    powershell.exe -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
    exit /b 0
)

powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "%PS_SCRIPT%"

endlocal
