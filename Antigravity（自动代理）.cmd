@echo off
rem Antigravity launcher with proxy auto-sync (2026-09-17).
rem Runs Sync-AntigravityProxy.ps1 (v3.7), which detects an active TUN
rem route and temporarily disables the DLL hijack to avoid double proxying.
rem Otherwise it SELF-HEALS after
rem Antigravity updates (restores version.dll / dbghelp.dll / config.json
rem from backup, then auto-calibrates the proxy port among 9 common apps
rem plus a dynamic full-port scan), then launches Antigravity.
rem Update happened -> just double-click this file as usual.
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Sync-AntigravityProxy.ps1"

rem #6: if the sync script reported an error (non-zero exit code), pause
rem so the user actually sees it before Antigravity launches.
if errorlevel 1 (
    echo.
    echo [WARN] Sync script reported an error ^(see output above / sync.log^).
    echo Antigravity will NOT be launched. Fix the issue and try again.
    pause
    exit /b 1
)

rem #3: launch from the NEWEST antigravity* dir, mirroring the script's
rem auto-detect fallback - a renamed install dir (e.g. antigravity2) no
rem longer breaks the launcher.
set "AGDIR=%LOCALAPPDATA%\Programs\antigravity"
if not exist "%AGDIR%\Antigravity.exe" (
    for /f "delims=" %%d in ('dir /b /ad /o-d "%LOCALAPPDATA%\Programs\antigravity*" 2^>nul') do (
        set "AGDIR=%LOCALAPPDATA%\Programs\%%d"
        goto :launch
    )
)
:launch
start "" "%AGDIR%\Antigravity.exe"
