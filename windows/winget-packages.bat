@echo off
setlocal

:: winget-packages.bat - Windows package installation using winget
:: Description: Installs the packages listed in winget-packages.txt.

set "LOG_PREFIX=[OS_SETUP]"
set "CONFIG_FILE=%~dp0winget-packages.txt"
set "OFFICE_CONFIG=%~dp0office365business.xml"
set "MODE=admin"
set /a OK=0, PRESENT=0, FAILED=0
set "FAILED_LIST="

if "%~1"=="" goto args_done
if /i "%~1"=="/packages" goto args_done
if /i "%~1"=="/user" set "MODE=user" & goto args_done
if /i "%~1"=="/check" set "MODE=check" & goto args_done
if /i "%~1"=="/help" goto help
if /i "%~1"=="-h" goto help
echo %LOG_PREFIX% Unknown argument: %~1
call :usage
exit /b 1
:args_done

where winget >nul 2>&1
if errorlevel 1 (
    echo %LOG_PREFIX% ERROR: winget not found. Install "App Installer" from the Microsoft Store.
    exit /b 1
)
if not exist "%CONFIG_FILE%" (
    echo %LOG_PREFIX% ERROR: winget-packages.txt not found.
    exit /b 1
)

if "%MODE%"=="check" goto run
net session >nul 2>&1
if errorlevel 1 (set "ELEVATED=0") else (set "ELEVATED=1")
if "%MODE%"=="admin" if "%ELEVATED%"=="0" (
    echo %LOG_PREFIX% ERROR: This script must be run as an Administrator.
    pause
    exit /b 1
)
if "%MODE%"=="user" if "%ELEVATED%"=="1" (
    echo %LOG_PREFIX% ERROR: /user must be run from a normal prompt, not as Administrator.
    pause
    exit /b 1
)

:run
for /f "usebackq eol=# tokens=1-3 delims=|" %%A in ("%CONFIG_FILE%") do (
    if "%MODE%"=="check" (
        call :check "%%A" "%%B"
    ) else if /i "%%C"=="%MODE%" (
        call :install "%%A" "%%B"
    )
)

echo.
if "%MODE%"=="check" (
    echo %LOG_PREFIX% Available: %OK%, unavailable: %FAILED%
) else (
    echo %LOG_PREFIX% Installed: %OK%, already present: %PRESENT%, failed: %FAILED%
)
if %FAILED% gtr 0 echo %LOG_PREFIX% Failed:%FAILED_LIST%
if "%MODE%"=="admin" echo %LOG_PREFIX% Now run "winget-packages.bat /user" from a normal prompt for Spotify.
if not "%MODE%"=="check" pause
if %FAILED% gtr 0 exit /b 1
exit /b 0

:install
echo.
echo %LOG_PREFIX% Installing %~1...
if /i "%~1"=="Microsoft.Office" (
    winget install --id "%~1" --exact --source %~2 --no-upgrade --accept-package-agreements --accept-source-agreements --disable-interactivity --override "/configure \"%OFFICE_CONFIG%\""
) else (
    winget install --id "%~1" --exact --source %~2 --silent --no-upgrade --accept-package-agreements --accept-source-agreements --disable-interactivity
)
set "RC=%errorlevel%"
:: Package already installed / no applicable upgrade
if "%RC%"=="-1978335135" set /a PRESENT+=1 & exit /b 0
if "%RC%"=="-1978335189" set /a PRESENT+=1 & exit /b 0
:: Installed, reboot needed to finish
if "%RC%"=="-1978334967" set "RC=0"
if "%RC%"=="0" set /a OK+=1 & exit /b 0
echo %LOG_PREFIX% ERROR: %~1 failed with code %RC%.
set /a FAILED+=1
set "FAILED_LIST=%FAILED_LIST% %~1"
exit /b 0

:check
winget show --id "%~1" --exact --source %~2 --accept-source-agreements --disable-interactivity >nul 2>&1
if errorlevel 1 (
    echo   MISSING  %~1
    set /a FAILED+=1
    set "FAILED_LIST=%FAILED_LIST% %~1"
) else (
    echo   OK       %~1
    set /a OK+=1
)
exit /b 0

:help
call :usage
exit /b 0

:usage
echo Usage: winget-packages.bat [flag]
echo Flags:
echo   /packages Install packages (default, needs Administrator).
echo   /user     Install packages that refuse to run elevated (normal prompt).
echo   /check    Only check that every package is available in winget.
echo   /help     Show this help message.
exit /b 0
