@echo off
chcp 936 >nul 2>&1
setlocal

set "DIR=%~dp0"
if "%DIR:~-1%"=="\" set "DIR=%DIR:~0,-1%"

if not exist "%DIR%\runtime\stop-agent.ps1" (
    echo [错误] 未找到退出脚本: "%DIR%\runtime\stop-agent.ps1"
    echo 请重新解压完整的 AgentPet 压缩包后再试。
    pause
    exit /b 1
)

powershell -NoProfile -ExecutionPolicy Bypass -File "%DIR%\runtime\stop-agent.ps1" -TargetDir "%DIR%"
echo.
pause
exit /b 0
