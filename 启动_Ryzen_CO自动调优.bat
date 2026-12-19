@echo off
chcp 65001 >nul
:: 直接启动独立管理员 PowerShell 窗口并立即退出 cmd，避免触发系统“终止批处理操作吗(Y/N)?”
set "TARGET_PS1=%~dp0bin\Ryzen_CO_AutoTune.ps1"
powershell -NoProfile -Command "$p=$env:TARGET_PS1; $arg='-NoProfile -ExecutionPolicy Bypass -File \"' + $p + '\"'; $isAdmin=([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator); if($isAdmin){Start-Process -FilePath 'powershell.exe' -ArgumentList $arg}else{Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList $arg}"
exit /b
