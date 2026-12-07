import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 服务端版本更新元数据
class AppUpdateInfo {
  final String latestVersion;
  final int latestBuildNumber;
  final bool forceUpdate;
  final String changelog;
  final String downloadUrl;
  final String? fileName;

  const AppUpdateInfo({
    required this.latestVersion,
    required this.latestBuildNumber,
    required this.forceUpdate,
    required this.changelog,
    required this.downloadUrl,
    this.fileName,
  });

  /// 用于「忽略此版本」持久化的唯一标识
  String get versionTag => '$latestVersion+$latestBuildNumber';
}

/// 版本检测结果（包含服务端更新包信息与本机当前版本）
class AppUpdateCheckResult {
  final AppUpdateInfo info;
  final String currentVersion;
  final int currentBuildNumber;

  const AppUpdateCheckResult({
    required this.info,
    required this.currentVersion,
    required this.currentBuildNumber,
  });
}

/// 应用启动与手动版本检测服务（拉取远程 version.json 后直接对接内置下载器）
class AppUpdateService {
  AppUpdateService._();

  /// 默认远程版本清单地址（优先探测 version.json，次选 update.html 内嵌清单）
  static const String defaultVersionUrl = 'http://test.txsj.ink/version.json';
  static const String fallbackUpdateHtmlUrl =
      'http://test.txsj.ink/update.html';
  static const String _ignoredVersionPrefsKey = 'auok_ignored_update_version';

  /// 与官方下载页一致的三端默认安装包直链
  static const Map<String, ({String url, String fileName})>
      _defaultOfficialPackages = {
    'windows': (
      url: 'http://test.txsj.ink/files/auto_browser.exe',
      fileName: 'auto_browser.exe',
    ),
    'android': (
      url: 'http://test.txsj.ink/files/auto_browser.apk',
      fileName: 'auto_browser.apk',
    ),
    'ios': (
      url: 'http://test.txsj.ink/files/auto_browser.ipa',
      fileName: 'auto_browser.ipa',
    ),
  };

  /// 比较远程版本是否高于当前版本（先比三段版本号，一致时再比 buildNumber）
  static bool isNewerVersion({
    required String currentVersion,
    required int currentBuildNumber,
    required String remoteVersion,
    required int remoteBuildNumber,
  }) {
    final curParts = _parseVersionParts(currentVersion);
    final remParts = _parseVersionParts(remoteVersion);
    final maxLen = curParts.length > remParts.length
        ? curParts.length
        : remParts.length;

    for (int i = 0; i < maxLen; i++) {
      final c = i < curParts.length ? curParts[i] : 0;
      final r = i < remParts.length ? remParts[i] : 0;
      if (r > c) return true;
      if (r < c) return false;
    }
    return remoteBuildNumber > currentBuildNumber;
  }

  static List<int> _parseVersionParts(String version) {
    final clean = version.trim().split('+').first.split('-').first;
    if (clean.isEmpty) return const [0];
    return clean
        .split('.')
        .map((seg) => int.tryParse(seg.trim()) ?? 0)
        .toList();
  }

  static String _currentPlatformKey() {
    if (kIsWeb) return 'web';
    if (Platform.isAndroid) return 'android';
    if (Platform.isIOS) return 'ios';
    if (Platform.isWindows) return 'windows';
    if (Platform.isMacOS) return 'macos';
    return Platform.operatingSystem;
  }

  /// 解析服务端 version.json 或 update.html 内嵌清单，并按当前运行平台提取下载地址
  static AppUpdateInfo? parseUpdateInfo(
    String rawBody, {
    String? platformKey,
  }) {
    try {
      String jsonText = rawBody.trim();
      if (jsonText.startsWith('<')) {
        final htmlMatch = RegExp(
          r'<script[^>]*id=["\x27]auok-version-data["\x27][^>]*>([\s\S]*?)</script>',
          caseSensitive: false,
        ).firstMatch(jsonText);
        if (htmlMatch == null) return null;
        jsonText = htmlMatch.group(1)?.trim() ?? '';
      }
      final decoded = jsonDecode(jsonText);
      if (decoded is! Map) return null;

      final latestVersion = (decoded['version'] ?? '').toString().trim();
      final latestBuild =
          int.tryParse((decoded['buildNumber'] ?? '0').toString().trim()) ?? 0;
      if (latestVersion.isEmpty) return null;

      final forceUpdate = decoded['forceUpdate'] == true;
      final changelog = (decoded['changelog'] ?? '').toString().trim();

      final targetKey = platformKey ?? _currentPlatformKey();
      String downloadUrl = '';
      String? fileName;

      final platforms = decoded['platforms'];
      if (platforms is Map && platforms[targetKey] is Map) {
        final plat = platforms[targetKey] as Map;
        downloadUrl = (plat['downloadUrl'] ?? '').toString().trim();
        final rawFile = plat['fileName']?.toString().trim();
        if (rawFile != null && rawFile.isNotEmpty) {
          fileName = rawFile;
        }
      }
      if (downloadUrl.isEmpty) {
        downloadUrl = (decoded['downloadUrl'] ?? '').toString().trim();
      }
      if (fileName == null && decoded['fileName'] != null) {
        final topFile = decoded['fileName'].toString().trim();
        if (topFile.isNotEmpty) fileName = topFile;
      }

      // 若清单中省略了当前平台 URL，则自动按官方下载页标准目录补全直链
      if (downloadUrl.isEmpty) {
        final official = _defaultOfficialPackages[targetKey];
        if (official != null) {
          downloadUrl = official.url;
          fileName ??= official.fileName;
        }
      }

      if (!downloadUrl.startsWith('http://') &&
          !downloadUrl.startsWith('https://')) {
        return null;
      }

      return AppUpdateInfo(
        latestVersion: latestVersion,
        latestBuildNumber: latestBuild,
        forceUpdate: forceUpdate,
        changelog: changelog.isEmpty ? '性能优化与已知问题修复' : changelog,
        downloadUrl: downloadUrl,
        fileName: fileName,
      );
    } catch (_) {
      return null;
    }
  }

  /// 标记指定版本为已忽略（非强制更新时启动不再重复弹窗提示）
  static Future<void> ignoreVersion(AppUpdateInfo info) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_ignoredVersionPrefsKey, info.versionTag);
    } catch (_) {}
  }

  /// 拉取远程版本清单并比对是否需要更新；无更新、网络异常或已忽略均返回 null
  static Future<AppUpdateCheckResult?> checkForUpdate({
    bool ignoreSkipped = false,
    http.Client? client,
    String? versionUrl,
    String? currentVersionOverride,
    int? currentBuildOverride,
    String? platformKey,
    Duration timeout = const Duration(seconds: 4),
  }) async {
    String curVersion;
    int curBuild;
    if (currentVersionOverride != null && currentBuildOverride != null) {
      curVersion = currentVersionOverride;
      curBuild = currentBuildOverride;
    } else {
      try {
        final pkg = await PackageInfo.fromPlatform();
        curVersion = pkg.version;
        curBuild = int.tryParse(pkg.buildNumber) ?? 0;
      } catch (_) {
        return null;
      }
    }

    final ownsClient = client == null;
    final httpClient = client ?? http.Client();
    Timer? timer;
    try {
      Future<http.Response?> fetchCandidate(String urlStr) async {
        final uri = Uri.parse(urlStr);
        final completer = Completer<http.Response?>();
        timer?.cancel();
        timer = Timer(timeout, () {
          if (!completer.isCompleted) completer.complete(null);
        });
        httpClient
            .get(uri, headers: const {'Accept': 'application/json, text/html'})
            .then((resp) {
              if (!completer.isCompleted) completer.complete(resp);
            })
            .catchError((_) {
              if (!completer.isCompleted) completer.complete(null);
            });
        return completer.future;
      }

      AppUpdateInfo? info;
      final primaryResp = await fetchCandidate(versionUrl ?? defaultVersionUrl);
      if (primaryResp != null && primaryResp.statusCode == 200) {
        info = parseUpdateInfo(
          utf8.decode(primaryResp.bodyBytes),
          platformKey: platformKey,
        );
      }
      if (info == null && versionUrl == null) {
        final fallbackResp = await fetchCandidate(fallbackUpdateHtmlUrl);
        if (fallbackResp != null && fallbackResp.statusCode == 200) {
          info = parseUpdateInfo(
            utf8.decode(fallbackResp.bodyBytes),
            platformKey: platformKey,
          );
        }
      }
      if (info == null) return null;

      final hasNewer = isNewerVersion(
        currentVersion: curVersion,
        currentBuildNumber: curBuild,
        remoteVersion: info.latestVersion,
        remoteBuildNumber: info.latestBuildNumber,
      );
      if (!hasNewer) return null;

      if (!ignoreSkipped && !info.forceUpdate) {
        try {
          final prefs = await SharedPreferences.getInstance();
          final ignoredTag = prefs.getString(_ignoredVersionPrefsKey);
          if (ignoredTag == info.versionTag) return null;
        } catch (_) {}
      }

      return AppUpdateCheckResult(
        info: info,
        currentVersion: curVersion,
        currentBuildNumber: curBuild,
      );
    } catch (_) {
      return null;
    } finally {
      timer?.cancel();
      if (ownsClient) {
        httpClient.close();
      }
    }
  }
}
