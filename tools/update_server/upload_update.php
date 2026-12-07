<?php
// Auok 浏览器发布后台接口：
// 1. 从提交参数或上传文件名中自动提取版本号
// 2. 删除对应平台在 files/ 中的旧版安装包
// 3. 保存带版本号的新安装包并更新同级目录 version.json
header('Content-Type: application/json; charset=utf-8');

// 请务必将此口令修改为你自己的高强度管理密码（与 update.html 页面中输入的口令一致）
$ADMIN_SECRET = 'lwd54088';

if ($_SERVER['REQUEST_METHOD'] !== 'POST') {
    http_response_code(405);
    echo json_encode(['ok' => false, 'error' => '仅支持 POST 请求'], JSON_UNESCAPED_UNICODE);
    exit;
}

$secret = trim($_POST['secret'] ?? '');
if ($ADMIN_SECRET === 'CHANGE_ME_AUOK_SECRET_2026' || !hash_equals($ADMIN_SECRET, $secret)) {
    http_response_code(403);
    echo json_encode(['ok' => false, 'error' => '管理口令错误或尚未修改 upload_update.php 默认口令'], JSON_UNESCAPED_UNICODE);
    exit;
}

/**
 * 从文件名提取三段语义化版本号（如 auto_browser_v1.2.1.apk -> 1.2.1）
 */
function extractVersionFromFilename(string $filename): string {
    if (preg_match('/v?(\d+\.\d+\.\d+)/i', $filename, $m)) {
        return $m[1];
    }
    return '';
}

/**
 * 清理指定目录中同平台后缀的所有历史旧包，避免旧包残留占用空间
 */
function removeOldPackagesByExt(string $dir, array $extensions): array {
    $removed = [];
    if (!is_dir($dir)) return $removed;
    $items = scandir($dir);
    if ($items === false) return $removed;
    foreach ($items as $item) {
        if ($item === '.' || $item === '..') continue;
        $fullPath = $dir . DIRECTORY_SEPARATOR . $item;
        if (!is_file($fullPath)) continue;
        $ext = strtolower(pathinfo($item, PATHINFO_EXTENSION));
        if (in_array($ext, $extensions, true)) {
            if (@unlink($fullPath)) {
                $removed[] = $item;
            }
        }
    }
    return $removed;
}

// 读取已有 version.json 以便保留本次未重新上传的平台信息与递增 buildNumber
$jsonPath = __DIR__ . DIRECTORY_SEPARATOR . 'version.json';
$existingData = [];
if (is_file($jsonPath)) {
    $rawExisting = @file_get_contents($jsonPath);
    $decoded = $rawExisting !== false ? json_decode($rawExisting, true) : null;
    if (is_array($decoded)) {
        $existingData = $decoded;
    }
}

// 优先采用表单填写的版本号；留空时自动从本次上传的文件名提取版本号
$version = trim($_POST['version'] ?? '');
if ($version === '') {
    foreach (['windows', 'android', 'ios'] as $field) {
        if (isset($_FILES[$field]) && $_FILES[$field]['error'] === UPLOAD_ERR_OK) {
            $detected = extractVersionFromFilename($_FILES[$field]['name'] ?? '');
            if ($detected !== '') {
                $version = $detected;
                break;
            }
        }
    }
}
$version = ltrim($version, 'vV');

if ($version === '' || !preg_match('/^\d+\.\d+\.\d+$/', $version)) {
    http_response_code(400);
    echo json_encode(['ok' => false, 'error' => '未能识别有效的三段式版本号（例如 1.2.1）'], JSON_UNESCAPED_UNICODE);
    exit;
}

$buildNumber = intval($_POST['buildNumber'] ?? 0);
if ($buildNumber <= 0) {
    $prevBuild = intval($existingData['buildNumber'] ?? 0);
    $buildNumber = $prevBuild > 0 ? $prevBuild + 1 : 1;
}

$changelog = trim($_POST['changelog'] ?? '');
$forceUpdate = ($_POST['forceUpdate'] ?? '0') === '1';

$filesDir = __DIR__ . DIRECTORY_SEPARATOR . 'files';
if (!is_dir($filesDir) && !mkdir($filesDir, 0755, true)) {
    http_response_code(500);
    echo json_encode(['ok' => false, 'error' => '无法创建 files 目录'], JSON_UNESCAPED_UNICODE);
    exit;
}

$scheme = (!empty($_SERVER['HTTPS']) && $_SERVER['HTTPS'] !== 'off') ? 'https' : 'http';
$host = $_SERVER['HTTP_HOST'] ?? 'test.txsj.ink';
$baseDir = rtrim(str_replace('\\', '/', dirname($_SERVER['SCRIPT_NAME'] ?? '/')), '/');
$baseUrl = $scheme . '://' . $host . $baseDir;

$platformsConfig = isset($existingData['platforms']) && is_array($existingData['platforms'])
    ? $existingData['platforms']
    : [];

$platformRules = [
    'windows' => ['allowedExt' => ['exe', 'msix'], 'cleanupExt' => ['exe', 'msix']],
    'android' => ['allowedExt' => ['apk'], 'cleanupExt' => ['apk']],
    'ios'     => ['allowedExt' => ['ipa'], 'cleanupExt' => ['ipa']],
];

$uploaded = [];
$removedAll = [];

foreach ($platformRules as $field => $rule) {
    if (!isset($_FILES[$field]) || $_FILES[$field]['error'] === UPLOAD_ERR_NO_FILE) {
        continue;
    }
    $file = $_FILES[$field];
    if ($file['error'] !== UPLOAD_ERR_OK) {
        http_response_code(400);
        echo json_encode(['ok' => false, 'error' => "$field 上传失败，错误码: " . $file['error']], JSON_UNESCAPED_UNICODE);
        exit;
    }

    $origName = $file['name'] ?? '';
    $ext = strtolower(pathinfo($origName, PATHINFO_EXTENSION));
    if (!in_array($ext, $rule['allowedExt'], true)) {
        http_response_code(400);
        echo json_encode(['ok' => false, 'error' => "$field 不支持的文件格式 .$ext"], JSON_UNESCAPED_UNICODE);
        exit;
    }

    // 上传前先清空同平台历史旧版安装包，保证 files/ 仅保留当前新版
    $removed = removeOldPackagesByExt($filesDir, $rule['cleanupExt']);
    foreach ($removed as $r) {
        $removedAll[] = $r;
    }

    // 如果文件名里没带当前版本号，统一自动规范为 auto_browser_v{version}.{ext}
    $fileVer = extractVersionFromFilename($origName);
    $destFileName = $fileVer !== ''
        ? ('auto_browser_v' . $fileVer . '.' . $ext)
        : ('auto_browser_v' . $version . '.' . $ext);

    $destPath = $filesDir . DIRECTORY_SEPARATOR . $destFileName;
    if (!move_uploaded_file($file['tmp_name'], $destPath)) {
        http_response_code(500);
        echo json_encode(['ok' => false, 'error' => "保存 $destFileName 失败，请检查目录写权限"], JSON_UNESCAPED_UNICODE);
        exit;
    }

    $platformsConfig[$field] = [
        'downloadUrl' => $baseUrl . '/files/' . $destFileName,
        'fileName' => $destFileName,
        'sizeBytes' => @filesize($destPath) ?: 0,
        'updatedAt' => gmdate('c'),
    ];
    $uploaded[] = $destFileName;
}

// 对本次未覆盖的平台确保至少存在合法默认节点
foreach (['windows' => 'auto_browser_v' . $version . '.exe', 'android' => 'auto_browser_v' . $version . '.apk', 'ios' => 'auto_browser_v' . $version . '.ipa'] as $pKey => $fallbackName) {
    if (!isset($platformsConfig[$pKey])) {
        $platformsConfig[$pKey] = [
            'downloadUrl' => $baseUrl . '/files/' . $fallbackName,
            'fileName' => $fallbackName,
        ];
    }
}

$versionJson = [
    'version' => $version,
    'buildNumber' => $buildNumber,
    'forceUpdate' => $forceUpdate,
    'changelog' => $changelog !== '' ? $changelog : ($existingData['changelog'] ?? '性能优化与问题修复'),
    'updatedAt' => gmdate('c'),
    'platforms' => $platformsConfig,
];

if (file_put_contents(
    $jsonPath,
    json_encode($versionJson, JSON_PRETTY_PRINT | JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES)
) === false) {
    http_response_code(500);
    echo json_encode(['ok' => false, 'error' => '写入 version.json 失败'], JSON_UNESCAPED_UNICODE);
    exit;
}

echo json_encode([
    'ok' => true,
    'version' => $version,
    'buildNumber' => $buildNumber,
    'removed' => $removedAll,
    'uploaded' => empty($uploaded) ? ['仅刷新 version.json'] : $uploaded,
], JSON_UNESCAPED_UNICODE);
