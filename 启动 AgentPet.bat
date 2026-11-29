@echo off
chcp 936 >nul 2>&1
setlocal
cd /d "%~dp0"

if not exist "%~dp0launch.vbs" (
    echo [错误] 未找到启动脚本: "%~dp0launch.vbs"
    echo 请重新解压完整的 AgentPet 压缩包后再试。
    pause
    exit /b 1
)

start "" wscript.exe "%~dp0launch.vbs"
exit /b 0
