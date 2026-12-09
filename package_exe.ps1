param(
    [switch]$SyncPubspecOnly
)

$ErrorActionPreference = 'Stop'

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$pubspecPath = Join-Path $scriptDir 'pubspec.yaml'
$pubspecContent = Get-Content -Path $pubspecPath -Raw -Encoding UTF8
if ($pubspecContent -notmatch '(?m)^version:\s*([0-9]+\.[0-9]+\.[0-9]+)(?:\+([0-9]+))?') {
    Write-Error "无法从 pubspec.yaml 解析 version 字段"
    exit 1
}
$appVersion = $Matches[1]
$buildNum = if ($Matches[2]) { $Matches[2] } else { '0' }

if ($SyncPubspecOnly) {
    $msixVersion = "$appVersion.0"
    $outputName = "auto_browser_v$appVersion"
    $updated = [regex]::Replace($pubspecContent, '(?m)^(\s*msix_version:\s*).+$', "`${1}$msixVersion")
    $updated = [regex]::Replace($updated, '(?m)^(\s*output_name:\s*).+$', "`${1}$outputName")
    if ($updated -ne $pubspecContent) {
        [System.IO.File]::WriteAllText($pubspecPath, $updated, (New-Object System.Text.UTF8Encoding($false)))
    }
    Write-Output $appVersion
    exit 0
}

$releaseDir = Join-Path $scriptDir 'build\windows\x64\runner\Release'
$exeTarget = Join-Path $releaseDir 'auto_browser.exe'

if (-not (Test-Path $exeTarget)) {
    Write-Host "未找到 Release 构建产物，正在执行: flutter build windows --release ..."
    & flutter build windows --release
    if ($LASTEXITCODE -ne 0) {
        Write-Error "Flutter release build failed with exit code $LASTEXITCODE"
        exit 1
    }
}

$downloadsDir = 'C:\Users\79277\Downloads'
if (-not (Test-Path $downloadsDir)) {
    $downloadsDir = Join-Path $env:USERPROFILE 'Downloads'
}
$outExe = Join-Path $downloadsDir "auto_browser_v$appVersion.exe"

$tempDir = Join-Path $env:TEMP ('auok_pack_' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tempDir -Force | Out-Null

try {
    $stageDir = Join-Path $tempDir 'stage'
    New-Item -ItemType Directory -Path $stageDir -Force | Out-Null

    # 清理 Release 目录下的 WebView2 临时测试缓存
    Get-ChildItem -Path $releaseDir -Filter '*.WebView2' -Directory -ErrorAction SilentlyContinue | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue

    # 复制 Release 文件 (严格排除 msix、WebView2 缓存文件夹与调试文件)
    Get-ChildItem -Path $releaseDir | Where-Object { 
        $_.Name -notlike '*.msix' -and 
        $_.Name -notlike '*.WebView2' -and 
        $_.Name -notlike '*.pdb' -and
        $_.Name -notlike '*.exp' -and
        $_.Name -notlike '*.lib'
    } | Copy-Item -Destination $stageDir -Recurse -Force

    $zipPath = Join-Path $tempDir 'payload.zip'
    Compress-Archive -Path (Join-Path $stageDir '*') -DestinationPath $zipPath -Force

    $stamp = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds().ToString()
    $csPath = Join-Path $tempDir 'Launcher.cs'
    
    $csCode = @"
using System;
using System.IO;
using System.IO.Compression;
using System.Reflection;
using System.Diagnostics;

[assembly: AssemblyTitle("Auok Browser")]
[assembly: AssemblyProduct("Auok Browser")]
[assembly: AssemblyVersion("$appVersion.$buildNum")]
[assembly: AssemblyFileVersion("$appVersion.$buildNum")]

class Program {
    [STAThread]
    static void Main(string[] args) {
        try {
            string appDir = Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                "AuokBrowser",
                "v${appVersion}_${buildNum}_$stamp"
            );
            string exePath = Path.Combine(appDir, "auto_browser.exe");
            if (!File.Exists(exePath)) {
                if (Directory.Exists(appDir)) {
                    Directory.Delete(appDir, true);
                }
                Directory.CreateDirectory(appDir);
                string zipPath = Path.Combine(appDir, "payload.zip");
                using (Stream s = Assembly.GetExecutingAssembly().GetManifestResourceStream("payload.zip"))
                using (FileStream fs = File.Create(zipPath)) {
                    s.CopyTo(fs);
                }
                ZipFile.ExtractToDirectory(zipPath, appDir);
                File.Delete(zipPath);
            }
            ProcessStartInfo psi = new ProcessStartInfo(exePath);
            psi.WorkingDirectory = appDir;
            psi.UseShellExecute = false;
            string webviewArgs = "--disable-features=msEdgeAutomaticHttps,AutomaticHttps,HttpsFirstMode,HttpsUpgrades,msSmartScreenProtection,AutoupgradeMixedContent --ignore-certificate-errors --allow-running-insecure-content";
            psi.EnvironmentVariables["WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS"] = webviewArgs;
            string userDataDir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "AuokBrowser", "WebView2Data");
            psi.EnvironmentVariables["WEBVIEW2_USER_DATA_FOLDER"] = userDataDir;

            try {
                string hsts1 = Path.Combine(userDataDir, "EBWebView", "Default", "TransportSecurity");
                if (File.Exists(hsts1)) File.Delete(hsts1);
                string hsts2 = Path.Combine(userDataDir, "Default", "TransportSecurity");
                if (File.Exists(hsts2)) File.Delete(hsts2);
            } catch {}

            Process.Start(psi);
        } catch (Exception) {}
    }
}
"@

    [System.IO.File]::WriteAllText($csPath, $csCode, [System.Text.Encoding]::UTF8)

    $csc = 'C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe'
    if (-not (Test-Path $csc)) {
        $csc = 'C:\Windows\Microsoft.NET\Framework\v4.0.30319\csc.exe'
    }
    $ico = Join-Path $scriptDir 'windows\runner\resources\app_icon.ico'

    & $csc /nologo /target:winexe "/out:$outExe" /r:System.IO.Compression.dll /r:System.IO.Compression.FileSystem.dll "/win32icon:$ico" "/resource:$zipPath,payload.zip" "$csPath"

    if ($LASTEXITCODE -ne 0) {
        Write-Error "csc.exe 编译失败，退出码: $LASTEXITCODE"
        exit 1
    }
    Write-Host "已生成带版本号 EXE: $outExe"

}
finally {
    Remove-Item -Path $tempDir -Recurse -Force -ErrorAction SilentlyContinue
}
