@echo off
rem PROMETHEUS - one-click offline observational console (Windows).
rem Read-only UI: binds 127.0.0.1, no external requests, no LLM, no API keys.
setlocal EnableExtensions
cd /d "%~dp0"

echo [PROMETHEUS] Offline Observational Console (Windows)
echo [PROMETHEUS] project: %CD%

if not exist "ui\index.html" (
    echo [ERROR] ui\index.html not found. Run this from the project root.
    pause
    exit /b 1
)

set "PY="
where python >nul 2>nul && set "PY=python"
if not defined PY (
    where py >nul 2>nul && set "PY=py -3"
)
if not defined PY (
    echo [ERROR] Python 3 not found in PATH.
    echo         Install Python 3, or run the regression shortcut instead:
    echo         run_regress.bat
    pause
    exit /b 1
)

if not exist "nim\outs\logs" mkdir "nim\outs\logs" >nul 2>nul

echo [INFO] launching read-only console at http://127.0.0.1:8765/
%PY% "ui\serve_ui.py" --open
set "CODE=%ERRORLEVEL%"
if not "%CODE%"=="0" (
    echo [WARN] console exited with code %CODE%
    echo        If the port is busy, run: %PY% ui\serve_ui.py --port 8766 --open
)
pause
exit /b %CODE%
