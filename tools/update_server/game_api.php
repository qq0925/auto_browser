<?php
// 允许本地网页（file:// / WebView）跨域请求
header('Access-Control-Allow-Origin: *');
header('Access-Control-Allow-Methods: GET, POST, OPTIONS');
header('Access-Control-Allow-Headers: Content-Type');
header('Content-Type: application/json; charset=utf-8');
header('Cache-Control: no-store, no-cache, must-revalidate');

if ($_SERVER['REQUEST_METHOD'] === 'OPTIONS') {
    exit;
}

$dataFile = __DIR__ . '/games_data.json';
$rateLimitFile = sys_get_temp_dir() . '/auok_game_apply_rate.json';
// 【务必修改】请替换为高强度管理密码
$adminPwd = 'lwd54088';

function response($code, $msg, $data = null) {
    echo json_encode(array('code' => $code, 'msg' => $msg, 'data' => $data), JSON_UNESCAPED_UNICODE);
    exit;
}

// 严格校验只允许 http / https 网址，防止 javascript: 等 XSS 注入
function isValidHttpUrl($url) {
    if (!filter_var($url, FILTER_VALIDATE_URL)) {
        return false;
    }
    $scheme = strtolower((string) parse_url($url, PHP_URL_SCHEME));
    return $scheme === 'http' || $scheme === 'https';
}

// 规范化并校验可选的手动 Logo 图片链接（留空表示由前台自动获取网站 Logo）
function normalizeLogoUrl($rawLogo) {
    $logo = trim(preg_replace('/\s+/', '', (string) $rawLogo));
    if ($logo === '') {
        return array('ok' => true, 'logo' => '');
    }
    if (!preg_match('/^[a-z][a-z0-9+\-.]*:\/\//i', $logo)) {
        $logo = 'https://' . $logo;
    }
    if (!isValidHttpUrl($logo)) {
        return array('ok' => false, 'msg' => 'Logo 链接仅支持 http:// 或 https:// 网址');
    }
    if (strlen($logo) > 512) {
        return array('ok' => false, 'msg' => 'Logo 链接过长（最多 512 字符）');
    }
    return array('ok' => true, 'logo' => $logo);
}

// 探测单条 URL 的 HTTP 状态码（返回 0 表示连接失败/超时）
function checkUrlStatus($targetUrl) {
    if (!function_exists('curl_init')) {
        $headers = @get_headers($targetUrl);
        if ($headers && preg_match('/HTTP\/\d\.\d\s+(\d+)/', $headers[0], $m)) {
            return intval($m[1]);
        }
        return 0;
    }

    $headers = array(
        'Accept: text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
        'Accept-Language: zh-CN,zh;q=0.9,en;q=0.8'
    );

    $ch = curl_init($targetUrl);
    curl_setopt($ch, CURLOPT_RETURNTRANSFER, true);
    curl_setopt($ch, CURLOPT_FOLLOWLOCATION, true);
    curl_setopt($ch, CURLOPT_MAXREDIRS, 5);
    curl_setopt($ch, CURLOPT_CONNECTTIMEOUT, 5);
    curl_setopt($ch, CURLOPT_TIMEOUT, 8);
    curl_setopt($ch, CURLOPT_SSL_VERIFYPEER, false);
    curl_setopt($ch, CURLOPT_SSL_VERIFYHOST, false);
    curl_setopt($ch, CURLOPT_COOKIEFILE, ''); // 启用内存 Cookie，防止跳转丢失状态
    curl_setopt($ch, CURLOPT_HTTPHEADER, $headers);
    curl_setopt($ch, CURLOPT_USERAGENT, 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36');

    // 1. 先尝试轻量 HEAD 请求
    curl_setopt($ch, CURLOPT_NOBODY, true);
    curl_exec($ch);
    $httpCode = intval(curl_getinfo($ch, CURLINFO_HTTP_CODE));

    // 2. 只要 HEAD 未返回 2xx/3xx（部分 CDN/静态站对 HEAD 返回 404/403/405/0），立刻回退 GET 二次确认
    if ($httpCode < 200 || $httpCode >= 400) {
        curl_setopt($ch, CURLOPT_NOBODY, false);
        curl_setopt($ch, CURLOPT_HTTPGET, true);
        curl_exec($ch);
        $httpCode = intval(curl_getinfo($ch, CURLINFO_HTTP_CODE));
    }

    curl_close($ch);
    return $httpCode;
}

// 判断状态码是否代表有效页面（排除 0 连接失败、404 不存在、410 已删除、5xx 服务器异常）
function isReachableCode($code) {
    return ($code >= 200 && $code < 400) || in_array($code, array(401, 403));
}

// 解析并探测最佳可用协议头（无协议头时先测 https://，失败或 404 再测 http://）
function resolveValidUrl($rawUrl) {
    $rawUrl = trim(preg_replace('/\s+/', '', $rawUrl));
    if ($rawUrl === '') {
        return array('ok' => false, 'msg' => '游戏网址不能为空');
    }

    // 情况 A：已带协议头，直接验证协议与连通性
    if (preg_match('/^[a-z][a-z0-9+\-.]*:\/\//i', $rawUrl)) {
        if (!isValidHttpUrl($rawUrl)) {
            return array('ok' => false, 'msg' => '仅支持 http:// 或 https:// 网址');
        }
        $code = checkUrlStatus($rawUrl);
        if (isReachableCode($code)) {
            return array('ok' => true, 'url' => $rawUrl);
        }
        $reason = $code === 0 ? '网站无法连接或超时' : "网站返回异常状态码 ({$code})";
        return array('ok' => false, 'msg' => $reason);
    }

    // 情况 B：未带协议头，先试 https://，若不可达再回退试 http://
    $httpsUrl = 'https://' . $rawUrl;
    if (!isValidHttpUrl($httpsUrl)) {
        return array('ok' => false, 'msg' => '请输入合法的域名或网址');
    }

    $httpsCode = checkUrlStatus($httpsUrl);
    if (isReachableCode($httpsCode)) {
        return array('ok' => true, 'url' => $httpsUrl);
    }

    $httpUrl = 'http://' . $rawUrl;
    $httpCode = checkUrlStatus($httpUrl);
    if (isReachableCode($httpCode)) {
        return array('ok' => true, 'url' => $httpUrl);
    }

    return array('ok' => false, 'msg' => "网址无法访问或不存在 [HTTPS:{$httpsCode} / HTTP:{$httpCode}]");
}

// 统一标准化 URL 用于去重比对（忽略协议差异，防止 http 与 https 重复收录同一站点）
function normalizeUrlKey($url) {
    $clean = preg_replace('/^https?:\/\//i', '', strtolower(trim($url)));
    return rtrim($clean, '/');
}

// 校验管理密码（防时序攻击）
function verifyAdminPwd($inputPwd, $adminPwd) {
    if (!is_string($inputPwd) || $inputPwd === '') {
        return false;
    }
    return function_exists('hash_equals')
        ? hash_equals($adminPwd, $inputPwd)
        : ($inputPwd === $adminPwd);
}

// 单 IP 提交频率限制（30 秒内最多提交 1 次）
function checkApplyRateLimit($rateLimitFile) {
    $ip = isset($_SERVER['REMOTE_ADDR']) ? $_SERVER['REMOTE_ADDR'] : 'unknown';
    $now = time();
    $fp = @fopen($rateLimitFile, 'c+');
    if (!$fp) {
        return; // 临时目录不可写时不阻断正常业务
    }
    if (flock($fp, LOCK_EX)) {
        $raw = stream_get_contents($fp);
        $records = json_decode($raw, true);
        if (!is_array($records)) {
            $records = array();
        }
        // 清理 5 分钟前的过期记录
        foreach ($records as $k => $ts) {
            if ($now - intval($ts) > 300) {
                unset($records[$k]);
            }
        }
        if (isset($records[$ip]) && ($now - intval($records[$ip])) < 30) {
            $wait = 30 - ($now - intval($records[$ip]));
            flock($fp, LOCK_UN);
            fclose($fp);
            response(429, '提交过于频繁，请 ' . $wait . ' 秒后再试');
        }
        $records[$ip] = $now;
        ftruncate($fp, 0);
        rewind($fp);
        fwrite($fp, json_encode($records));
        fflush($fp);
        flock($fp, LOCK_UN);
    }
    fclose($fp);
}

// 确保数据文件存在
function ensureDataFile($dataFile) {
    if (!file_exists($dataFile)) {
        if (!is_writable(dirname($dataFile))) {
            response(500, '服务器目录无写入权限，请检查目录权限');
        }
        $initData = array(
            array(
                'id' => 'init_1',
                'name' => '2048小游戏',
                'url' => 'https://play2048.co/',
                'page' => 1,
                'status' => 'approved',
                'time' => date('Y-m-d H:i:s')
            ),
            array(
                'id' => 'init_2',
                'name' => '小恐龙跑酷',
                'url' => 'https://chromedino.com/',
                'page' => 2,
                'status' => 'approved',
                'time' => date('Y-m-d H:i:s')
            )
        );
        @file_put_contents($dataFile, json_encode($initData, JSON_UNESCAPED_UNICODE | JSON_PRETTY_PRINT), LOCK_EX);
    }
}

// 带共享锁读取列表
function readGames($dataFile) {
    ensureDataFile($dataFile);
    $fp = @fopen($dataFile, 'r');
    if (!$fp) {
        return array();
    }
    flock($fp, LOCK_SH);
    $raw = stream_get_contents($fp);
    flock($fp, LOCK_UN);
    fclose($fp);
    $list = json_decode($raw, true);
    return is_array($list) ? $list : array();
}

// 带排他锁的原子读-改-写，杜绝并发写覆盖丢数据
function mutateGames($dataFile, $callback) {
    ensureDataFile($dataFile);
    $fp = @fopen($dataFile, 'c+');
    if (!$fp) {
        response(500, '无法打开数据文件，请检查 games_data.json 写入权限');
    }
    if (!flock($fp, LOCK_EX)) {
        fclose($fp);
        response(500, '服务器繁忙，请稍后重试');
    }

    $raw = stream_get_contents($fp);
    $list = json_decode($raw, true);
    if (!is_array($list)) {
        $list = array();
    }

    $result = $callback($list);
    if ($result === false) {
        flock($fp, LOCK_UN);
        fclose($fp);
        return false;
    }

    $encoded = json_encode(array_values($list), JSON_UNESCAPED_UNICODE | JSON_PRETTY_PRINT);
    ftruncate($fp, 0);
    rewind($fp);
    $written = fwrite($fp, $encoded);
    fflush($fp);
    flock($fp, LOCK_UN);
    fclose($fp);

    if ($written === false) {
        response(500, '保存失败，请检查磁盘空间和文件权限');
    }
    return $result;
}

$action = isset($_REQUEST['action']) ? $_REQUEST['action'] : '';

switch ($action) {
    // 前台接口：仅返回已上架数据，不暴露待审核与已拒绝条目
    case 'list':
        $list = readGames($dataFile);
        $approved = array();
        foreach ($list as $item) {
            if (isset($item['status']) && $item['status'] === 'approved') {
                $approved[] = $item;
            }
        }
        response(200, 'success', $approved);
        break;

    // 后台接口：校验管理密码后返回全部状态记录
    case 'admin_list':
        $pwd = isset($_POST['pwd']) ? $_POST['pwd'] : '';
        if (!verifyAdminPwd($pwd, $adminPwd)) {
            response(403, '管理密码错误');
        }
        response(200, 'success', readGames($dataFile));
        break;

    // 前台用户提交收录申请
    case 'apply':
        $name = trim(isset($_POST['name']) ? $_POST['name'] : '');
        $rawUrl = trim(isset($_POST['url']) ? $_POST['url'] : '');
        $rawLogo = isset($_POST['logo']) ? $_POST['logo'] : '';
        $page = intval(isset($_POST['page']) ? $_POST['page'] : 2);

        if ($name === '' || $rawUrl === '') {
            response(400, '游戏名称和网址不能为空');
        }

        $logoCheck = normalizeLogoUrl($rawLogo);
        if (!$logoCheck['ok']) {
            response(400, $logoCheck['msg']);
        }
        $logo = $logoCheck['logo'];

        // 先探测网址可达性并自动确定协议头（https -> http）
        $probe = resolveValidUrl($rawUrl);
        if (!$probe['ok']) {
            response(400, $probe['msg']);
        }
        $url = $probe['url'];

        if ($page !== 1 && $page !== 2) {
            $page = 2;
        }

        checkApplyRateLimit($rateLimitFile);

        $urlKey = normalizeUrlKey($url);
        $errorMsg = '';

        $ok = mutateGames($dataFile, function (&$list) use ($name, $url, $logo, $page, $urlKey, &$errorMsg) {
            $pendingCount = 0;
            foreach ($list as $item) {
                if (isset($item['status']) && $item['status'] === 'pending') {
                    $pendingCount++;
                }
                if (isset($item['url']) && normalizeUrlKey($item['url']) === $urlKey && (!isset($item['status']) || $item['status'] !== 'rejected')) {
                    $errorMsg = '该网址已在收录列表或审核队列中';
                    return false;
                }
            }
            if ($pendingCount >= 100) {
                $errorMsg = '当前待审核队列已满，请稍后再试';
                return false;
            }

            $safeName = function_exists('mb_substr') ? mb_substr($name, 0, 20, 'UTF-8') : substr($name, 0, 20);
            array_unshift($list, array(
                'id' => uniqid('game_'),
                'name' => $safeName,
                'url' => $url,
                'logo' => $logo,
                'page' => $page,
                'status' => 'pending',
                'time' => date('Y-m-d H:i:s')
            ));
            return true;
        });

        if ($ok === false) {
            response(400, $errorMsg !== '' ? $errorMsg : '提交失败');
        }
        response(200, "申请已提交（已识别为 {$url}），等待管理员审核");
        break;

    // 后台直接添加并立即上架
    case 'admin_add':
        $pwd = isset($_POST['pwd']) ? $_POST['pwd'] : '';
        if (!verifyAdminPwd($pwd, $adminPwd)) {
            response(403, '管理密码错误');
        }
        $name = trim(isset($_POST['name']) ? $_POST['name'] : '');
        $rawUrl = trim(isset($_POST['url']) ? $_POST['url'] : '');
        $rawLogo = isset($_POST['logo']) ? $_POST['logo'] : '';
        $page = intval(isset($_POST['page']) ? $_POST['page'] : 1);

        if ($name === '' || $rawUrl === '') {
            response(400, '游戏名称和网址不能为空');
        }

        $logoCheck = normalizeLogoUrl($rawLogo);
        if (!$logoCheck['ok']) {
            response(400, $logoCheck['msg']);
        }
        $logo = $logoCheck['logo'];

        $probe = resolveValidUrl($rawUrl);
        if (!$probe['ok']) {
            response(400, $probe['msg']);
        }
        $url = $probe['url'];

        if ($page !== 1 && $page !== 2) {
            $page = 1;
        }

        $urlKey = normalizeUrlKey($url);
        $errorMsg = '';

        $ok = mutateGames($dataFile, function (&$list) use ($name, $url, $logo, $page, $urlKey, &$errorMsg) {
            foreach ($list as $item) {
                if (isset($item['url']) && normalizeUrlKey($item['url']) === $urlKey && (!isset($item['status']) || $item['status'] !== 'rejected')) {
                    $errorMsg = '该网址已在收录列表或审核队列中';
                    return false;
                }
            }
            $safeName = function_exists('mb_substr') ? mb_substr($name, 0, 20, 'UTF-8') : substr($name, 0, 20);
            array_unshift($list, array(
                'id' => uniqid('game_'),
                'name' => $safeName,
                'url' => $url,
                'logo' => $logo,
                'page' => $page,
                'status' => 'approved',
                'time' => date('Y-m-d H:i:s')
            ));
            return true;
        });

        if ($ok === false) {
            response(400, $errorMsg !== '' ? $errorMsg : '添加失败');
        }
        response(200, "已直接添加并上架（{$url}）");
        break;

    // 后台审核 / 删除 / 切屏 / 同屏调序
    case 'audit':
        $pwd = isset($_POST['pwd']) ? $_POST['pwd'] : '';
        if (!verifyAdminPwd($pwd, $adminPwd)) {
            response(403, '管理密码错误');
        }

        $id = isset($_POST['id']) ? $_POST['id'] : '';
        $decision = isset($_POST['decision']) ? $_POST['decision'] : '';
        $targetPage = isset($_POST['page']) ? intval($_POST['page']) : 0;
        $idsJson = isset($_POST['ids']) ? $_POST['ids'] : '';
        $rawLogo = isset($_POST['logo']) ? $_POST['logo'] : '';

        $statusCode = 200;
        $statusMsg = '操作成功，前台页面已同步更新';

        $ok = mutateGames($dataFile, function (&$list) use ($id, $decision, $targetPage, $idsJson, $rawLogo, &$statusCode, &$statusMsg) {
            // 同组（同状态同屏）按新 ID 顺序重排所在槽位，不影响其余数据顺序
            if ($decision === 'reorder') {
                $orderedIds = json_decode($idsJson, true);
                if (!is_array($orderedIds) || empty($orderedIds)) {
                    $statusCode = 400;
                    $statusMsg = '排序参数无效';
                    return false;
                }

                $idSet = array();
                foreach ($orderedIds as $oid) {
                    $idStr = strval($oid);
                    if ($idStr !== '') {
                        $idSet[$idStr] = true;
                    }
                }

                $slotIndexes = array();
                $itemsById = array();
                foreach ($list as $idx => $entry) {
                    $eid = isset($entry['id']) ? strval($entry['id']) : '';
                    if ($eid !== '' && isset($idSet[$eid])) {
                        $slotIndexes[] = $idx;
                        $itemsById[$eid] = $entry;
                    }
                }

                if (empty($slotIndexes)) {
                    $statusCode = 404;
                    $statusMsg = '未找到需要排序的记录';
                    return false;
                }

                $writePos = 0;
                foreach ($orderedIds as $oid) {
                    $idStr = strval($oid);
                    if (isset($itemsById[$idStr]) && isset($slotIndexes[$writePos])) {
                        $list[$slotIndexes[$writePos]] = $itemsById[$idStr];
                        unset($itemsById[$idStr]);
                        $writePos++;
                    }
                }
                $statusMsg = '位置已更新，前台页面已同步更新';
                return true;
            }

            $found = false;
            foreach ($list as $k => &$item) {
                if ($item['id'] === $id) {
                    $found = true;
                    if ($decision === 'approve') {
                        $item['status'] = 'approved';
                    } elseif ($decision === 'reject') {
                        $item['status'] = 'rejected';
                    } elseif ($decision === 'delete') {
                        array_splice($list, $k, 1);
                    } elseif ($decision === 'move_page') {
                        if ($targetPage !== 1 && $targetPage !== 2) {
                            $statusCode = 400;
                            $statusMsg = '目标页码无效';
                            return false;
                        }
                        $item['page'] = $targetPage;
                    } elseif ($decision === 'update_logo') {
                        $logoCheck = normalizeLogoUrl($rawLogo);
                        if (!$logoCheck['ok']) {
                            $statusCode = 400;
                            $statusMsg = $logoCheck['msg'];
                            return false;
                        }
                        $item['logo'] = $logoCheck['logo'];
                    } else {
                        $statusCode = 400;
                        $statusMsg = '无效的操作指令';
                        return false;
                    }
                    break;
                }
            }
            unset($item);

            if (!$found) {
                $statusCode = 404;
                $statusMsg = '未找到该记录';
                return false;
            }
            return true;
        });

        if ($ok === false) {
            response($statusCode, $statusMsg);
        }
        response(200, $statusMsg);
        break;

    default:
        response(400, '未知请求');
}
