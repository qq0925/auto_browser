import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as path;
import 'package:shared_preferences/shared_preferences.dart';
import '../models/download_task.dart';
import '../services/background_keep_alive_service.dart';
import '../services/download_service.dart';

/// 全局多任务下载状态管理器
/// 支持断点续传、并发控制、Cookie/UA鉴权、持久化与实时速率监测
class DownloadProvider with ChangeNotifier {
  static const String _storageKey = 'auok_download_tasks_v1';
  static int _taskIdCounter = 0;

  final List<DownloadTask> _tasks = [];
  bool _isInitialized = false;
  bool _isDisposed = false;
  late final Future<void> _initFuture;

  // 最大并发下载数
  int maxConcurrentDownloads = 3;

  // 运行中的连接和数据流句柄
  final Map<String, HttpClientRequest> _activeRequests = {};
  final Map<String, StreamSubscription<List<int>>> _activeSubscriptions = {};
  final Map<String, IOSink> _activeSinks = {};

  // 速率统计辅助数据
  final Map<String, int> _lastBytes = {};
  final Map<String, DateTime> _lastTime = {};

  // UI 更新节流时间戳
  DateTime _lastNotifyTime = DateTime.now();

  List<DownloadTask> get tasks => List.unmodifiable(_tasks);

  /// 正在下载中的任务列表
  List<DownloadTask> get activeDownloads => _tasks
      .where((t) =>
          t.status == DownloadStatus.downloading ||
          t.status == DownloadStatus.pending)
      .toList();

  /// 活跃任务总数（用于在AppBar等位置展示角标）
  int get activeCount => _tasks
      .where((t) =>
          t.status == DownloadStatus.downloading ||
          t.status == DownloadStatus.pending)
      .length;

  /// 已完成任务列表
  List<DownloadTask> get completedTasks =>
      _tasks.where((t) => t.status == DownloadStatus.completed).toList();

  DownloadProvider() {
    _initFuture = _init();
  }

  /// 供测试和启动流程显式等待异步初始化完成
  Future<void> ensureInitialized() => _initFuture;

  void _safeNotifyListeners() {
    unawaited(BackgroundKeepAliveService.syncDownloadCount(activeCount));
    if (!_isDisposed) {
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _isDisposed = true;
    unawaited(BackgroundKeepAliveService.syncDownloadCount(0));
    for (final taskId in _activeSubscriptions.keys.toList()) {
      _cleanupTaskHandles(taskId);
    }
    for (final taskId in _activeRequests.keys.toList()) {
      _cleanupTaskHandles(taskId);
    }
    for (final taskId in _activeSinks.keys.toList()) {
      _cleanupTaskHandles(taskId);
    }
    super.dispose();
  }

  /// 初始化并加载持久化的下载任务列表
  Future<void> _init() async {
    if (_isInitialized) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final jsonStr = prefs.getString(_storageKey);
      if (jsonStr != null && jsonStr.isNotEmpty) {
        final List<dynamic> list = jsonDecode(jsonStr);
        _tasks.clear();
        for (var item in list) {
          try {
            final task = DownloadTask.fromJson(item as Map<String, dynamic>);
            if (task.status == DownloadStatus.completed) {
              final file = File(task.filePath);
              if (!file.existsSync()) {
                task.error = '文件已被移动或删除';
              }
            }
            _tasks.add(task);
          } catch (e) {
            debugPrint('解析下载任务异常: $e');
          }
        }
      }
    } catch (e) {
      debugPrint('加载下载任务历史失败: $e');
    } finally {
      _isInitialized = true;
      _safeNotifyListeners();
      // 唤醒重启前仍处于等待队列中的任务
      if (!_isDisposed) {
        _scheduleNextPendingTask();
      }
    }
  }

  /// 保存任务列表到本地存储
  Future<void> _saveTasks() async {
    if (_isDisposed) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final jsonList = _tasks.map((t) => t.toJson()).toList();
      await prefs.setString(_storageKey, jsonEncode(jsonList));
    } catch (e) {
      debugPrint('保存下载任务失败: $e');
    }
  }

  /// 同时避开磁盘已有文件与正在队列中占用的路径，防止并发写入同一 .part 文件
  Future<String> _resolveUniquePath(
    String desiredPath, {
    String? excludeTaskId,
  }) async {
    String candidate = await DownloadService.getUniqueFilePath(desiredPath);
    final dir = path.dirname(desiredPath);
    final ext = path.extension(desiredPath);
    final baseName = path.basenameWithoutExtension(desiredPath);

    int suffix = 1;
    while (_tasks.any((t) =>
        t.id != excludeTaskId &&
        (t.filePath == candidate || t.tempPath == '$candidate.part'))) {
      final nextDesired = path.join(dir, '$baseName($suffix)$ext');
      candidate = await DownloadService.getUniqueFilePath(nextDesired);
      suffix++;
    }
    return candidate;
  }

  /// 创建并添加下载任务
  Future<DownloadTask> addTask({
    required String url,
    String? customFileName,
    String? suggestedFilename,
    String? mimeType,
    String? userAgent,
    String? cookies,
    bool autoStart = true,
  }) async {
    final saveDir = await DownloadService.getDownloadDirectory();

    String targetFileName = customFileName?.trim().isNotEmpty == true
        ? DownloadService.sanitizeFileName(customFileName!)
        : DownloadService.extractFileName(url,
            suggestedFilename: suggestedFilename);

    final fullPath = path.join(saveDir, targetFileName);
    final uniquePath = await _resolveUniquePath(fullPath);
    targetFileName = path.basename(uniquePath);

    _taskIdCounter++;
    final task = DownloadTask(
      id: '${DateTime.now().millisecondsSinceEpoch}_$_taskIdCounter',
      url: url,
      fileName: targetFileName,
      filePath: uniquePath,
      receivedBytes: 0,
      totalBytes: -1,
      status: DownloadStatus.pending,
      mimeType: mimeType,
      userAgent: userAgent,
      cookies: cookies,
    );

    _tasks.insert(0, task);
    await _saveTasks();
    _safeNotifyListeners();

    if (autoStart) {
      startTask(task.id);
    }

    return task;
  }

  /// 启动/开始任务
  void startTask(String taskId) {
    if (_isDisposed) return;
    final taskIndex = _tasks.indexWhere((t) => t.id == taskId);
    if (taskIndex == -1) return;
    final task = _tasks[taskIndex];

    if (task.status == DownloadStatus.downloading ||
        task.status == DownloadStatus.completed) {
      return;
    }

    final currentRunningCount =
        _tasks.where((t) => t.status == DownloadStatus.downloading).length;

    if (currentRunningCount >= maxConcurrentDownloads) {
      task.status = DownloadStatus.pending;
      task.error = null;
      _safeNotifyListeners();
      _saveTasks();
      return;
    }

    _executeDownload(task);
  }

  /// 内部执行下载流（基于 HttpClient 与断点续传）
  Future<void> _executeDownload(
    DownloadTask task, {
    int rangeRetryCount = 0,
  }) async {
    task.status = DownloadStatus.downloading;
    task.error = null;
    task.speed = 0;

    File tempFile = File(task.tempPath);
    int existingLength = 0;
    if (await tempFile.exists()) {
      existingLength = await tempFile.length();
      task.receivedBytes = existingLength;
    } else {
      task.receivedBytes = 0;
    }

    _lastBytes[task.id] = task.receivedBytes;
    _lastTime[task.id] = DateTime.now();
    _safeNotifyListeners();

    HttpClient? client;
    try {
      client = HttpClient();
      client.connectionTimeout = const Duration(seconds: 15);
      client.badCertificateCallback = (cert, host, port) => true;

      Uri currentUri = Uri.parse(task.url);
      final initialHost = currentUri.host;
      HttpClientResponse? response;
      int redirectCount = 0;
      const maxRedirects = 5;

      while (redirectCount <= maxRedirects) {
        if (_isDisposed || task.status != DownloadStatus.downloading) return;
        final request = await client.getUrl(currentUri);
        _activeRequests[task.id] = request;

        if (task.userAgent != null && task.userAgent!.isNotEmpty) {
          request.headers.set(HttpHeaders.userAgentHeader, task.userAgent!);
        } else {
          request.headers.set(HttpHeaders.userAgentHeader,
              'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36 AuokBrowser');
        }

        // 仅同源透传站点 Cookie，防止重定向到第三方 CDN 时泄漏 Cookie
        if (task.cookies != null &&
            task.cookies!.isNotEmpty &&
            currentUri.host == initialHost) {
          request.headers.set(HttpHeaders.cookieHeader, task.cookies!);
        }

        if (existingLength > 0) {
          request.headers
              .set(HttpHeaders.rangeHeader, 'bytes=$existingLength-');
        }

        final res = await request.close();
        final code = res.statusCode;

        if (code == HttpStatus.movedPermanently ||
            code == HttpStatus.found ||
            code == HttpStatus.seeOther ||
            code == HttpStatus.temporaryRedirect ||
            code == HttpStatus.permanentRedirect) {
          final location = res.headers.value(HttpHeaders.locationHeader);
          await res.drain<void>().catchError((_) {});
          if (location != null && location.isNotEmpty) {
            currentUri = currentUri.resolve(location);
            redirectCount++;
            continue;
          }
        }

        response = res;
        break;
      }

      if (response == null) {
        throw '下载地址重定向次数过多，无法完成连接';
      }

      final statusCode = response.statusCode;
      bool isResume = false;

      if (statusCode == HttpStatus.partialContent) {
        isResume = true;
        final contentRange =
            response.headers.value(HttpHeaders.contentRangeHeader);
        if (contentRange != null) {
          final parts = contentRange.split('/');
          if (parts.length == 2) {
            final total = int.tryParse(parts[1]);
            if (total != null) task.totalBytes = total;
          }
        }
        if (task.totalBytes <= 0 && response.contentLength > 0) {
          task.totalBytes = existingLength + response.contentLength;
        }
      } else if (statusCode == HttpStatus.ok) {
        isResume = false;
        task.receivedBytes = 0;
        if (response.contentLength > 0) {
          task.totalBytes = response.contentLength;
        }
      } else if (statusCode == HttpStatus.requestedRangeNotSatisfiable) {
        await response.drain<void>().catchError((_) {});
        if (rangeRetryCount < 1) {
          await DownloadService.deleteFile(task.filePath,
              tempPath: task.tempPath);
          task.receivedBytes = 0;
          client.close();
          await _executeDownload(task, rangeRetryCount: rangeRetryCount + 1);
          return;
        }
        throw '断点范围校验失败 (HTTP 416)';
      } else {
        await response.drain<void>().catchError((_) {});
        throw 'HTTP 状态码异常: $statusCode (${response.reasonPhrase})';
      }

      // 若服务端通过 Content-Disposition 返回了最终文件名，先在开流前检查路径唯一性并迁移临时文件
      final disposition = response.headers.value('content-disposition');
      if (disposition != null && disposition.contains('filename')) {
        try {
          final regex =
              RegExp(r"""filename\*?=(?:UTF-8'')?["']?([^"';]+)["']?""");
          final match = regex.firstMatch(disposition);
          if (match != null && match.group(1) != null) {
            final decoded = Uri.decodeComponent(match.group(1)!);
            final sanitized = DownloadService.sanitizeFileName(decoded);
            if (sanitized.isNotEmpty && sanitized != task.fileName) {
              final dir = path.dirname(task.filePath);
              final resolved = await _resolveUniquePath(
                path.join(dir, sanitized),
                excludeTaskId: task.id,
              );
              final oldTemp = tempFile;
              task.fileName = path.basename(resolved);
              task.filePath = resolved;
              final newTemp = File(task.tempPath);
              if (await oldTemp.exists() && oldTemp.path != newTemp.path) {
                try {
                  tempFile = await oldTemp.rename(newTemp.path);
                } catch (_) {
                  tempFile = newTemp;
                }
              } else {
                tempFile = newTemp;
              }
            }
          }
        } catch (_) {}
      }

      if (_isDisposed || task.status != DownloadStatus.downloading) {
        await response.drain<void>().catchError((_) {});
        return;
      }

      final sink = tempFile.openWrite(
        mode: isResume ? FileMode.append : FileMode.write,
      );
      _activeSinks[task.id] = sink;
      final writeErrorCompleter = Completer<void>();

      sink.done.catchError((e) {
        if (!writeErrorCompleter.isCompleted) {
          writeErrorCompleter.completeError(e);
        }
        _handleTaskError(task, '磁盘写入异常: $e');
      });

      final subscription = response.listen(
        (chunk) {
          if (task.status != DownloadStatus.downloading || _isDisposed) return;
          try {
            sink.add(chunk);
            task.receivedBytes += chunk.length;
            _updateSpeedAndProgress(task);
          } catch (e) {
            _handleTaskError(task, '文件写入失败: $e');
          }
        },
        onError: (e) {
          _handleTaskError(task, '传输异常: $e');
        },
        onDone: () async {
          await _handleTaskComplete(task, sink, tempFile);
        },
        cancelOnError: true,
      );

      _activeSubscriptions[task.id] = subscription;
    } catch (e) {
      // 用户主动暂停或取消引发的 abort 异常不得覆写为 failed
      if (task.status == DownloadStatus.paused ||
          task.status == DownloadStatus.canceled ||
          _isDisposed) {
        return;
      }
      _handleTaskError(task, '$e');
    } finally {
      client?.close();
    }
  }

  /// 节流更新瞬时下载速度与进度
  void _updateSpeedAndProgress(DownloadTask task) {
    final now = DateTime.now();
    final lastT = _lastTime[task.id] ?? now;
    final lastB = _lastBytes[task.id] ?? task.receivedBytes;
    final elapsedMs = now.difference(lastT).inMilliseconds;

    if (elapsedMs >= 500) {
      final bytesDiff = task.receivedBytes - lastB;
      if (bytesDiff >= 0 && elapsedMs > 0) {
        task.speed = (bytesDiff * 1000 ~/ elapsedMs);
      }
      _lastBytes[task.id] = task.receivedBytes;
      _lastTime[task.id] = now;
    }

    if (now.difference(_lastNotifyTime).inMilliseconds >= 300) {
      _lastNotifyTime = now;
      _safeNotifyListeners();
    }
  }

  /// 任务正常下载完成处理
  Future<void> _handleTaskComplete(
    DownloadTask task,
    IOSink sink,
    File tempFile,
  ) async {
    if (task.status != DownloadStatus.downloading || _isDisposed) return;
    try {
      await sink.flush();
      await sink.close();
      _activeSinks.remove(task.id);
      _activeSubscriptions.remove(task.id);
      _activeRequests.remove(task.id);

      if (await tempFile.exists()) {
        final finalUniquePath = await _resolveUniquePath(
          task.filePath,
          excludeTaskId: task.id,
        );
        final finalFile = File(finalUniquePath);
        await tempFile.rename(finalFile.path);
        task.filePath = finalFile.path;
        task.fileName = path.basename(finalFile.path);
      }

      task.status = DownloadStatus.completed;
      task.completeTime = DateTime.now();
      task.speed = 0;
      task.error = null;
      if (task.totalBytes <= 0) {
        task.totalBytes = task.receivedBytes;
      }
    } catch (e) {
      task.status = DownloadStatus.failed;
      task.error = '完成处理失败: $e';
    } finally {
      _cleanupTaskHandles(task.id);
      _safeNotifyListeners();
      await _saveTasks();
      _scheduleNextPendingTask();
    }
  }

  /// 任务异常处理
  void _handleTaskError(DownloadTask task, String errorMsg) {
    if (task.status == DownloadStatus.paused ||
        task.status == DownloadStatus.canceled ||
        _isDisposed) {
      return;
    }
    _cleanupTaskHandles(task.id);
    task.status = DownloadStatus.failed;
    task.error = errorMsg;
    task.speed = 0;
    _safeNotifyListeners();
    _saveTasks();
    _scheduleNextPendingTask();
  }

  /// 同步清理句柄（用于 dispose 或异常路径）
  void _cleanupTaskHandles(String taskId) {
    try {
      _activeSubscriptions[taskId]?.cancel();
    } catch (_) {}
    _activeSubscriptions.remove(taskId);

    try {
      _activeRequests[taskId]?.abort();
    } catch (_) {}
    _activeRequests.remove(taskId);

    try {
      _activeSinks[taskId]?.close();
    } catch (_) {}
    _activeSinks.remove(taskId);

    _lastBytes.remove(taskId);
    _lastTime.remove(taskId);
  }

  /// 异步等待文件流彻底关闭后再删临时文件，防止 Windows 下占用锁导致删除失败
  Future<void> _cleanupTaskHandlesAsync(String taskId) async {
    final sub = _activeSubscriptions.remove(taskId);
    final req = _activeRequests.remove(taskId);
    final sink = _activeSinks.remove(taskId);
    _lastBytes.remove(taskId);
    _lastTime.remove(taskId);

    try {
      await sub?.cancel();
    } catch (_) {}
    try {
      req?.abort();
    } catch (_) {}
    try {
      await sink?.close().timeout(const Duration(seconds: 2));
    } catch (_) {}
  }

  /// 调度下一个排队中的任务
  void _scheduleNextPendingTask() {
    if (_isDisposed) return;
    final runningCount =
        _tasks.where((t) => t.status == DownloadStatus.downloading).length;
    if (runningCount >= maxConcurrentDownloads) return;

    final nextTaskIndex =
        _tasks.indexWhere((t) => t.status == DownloadStatus.pending);
    if (nextTaskIndex != -1) {
      startTask(_tasks[nextTaskIndex].id);
    }
  }

  /// 暂停任务
  Future<void> pauseTask(String taskId) async {
    final taskIndex = _tasks.indexWhere((t) => t.id == taskId);
    if (taskIndex == -1) return;
    final task = _tasks[taskIndex];

    task.status = DownloadStatus.paused;
    task.speed = 0;
    await _cleanupTaskHandlesAsync(taskId);
    _safeNotifyListeners();
    await _saveTasks();

    _scheduleNextPendingTask();
  }

  /// 恢复任务（断点续传）
  void resumeTask(String taskId) {
    startTask(taskId);
  }

  /// 重试失败或已取消的任务
  void retryTask(String taskId) {
    final taskIndex = _tasks.indexWhere((t) => t.id == taskId);
    if (taskIndex == -1) return;
    final task = _tasks[taskIndex];

    task.error = null;
    startTask(taskId);
  }

  /// 取消任务（删除未完成的临时文件）
  Future<void> cancelTask(String taskId) async {
    final taskIndex = _tasks.indexWhere((t) => t.id == taskId);
    if (taskIndex == -1) return;
    final task = _tasks[taskIndex];

    task.status = DownloadStatus.canceled;
    task.speed = 0;
    await _cleanupTaskHandlesAsync(taskId);

    await DownloadService.deleteFile(task.filePath, tempPath: task.tempPath);
    task.receivedBytes = 0;

    _safeNotifyListeners();
    await _saveTasks();
    _scheduleNextPendingTask();
  }

  /// 删除任务（可选择是否连同本地文件一起删除）
  Future<void> deleteTask(String taskId, {bool deleteFileOnDisk = false}) async {
    final taskIndex = _tasks.indexWhere((t) => t.id == taskId);
    if (taskIndex == -1) return;
    final task = _tasks[taskIndex];

    await _cleanupTaskHandlesAsync(taskId);

    if (deleteFileOnDisk) {
      await DownloadService.deleteFile(task.filePath, tempPath: task.tempPath);
    }

    _tasks.removeWhere((t) => t.id == taskId);
    _safeNotifyListeners();
    await _saveTasks();
    _scheduleNextPendingTask();
  }

  /// 清理所有已完成/已取消的任务记录
  Future<void> clearCompletedTasks({bool deleteFilesOnDisk = false}) async {
    final toRemove = _tasks
        .where((t) =>
            t.status == DownloadStatus.completed ||
            t.status == DownloadStatus.canceled ||
            t.status == DownloadStatus.failed)
        .toList();

    for (var task in toRemove) {
      if (deleteFilesOnDisk) {
        await DownloadService.deleteFile(task.filePath,
            tempPath: task.tempPath);
      }
      _tasks.remove(task);
    }

    _safeNotifyListeners();
    await _saveTasks();
  }
}
