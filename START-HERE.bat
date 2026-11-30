@echo off
rem ============================================================================
rem  START-HERE.bat - Printer Installer. Double-click this file.
rem  Checks the folder is complete (not opened inside the zip), removes the
rem  "downloaded from the internet" mark from the tool's own files, then opens
rem  the window (Run-PrinterInstallerGui.bat, one administrator prompt).
rem  Pure ASCII, no BOM, CRLF. No ( ) blocks around %~dp0: a folder named
rem  "printer-installer (1)" must still work.
rem ============================================================================
set "PI_HERE=%~dp0"
title Printer Installer - start here

if not exist "%PI_HERE%Run-PrinterInstallerGui.bat" goto :not_extracted
if not exist "%PI_HERE%engine\PrinterInstaller.Common.psm1" goto :not_extracted
if not exist "%PI_HERE%gui\steps.json" goto :not_extracted

echo.
echo  Printer Installer
echo  -----------------
echo  Installs a printer (print and scan) on this PC. Windows will ask once
echo  for administrator rights. Nothing changes until you approve the plan.
echo.

rem Files from a downloaded zip carry Windows' "from the internet" mark. Remove
rem it from this folder only, so Windows does not block the tool's own scripts.
powershell -NoLogo -NoProfile -ExecutionPolicy Bypass -Command "Get-ChildItem -LiteralPath $env:PI_HERE -Recurse -File -ErrorAction SilentlyContinue | Unblock-File -ErrorAction SilentlyContinue"

call "%PI_HERE%Run-PrinterInstallerGui.bat"
exit /b

:not_extracted
echo.
echo  This folder is not complete.
echo.
echo  You probably opened START-HERE.bat from inside the zip file. Windows only
echo  shows the zip's contents; the other files are not really there.
echo.
echo  1. Close this window.
echo  2. Right-click the zip file and choose "Extract All...".
echo  3. Open the extracted folder and double-click START-HERE.bat again.
echo.
pause
exit /b 1
