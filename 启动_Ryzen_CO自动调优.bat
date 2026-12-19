@echo off
chcp 65001 >nul
:: 自动申请管理员权限并按相对路径启动 bin\Ryzen_CO_AutoTune.ps1
net session >nul 2>&1
if %errorlevel% neq 0 (
    powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
    exit /b
)
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0bin\Ryzen_CO_AutoTune.ps1"
