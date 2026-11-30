@echo off
REM Makes THIS PC accept a printer push from the technician's PC (no GUI needed).
REM Run from an administrator prompt (Splashtop Command Prompt normally is). Safe to run twice.
setlocal
set "HERE=%~dp0"
set "TARGET="
for /f "delims=" %%F in ('dir /b /o-n "%HERE%Enable-PushAcceptance.v*.ps1" 2^>nul') do if not defined TARGET set "TARGET=%HERE%%%F"
if not defined TARGET goto :nofile
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%TARGET%" %*
exit /b %ERRORLEVEL%

:nofile
echo Could not find Enable-PushAcceptance.v*.ps1 next to this file.
exit /b 2
