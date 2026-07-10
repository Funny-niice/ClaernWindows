@echo off
setlocal EnableExtensions

set "SCRIPT=%~dpn0.ps1"

if not exist "%SCRIPT%" (
    echo Missing script file:
    echo "%SCRIPT%"
    echo.
    pause
    exit /b 1
)

where powershell.exe >nul 2>nul
if errorlevel 1 (
    echo PowerShell was not found.
    echo.
    pause
    exit /b 1
)

powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT%"
set "EXITCODE=%ERRORLEVEL%"

echo.
pause
exit /b %EXITCODE%
