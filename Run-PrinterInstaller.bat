@echo off
rem Printer Installer - console launcher (the window launcher is Run-PrinterInstallerGui.bat).
rem One UAC prompt: this file re-starts itself as administrator, every stage then inherits that.
rem Menu: 1 Install, 2 Plan only (changes nothing), 3 Install from a file, 4 Undo a run.
setlocal EnableExtensions
set "HERE=%~dp0"
set "ENG=%HERE%engine"
set "PSRUN=powershell.exe -NoProfile -ExecutionPolicy Bypass -File"

fltmc >nul 2>&1
if errorlevel 1 goto :elevate
goto :menu

:elevate
set "SELF=%~f0"
powershell.exe -NoProfile -Command "Start-Process -FilePath $env:SELF -Verb RunAs"
exit /b 0

:menu
cls
echo ============================================================
echo   Printer Installer
echo ============================================================
echo.
echo   1  Install a printer
echo   2  Plan only - shows what would be done, changes nothing
echo   3  Install from a file you already downloaded
echo   4  Undo a run
echo   Q  Quit
echo.
set "CHOICE="
set /p "CHOICE=Choose 1-4 (Q to quit): "
if /i "%CHOICE%"=="Q" exit /b 0
if "%CHOICE%"=="1" goto :install
if "%CHOICE%"=="2" goto :planonly
if "%CHOICE%"=="3" goto :fromfile
if "%CHOICE%"=="4" goto :undo
goto :menu

:newrun
rem Run folder: %ProgramData%\RIT-PrinterInstaller\Runs\<PC>-<yyyyMMdd-HHmmss>-<4 hex>
set "PSCMD=(Get-Date -Format yyyyMMdd-HHmmss)+[char]45+[Convert]::ToString((Get-Random -Maximum 65536),16).PadLeft(4,[char]48)"
set "RUNNAME="
for /f "delims=" %%R in ('powershell.exe -NoProfile -Command "%PSCMD%"') do set "RUNNAME=%%R"
if not defined RUNNAME set "RUNNAME=run"
set "RUN=%ProgramData%\RIT-PrinterInstaller\Runs\%COMPUTERNAME%-%RUNNAME%"
mkdir "%RUN%" >nul 2>&1
echo.
echo Run folder: %RUN%
exit /b 0

:askprinter
echo.
echo Type the printer's IP address or name, or press Enter to search the network.
echo For a USB printer type: usb      For a shared printer type: \\server\queue
set "TARGET="
set /p "TARGET=Printer: "
set "TARGET=%TARGET:"=%"
set "FINDARGS="
if defined TARGET set "FINDARGS=-Target "%TARGET%""
exit /b 0

:install
set "MODE=install"
set "PKGARG="
call :askprinter
goto :go

:planonly
set "MODE=plan"
set "PKGARG="
call :askprinter
goto :go

:fromfile
set "MODE=install"
set "PKG="
echo.
set /p "PKG=Full path of the downloaded file or folder: "
set "PKG=%PKG:"=%"
if not defined PKG goto :menu
if exist "%PKG%" goto :pkgok
echo Not found: %PKG%
pause
goto :menu
:pkgok
set "PKGARG=-PackagePath "%PKG%""
call :askprinter
goto :go

:go
call :newrun
set "STAGE=1-Find"
%PSRUN% "%ENG%\1-Find.ps1" -RunRoot "%RUN%" %FINDARGS%
set "RC=%errorlevel%"
if not "%RC%"=="0" goto :stopped
set "STAGE=2-Identify"
%PSRUN% "%ENG%\2-Identify.ps1" -RunRoot "%RUN%"
set "RC=%errorlevel%"
if not "%RC%"=="0" goto :stopped
set "STAGE=3-Options"
%PSRUN% "%ENG%\3-Options.ps1" -RunRoot "%RUN%"
set "RC=%errorlevel%"
if not "%RC%"=="0" goto :stopped
set "STAGE=4-Decide"
%PSRUN% "%ENG%\4-Decide.ps1" -RunRoot "%RUN%"
set "RC=%errorlevel%"
if not "%RC%"=="0" goto :stopped
if "%MODE%"=="plan" goto :plandone
set "STAGE=Install-WithFallback"
%PSRUN% "%ENG%\Install-WithFallback.ps1" -RunRoot "%RUN%" %PKGARG%
set "RC=%errorlevel%"
if not "%RC%"=="0" goto :stopped
set "STAGE=9-Report"
%PSRUN% "%ENG%\9-Report.ps1" -RunRoot "%RUN%"
set "RC=%errorlevel%"
if not "%RC%"=="0" goto :stopped
echo.
echo ============================================================
echo   Done.
echo   Report     : %RUN%\report.txt
echo   Job card   : %RUN%\jobcard.txt
echo   Run folder : %RUN%
echo ============================================================
goto :end

:plandone
echo.
echo ============================================================
echo   Plan only - nothing was changed on this PC.
echo   Plan       : %RUN%\plan.json
echo   Run folder : %RUN%
echo ============================================================
goto :end

:stopped
echo.
if "%RC%"=="3" goto :declined
echo Stopped at %STAGE%, exit code %RC%.
echo See the messages above and %RUN%\run.log
goto :stoppedend
:declined
echo Stopped. Nothing more was done.
:stoppedend
echo Run folder : %RUN%
goto :end

:undo
echo.
echo Recent runs:
if exist "%ProgramData%\RIT-PrinterInstaller\Runs" dir /b /ad /o-d "%ProgramData%\RIT-PrinterInstaller\Runs"
echo.
set "UNDORUN="
set /p "UNDORUN=Run folder name or full path (Enter = cancel): "
set "UNDORUN=%UNDORUN:"=%"
if not defined UNDORUN goto :menu
set "RUN=%ProgramData%\RIT-PrinterInstaller\Runs\%UNDORUN%"
if exist "%UNDORUN%\created.json" set "RUN=%UNDORUN%"
if exist "%RUN%\created.json" goto :undook
echo No created.json in %RUN% - nothing to undo.
goto :end
:undook
set "STAGE=Undo"
%PSRUN% "%ENG%\Undo.ps1" -RunRoot "%RUN%"
set "RC=%errorlevel%"
if not "%RC%"=="0" goto :stopped
echo.
echo Undo finished. Run folder : %RUN%
goto :end

:end
echo.
pause
exit /b 0
