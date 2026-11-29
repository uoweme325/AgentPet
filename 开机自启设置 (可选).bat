@echo off
chcp 936 >nul 2>&1
setlocal
cd /d "%~dp0"

set "TARGET_DIR=%~dp0"
if "%TARGET_DIR:~-1%"=="\" set "TARGET_DIR=%TARGET_DIR:~0,-1%"
set "VBS_PATH=%TARGET_DIR%\launch.vbs"
rem 路径通过环境变量传给 PowerShell,规避特殊字符被命令行解释
set "AGENTPET_VBS=%VBS_PATH%"

rem ---------- 读取当前状态 ----------
set "STATE=unknown"
for /f "usebackq delims=" %%S in (`powershell -NoProfile -ExecutionPolicy Bypass -Command "$r = Get-ItemProperty -LiteralPath 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run' -Name 'AgentPet' -ErrorAction SilentlyContinue; if ($r) { 'on' } else { 'off' }"`) do set "STATE=%%S"
set "STATE_TEXT=状态未知"
if "%STATE%"=="on" set "STATE_TEXT=已开启"
if "%STATE%"=="off" set "STATE_TEXT=未开启"

:menu
echo ==============================================
echo       AgentPet 开机自启设置
echo ==============================================
echo 当前状态: %STATE_TEXT%
echo.
echo [1] 开启开机自启
echo [2] 关闭开机自启
echo [3] 退出
echo.
set "opt="
set /p "opt=请选择操作 [1/2/3]: "
if "%opt%"=="1" goto :enable
if "%opt%"=="2" goto :disable
if "%opt%"=="3" goto :done
if not defined opt goto :done
echo.
echo [提示] 无效的选项: "%opt%"
echo.
goto :menu

rem ---------- 开启 ----------
:enable
if not exist "%VBS_PATH%" goto :missing_vbs
powershell -NoProfile -ExecutionPolicy Bypass -Command "$k = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'; $p = $env:AGENTPET_VBS; if (-not (Test-Path -LiteralPath $p)) { exit 2 }; if (-not (Test-Path -LiteralPath $k)) { $null = New-Item -Path $k -Force }; $v = 'wscript.exe ' + [char]34 + $p + [char]34; $null = New-ItemProperty -LiteralPath $k -Name 'AgentPet' -Value $v -PropertyType String -Force; $chk = (Get-ItemProperty -LiteralPath $k -Name 'AgentPet').AgentPet; if ($chk -cne $v) { exit 3 }; exit 0" >nul
set "RC=%ERRORLEVEL%"
if not "%RC%"=="0" goto :enable_fail
echo.
echo [成功] 已开启开机自启，下次登录时自动运行 AgentPet。
echo        启动命令: wscript.exe "%VBS_PATH%"
echo        提示: 移动或重命名本文件夹后，请重新运行本脚本以更新路径。
pause
exit /b 0

:enable_fail
echo.
if "%RC%"=="2" goto :missing_vbs
if "%RC%"=="3" echo [错误] 注册表写入后校验失败，开机自启未生效。
if not "%RC%"=="3" echo [错误] 写入注册表失败，错误码: %RC%
echo        可尝试右键以当前用户身份重新运行本脚本。
pause
exit /b 1

rem ---------- 关闭 ----------
:disable
powershell -NoProfile -ExecutionPolicy Bypass -Command "$k = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'; $null = Remove-ItemProperty -LiteralPath $k -Name 'AgentPet' -Force -ErrorAction SilentlyContinue; $r = Get-ItemProperty -LiteralPath $k -Name 'AgentPet' -ErrorAction SilentlyContinue; if ($r) { exit 3 }; exit 0" >nul
set "RC=%ERRORLEVEL%"
if not "%RC%"=="0" goto :disable_fail
echo.
echo [成功] 已关闭开机自启。
pause
exit /b 0

:disable_fail
echo.
echo [错误] 关闭开机自启失败，错误码: %RC%
pause
exit /b 1

rem ---------- 异常与退出 ----------
:missing_vbs
echo.
echo [错误] 未找到启动脚本: "%VBS_PATH%"
echo 请重新解压完整的 AgentPet 压缩包后再试。
pause
exit /b 1

:done
endlocal
exit /b 0
