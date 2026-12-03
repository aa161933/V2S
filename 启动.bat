@echo off
cd /d "%~dp0"
set "TEMP=%~dp0temp"
set "TMP=%~dp0temp"

where pwsh >nul 2>nul
if errorlevel 1 (
    powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0app\server.ps1"
) else (
    pwsh -NoProfile -ExecutionPolicy Bypass -File "%~dp0app\server.ps1"
)

pause
