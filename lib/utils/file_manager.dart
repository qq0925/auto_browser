import 'dart:io';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';

/// 脚本文件目录管理工具类
class FileManager {
  /// 获取默认脚本保存目录路径（Documents/脚本），不存在时自动创建
  static Future<String> getScriptDirectory() async {
    final Directory appDocDir = await getApplicationDocumentsDirectory();
    final String scriptDirPath = path.join(appDocDir.path, '脚本');

    final Directory scriptDir = Directory(scriptDirPath);
    if (!await scriptDir.exists()) {
      await scriptDir.create(recursive: true);
    }

    return scriptDirPath;
  }

  /// 异步获取所有已保存的脚本文件（按最后修改时间降序）
  static Future<List<File>> getSavedScripts() async {
    final scriptDirPath = await getScriptDirectory();
    final scriptDir = Directory(scriptDirPath);

    if (!await scriptDir.exists()) {
      return [];
    }

    final List<File> scriptFiles = [];
    await for (final entity in scriptDir.list(followLinks: false)) {
      if (entity is File) {
        final lower = entity.path.toLowerCase();
        if (lower.endsWith('.json') || lower.endsWith('.zds')) {
          scriptFiles.add(entity);
        }
      }
    }

    // 预先批量异步获取修改时间并缓存，避免 sort() 比较器内发生 O(N log N) 次同步 statSync I/O
    if (scriptFiles.length > 1) {
      final entries = await Future.wait(
        scriptFiles.map((f) async {
          try {
            final stat = await f.stat();
            return (file: f, modified: stat.modified);
          } catch (_) {
            return (file: f, modified: DateTime.fromMillisecondsSinceEpoch(0));
          }
        }),
      );
      entries.sort((a, b) => b.modified.compareTo(a.modified));
      return entries.map((e) => e.file).toList();
    }

    return scriptFiles;
  }

  /// 判断指定路径文件是否存在
  static Future<bool> fileExists(String? filePath) async {
    if (filePath == null || filePath.isEmpty) {
      return false;
    }
    try {
      return await File(filePath).exists();
    } catch (_) {
      return false;
    }
  }

  /// 删除指定路径文件（吞掉不存在或权限异常，避免外层崩溃）
  static Future<void> deleteFile(String filePath) async {
    try {
      final file = File(filePath);
      if (await file.exists()) {
        await file.delete();
      }
    } catch (_) {}
  }
}
