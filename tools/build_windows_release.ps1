# Windows 一键发布脚本：自动读取 pubspec.yaml 版本号并生成带版本号的 .msix 与 .exe 产物
$ErrorActionPreference = "Stop"

$repoRoot = Split-Path -Parent $PSScriptRoot
Set-Location $repoRoot

$pubspecPath = Join-Path $repoRoot "pubspec.yaml"
$pubspecContent = Get-Content -Path $pubspecPath -Raw -Encoding UTF8

if ($pubspecContent -notmatch "(?m)^version:\s*([0-9]+\.[0-9]+\.[0-9]+)(?:\+([0-9]+))?") {
    Write-Error "无法从 pubspec.yaml 解析 version 字段"
}

$appVersion = $Matches[1]
$msixVersion = "$appVersion.0"
$outputName = "auto_browser_v$appVersion"

# 同步更新 pubspec.yaml 中的 msix_version 与 output_name
$updatedPubspec = [regex]::Replace($pubspecContent, "(?m)^(\s*msix_version:\s*).+$", "`${1}$msixVersion")
$updatedPubspec = [regex]::Replace($updatedPubspec, "(?m)^(\s*output_name:\s*).+$", "`${1}$outputName")
if ($updatedPubspec -ne $pubspecContent) {
    [System.IO.File]::WriteAllText($pubspecPath, $updatedPubspec, (New-Object System.Text.UTF8Encoding($false)))
    Write-Host "已同步 pubspec.yaml -> msix_version: $msixVersion, output_name: $outputName"
}

Write-Host "开始构建 Windows Release..."
flutter build windows --release
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

Write-Host "开始打包 MSIX ($outputName.msix)..."
dart run msix:create
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

$packageExeScript = Join-Path $repoRoot "package_exe.ps1"
& powershell -NoProfile -ExecutionPolicy Bypass -File $packageExeScript
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

$downloadsDir = 'C:\Users\79277\Downloads'
if (-not (Test-Path $downloadsDir)) {
    $downloadsDir = Join-Path $env:USERPROFILE "Downloads"
}
$versionedExe = Join-Path $downloadsDir "$outputName.exe"
$msixPath = Join-Path $downloadsDir "$outputName.msix"
Write-Host "打包完成！"
Write-Host "  - MSIX: $msixPath"
Write-Host "  - EXE : $versionedExe"
