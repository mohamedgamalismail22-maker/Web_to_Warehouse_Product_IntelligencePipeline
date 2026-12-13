@echo off
REM ---------------------------------------------------------------------------
REM  Daily ETL for the appliance_dw data warehouse (called by Task Scheduler).
REM  Exit codes: 0 OK, 1 failed, 2 loaded but ERROR checks failed,
REM              3 another run in progress, 4 configuration error.
REM  Extra arguments are passed to "python main.py run", e.g. run_etl.bat --only verify
REM ---------------------------------------------------------------------------
setlocal
cd /d "%~dp0"
set PYTHONUTF8=1
if not exist logs mkdir logs

if not exist ".venv\Scripts\python.exe" (
    echo [%date% %time%] ERROR: .venv not found in %~dp0 - see README section 4 >> logs\scheduler_stdout.log
    exit /b 4
)

echo [%date% %time%] ETL started >> logs\scheduler_stdout.log
".venv\Scripts\python.exe" main.py run %* >> logs\scheduler_stdout.log 2>&1
set RC=%ERRORLEVEL%
echo [%date% %time%] ETL finished with exit code %RC% >> logs\scheduler_stdout.log
exit /b %RC%
