@echo off
:: dlr.cmd - DupeLocatR command-line shim (installed by winget, lives next to DupeLocatr.ps1)
:: Usage: dlr [folder]   |   dlr help
setlocal
set "SCRIPT=%~dp0DupeLocatr.ps1"
if not exist "%SCRIPT%" (
    echo [DupeLocatR] ERROR: DupeLocatr.ps1 not found next to dlr.cmd
    exit /b 1
)
set "HELP="
if /i "%~1"=="help" set "HELP=1"
if /i "%~1"=="-h" set "HELP=1"
if /i "%~1"=="--help" set "HELP=1"
if "%~1"=="-?" set "HELP=1"
if "%~1"=="/?" set "HELP=1"
if defined HELP (
    powershell -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT%" -Help
    exit /b
)
if "%~1"=="" (set "TARGET=%CD%") else set "TARGET=%~f1"
:normalize_slash
if not "%TARGET%"=="\\" if "%TARGET:~-2%"=="\\" (
    set "TARGET=%TARGET:~0,-1%"
    goto :normalize_slash
)
if "%TARGET:~-1%"=="\" set "TARGET=%TARGET%\"
powershell -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT%" -Path "%TARGET%"
set "RC=%ERRORLEVEL%"
endlocal & exit /b %RC%
