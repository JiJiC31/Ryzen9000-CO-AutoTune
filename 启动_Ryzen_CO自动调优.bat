@echo off
chcp 65001 >nul 2>nul
if exist "%~dp0bin\Ryzen_CO_AutoTune.ps1" goto :launch
echo Script not found: "%~dp0bin\Ryzen_CO_AutoTune.ps1"
pause
exit /b 1
:launch
start "" powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0bin\Ryzen_CO_AutoTune.ps1" %*
exit /b 0
