@echo off
chcp 65001 >nul
echo ========================================================
echo   Auok 浏览器 - 正在打包 MSIX 与 EXE
echo ========================================================
echo.

cd /d "%~dp0"

for /f "usebackq delims=" %%V in (`powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0package_exe.ps1" -SyncPubspecOnly`) do set APP_VERSION=%%V

if "%APP_VERSION%"=="" (
    echo [错误] 无法从 pubspec.yaml 读取版本号！
    goto :fail
)

echo 当前版本号: v%APP_VERSION%
echo [1/2] 正在执行: dart run msix:create (auto_browser_v%APP_VERSION%.msix) ...
echo.

call dart run msix:create
if errorlevel 1 goto :fail

echo.
echo [2/2] 正在生成独立可执行文件 auto_browser_v%APP_VERSION%.exe 至下载文件夹 ...
echo.

powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0package_exe.ps1"
if errorlevel 1 goto :fail

echo.
echo ========================================================
echo   [打包成功] 安装包与可执行文件已输出至下载文件夹:
echo   1. MSIX 安装包: C:\Users\79277\Downloads\auto_browser_v%APP_VERSION%.msix
echo   2. EXE 程序文件: C:\Users\79277\Downloads\auto_browser_v%APP_VERSION%.exe
echo ========================================================
goto :end

:fail
echo.
echo ========================================================
echo   [打包遇到问题] 请查看上方控制台错误日志
echo ========================================================

:end
echo.
if "%~1" neq "--no-pause" pause
