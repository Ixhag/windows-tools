@echo off
rem Launches gpg-tui.ps1 from the same folder. Uses PowerShell 7 if installed, else Windows PowerShell.
title GPG-TUI
where pwsh >nul 2>nul
if %errorlevel%==0 (
    pwsh -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0gpg-tui.ps1" %*
) else (
    powershell -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0gpg-tui.ps1" %*
)
