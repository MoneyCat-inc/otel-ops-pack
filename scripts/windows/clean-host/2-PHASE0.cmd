@echo off
REM Clean-host E2E drill, stage 2 of 4: Phase 0 (outside the gate clock). ASCII-only. Accept the UAC prompt.
REM Copied into the guest by push-clean-host-drill.ps1; see docs/runbooks/clean-host-e2e.md
fltmc >nul 2>&1
if errorlevel 1 (
  powershell.exe -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
  exit /b
)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0clean-host-stage.ps1" -Stage phase0
echo.
echo Exit code: %ERRORLEVEL%
pause
