@echo off
rem PROMETHEUS - full regression shortcut (Windows, via Git Bash).
setlocal
cd /d "%~dp0"

where bash >nul 2>nul
if not %errorlevel%==0 (
    echo [WARN] bash not found in PATH.
    echo        Install Git for Windows, or run from WSL:
    echo        bash run_regress.sh
    pause
    exit /b 1
)

echo [PROMETHEUS] running full regression; this can take several minutes...
bash "run_regress.sh" %*
set "CODE=%ERRORLEVEL%"
echo [PROMETHEUS] regression exit=%CODE%
pause
exit /b %CODE%
