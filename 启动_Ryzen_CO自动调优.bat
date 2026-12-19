@echo off
chcp 65001 >nul
set "TARGET_PS1=%~dp0bin\Ryzen_CO_AutoTune.ps1"
if not exist "%TARGET_PS1%" (
    echo Script not found: %TARGET_PS1%
    pause
    exit /b 1
)
powershell -NoProfile -Command "$p=$env:TARGET_PS1; $arg='-NoProfile -ExecutionPolicy Bypass -File \"' + $p + '\"'; $isAdmin=([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator); if($isAdmin){Start-Process -FilePath 'powershell.exe' -ArgumentList $arg}else{Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList $arg}"
exit /b
