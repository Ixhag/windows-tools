@echo off
setlocal EnableExtensions DisableDelayedExpansion
title Aria2 Downloader

rem --- Find aria2c.exe: next to this script first, then anywhere on PATH ---
set "ARIA=%~dp0aria2c.exe"
if not exist "%ARIA%" for /f "delims=" %%A in ('where aria2c.exe 2^>nul') do if not defined ARIA_FOUND set "ARIA=%%A" & set "ARIA_FOUND=1"
if not exist "%ARIA%" (
    echo Could not find aria2c.exe
    echo Keep this script in the same folder as aria2c.exe.
    pause
    exit /b 1
)

set "DEFAULT_DIR=%USERPROFILE%\Downloads"
set "DEFAULT_CONN=16"

rem --- Fixed settings ---
rem  --seed-time=0                  stop seeding and exit as soon as the download hits 100%%
rem  --file-allocation=none         start writing right away (falloc needs admin on Windows)
rem  --follow-torrent=mem           don't leave a leftover .torrent file in the download folder
rem  --bt-max-peers=100             connect to more peers than the default 55 (torrents)
rem  --bt-request-peer-speed-limit  keep looking for faster peers until this speed is reached
rem  --max-tries=5 --retry-wait=3   retry dropped mirror connections instead of giving up
rem  --check-integrity=true         if the file already exists, verify it and only fetch missing/bad parts
rem  --summary-interval=0           hide the periodic summary block, keep the live progress line
set "OPTS=--seed-time=0 --file-allocation=none --follow-torrent=mem --bt-max-peers=100 --bt-request-peer-speed-limit=10M --max-tries=5 --retry-wait=3 --check-integrity=true -k 1M --summary-interval=0 --console-log-level=warn"

:start
cls
echo ==========================================
echo            Aria2 Downloader
echo ==========================================
echo.
echo Paste a magnet link, a .torrent link, or a direct download URL.
echo.
set "LINK="
set /p "LINK=Link: "
if not defined LINK goto start
set "LINK=%LINK:"=%"

echo.
echo Download folder:
echo   [Enter]  default: %DEFAULT_DIR%
echo   B        browse for a folder
echo   or type / paste / drag a folder here
echo.
set "DIR="
set /p "DIR=Folder: "

if not defined DIR set "DIR=%DEFAULT_DIR%"
if /i "%DIR%"=="B" (
    set "DIR="
    for /f "usebackq delims=" %%I in (`powershell -NoProfile -Command "Add-Type -AssemblyName System.Windows.Forms; $f = New-Object System.Windows.Forms.FolderBrowserDialog; $f.SelectedPath = '%DEFAULT_DIR%'; if ($f.ShowDialog() -eq 'OK') { $f.SelectedPath }"`) do set "DIR=%%I"
)
if not defined DIR set "DIR=%DEFAULT_DIR%"

rem Remove quotes (from drag-and-drop) and fix a trailing backslash like D:\
set "DIR=%DIR:"=%"
if "%DIR:~-1%"=="\" set "DIR=%DIR%."

if not exist "%DIR%\" (
    mkdir "%DIR%" 2>nul || (
        echo Could not create "%DIR%"
        pause
        goto start
    )
)

:conn
echo.
set "CONN="
set /p "CONN=Connections 1-16 [Enter = %DEFAULT_CONN%]: "
if not defined CONN set "CONN=%DEFAULT_CONN%"
set /a "CONN_NUM=CONN" 2>nul
if "%CONN_NUM%"=="%CONN%" if %CONN_NUM% GEQ 1 if %CONN_NUM% LEQ 16 goto conn_ok
echo Please enter a number from 1 to 16.
goto conn
:conn_ok

cls
echo Downloading to: %DIR%
echo Connections:    %CONN%
echo (Seeding is off - aria2 exits as soon as the download completes.)
echo.
"%ARIA%" %OPTS% -x %CONN% -s %CONN% -d "%DIR%" "%LINK%"

echo.
if errorlevel 1 (echo Download ended with an error.) else (echo Download finished.)
echo.
echo Press any key to download another, or close this window.
pause >nul
goto start
