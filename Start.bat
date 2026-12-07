@echo off
chcp 65001 >nul
title Qwen4-Strata-Win11 控制台
cd /d "%~dp0"

where pwsh >nul 2>nul
if %errorlevel%==0 (
    pwsh -NoProfile -ExecutionPolicy Bypass -File "%~dp0main.ps1" %*
) else (
    powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0main.ps1" %*
)

if %errorlevel% neq 0 (
    echo.
    echo [异常退出] 错误码: %errorlevel%
    pause
)