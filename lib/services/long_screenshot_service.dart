import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';

import 'download_service.dart';

/// 单屏滚动截取片段（向后兼容单列纵向拼接）
class CapturedSlice {
  final ui.Image image;
  final int srcTopPx;
  final int sliceHeightPx;
  final int srcLeftPx;
  final int sliceWidthPx;
  final int dstLeftPx;
  final int dstTopPx;

  const CapturedSlice({
    required this.image,
    required this.srcTopPx,
    required this.sliceHeightPx,
    this.srcLeftPx = 0,
    this.sliceWidthPx = -1,
    this.dstLeftPx = 0,
    this.dstTopPx = -1,
  });
}

/// 长截图生成结果
class LongScreenshotResult {
  final Uint8List pngBytes;
  final int width;
  final int height;
  final int frameCount;

  const LongScreenshotResult({
    required this.pngBytes,
    required this.width,
    required this.height,
    required this.frameCount,
  });

  /// 估算占用存储大小的人类可读文本
  String get formattedSize {
    final len = pngBytes.length;
    if (len < 1024) return '$len B';
    if (len < 1024 * 1024) return '${(len / 1024).toStringAsFixed(1)} KB';
    return '${(len / (1024 * 1024)).toStringAsFixed(2)} MB';
  }
}

/// 跨平台相册保存结果
class LongScreenshotSaveResult {
  final bool success;
  final bool savedToGallery;
  final String? filePath;
  final String message;

  const LongScreenshotSaveResult({
    required this.success,
    required this.savedToGallery,
    this.filePath,
    required this.message,
  });
}

/// 网页滚动长截图捕获与拼接服务
class LongScreenshotService {
  LongScreenshotService._();

  static const MethodChannel mediaChannel =
      MethodChannel('com.example.auto_browser/media_saver');

  /// 单张合成大图允许的最大安全高度与宽度（避免移动端 GPU 纹理溢出导致全黑或 OOM）
  static const int maxCanvasHeightPx = 12000;
  static const int maxCanvasWidthPx = 4096;

  /// 纵向最大截屏行步数与横向最大分列数上限
  static const int maxCaptureFrames = 60;
  static const int maxHorizontalCols = 4;

  /// 截图前临时隐藏网页横竖原生滚动条，并在页面根背景完全透明时补全实体底色防止截成黑底
  static String _buildPrepareCaptureStyleJs(bool isDarkMode) {
    final fallbackBg = isDarkMode ? '#121212' : '#ffffff';
    return '''
    (function() {
      try {
        if (!document.getElementById('__auok_shot_hide_scrollbar')) {
          var s = document.createElement('style');
          s.id = '__auok_shot_hide_scrollbar';
          s.textContent =
            'html::-webkit-scrollbar, body::-webkit-scrollbar, *::-webkit-scrollbar {' +
            '  display: none !important; width: 0 !important; height: 0 !important;' +
            '}' +
            'html, body, * {' +
            '  scrollbar-width: none !important; -ms-overflow-style: none !important;' +
            '}';
          var parent = document.head || document.documentElement;
          if (parent) parent.appendChild(s);
        }
        var docEl = document.documentElement;
        var body = document.body;
        if (docEl) {
          var isTransparent = function(c) {
            return !c || c === 'transparent' || c === 'rgba(0, 0, 0, 0)';
          };
          var htmlBg = window.getComputedStyle(docEl).backgroundColor;
          var bodyBg = body ? window.getComputedStyle(body).backgroundColor : 'rgba(0, 0, 0, 0)';
          if (isTransparent(htmlBg) && isTransparent(bodyBg)) {
            window.__auokShotOrigDocBg = docEl.style.backgroundColor || '';
            window.__auokShotPatchedBg = true;
            docEl.style.backgroundColor = '$fallbackBg';
          }
        }
      } catch (_) {}
    })();
  ''';
  }

  /// 检测页面实际可滚动主体（包含 window 实际可滚试探、SPA 内部容器兜底、及横向溢出探测）
  static const String _prepareScrollJs = r'''
    (function() {
      try {
        var docEl = document.documentElement;
        var body = document.body;
        var scrollRoot = document.scrollingElement || docEl || body;
        var origDocBehavior = docEl ? docEl.style.scrollBehavior : '';
        var origBodyBehavior = body ? body.style.scrollBehavior : '';
        if (docEl) docEl.style.scrollBehavior = 'auto';
        if (body) body.style.scrollBehavior = 'auto';

        var winH = (docEl && docEl.clientHeight) ? docEl.clientHeight : window.innerHeight;
        var winW = (docEl && docEl.clientWidth) ? docEl.clientWidth : window.innerWidth;
        var docScrollH = Math.max(
          scrollRoot ? scrollRoot.scrollHeight : 0,
          docEl ? docEl.scrollHeight : 0,
          body ? body.scrollHeight : 0
        );
        var docScrollW = Math.max(
          scrollRoot ? scrollRoot.scrollWidth : 0,
          docEl ? docEl.scrollWidth : 0,
          body ? body.scrollWidth : 0
        );

        var origX = window.scrollX || (scrollRoot ? scrollRoot.scrollLeft : 0) || 0;
        var origY = window.scrollY || (scrollRoot ? scrollRoot.scrollTop : 0) || 0;

        // 实测主文档是否真正可垂直滚动（部分页面 html/body 设置 overflow:hidden 导致 scrollHeight > winH 却滚不动）
        var canWinScrollY = false;
        if (docScrollH > winH + 4 && scrollRoot) {
          var prevY = scrollRoot.scrollTop;
          scrollRoot.scrollTop = prevY > 0 ? Math.max(0, prevY - 2) : 2;
          canWinScrollY = scrollRoot.scrollTop !== prevY;
          scrollRoot.scrollTop = prevY;
        }

        // 实测主文档是否真正可横向滚动（忽略 32px 以内微弱溢出，避免正常页面误触发横向分列拉伸）
        var canWinScrollX = false;
        if (docScrollW > winW + 32 && scrollRoot) {
          var prevX = scrollRoot.scrollLeft;
          scrollRoot.scrollLeft = prevX > 0 ? Math.max(0, prevX - 2) : 2;
          canWinScrollX = scrollRoot.scrollLeft !== prevX;
          scrollRoot.scrollLeft = prevX;
        }

        var mode = 'window';
        var scrollH = docScrollH;
        var viewH = winH;
        var scrollW = canWinScrollX ? docScrollW : winW;
        var viewW = winW;
        var containerTop = 0;
        var containerBottom = winH;

        window.__auokShotTarget = null;
        window.__auokShotOrigDocBehavior = origDocBehavior;
        window.__auokShotOrigBodyBehavior = origBodyBehavior;
        window.__auokShotOrigX = origX;
        window.__auokShotOrigY = origY;

        // 若主文档不可滚动（或仅单屏），自动寻找页面内最大的真实可滚动容器
        if (!canWinScrollY) {
          var bestEl = null;
          var bestScore = 0;
          var all = document.querySelectorAll('*');
          for (var i = 0; i < all.length; i++) {
            var el = all[i];
            if (el === docEl || el === body) continue;
            var style = window.getComputedStyle(el);
            if (!style) continue;
            var oy = style.overflowY;
            if (oy !== 'auto' && oy !== 'scroll' && oy !== 'overlay') continue;
            if (el.scrollHeight <= el.clientHeight + 20) continue;
            var rect = el.getBoundingClientRect();
            if (rect.width < winW * 0.4 || rect.height < winH * 0.3) continue;
            var prevElY = el.scrollTop;
            el.scrollTop = prevElY > 0 ? Math.max(0, prevElY - 2) : 2;
            var elScrollable = el.scrollTop !== prevElY;
            el.scrollTop = prevElY;
            if (!elScrollable) continue;
            var score = rect.width * rect.height + el.scrollHeight;
            if (score > bestScore) {
              bestScore = score;
              bestEl = el;
            }
          }
          if (bestEl) {
            mode = 'element';
            window.__auokShotTarget = bestEl;
            window.__auokShotOrigTargetBehavior = bestEl.style.scrollBehavior || '';
            bestEl.style.scrollBehavior = 'auto';
            window.__auokShotOrigY = bestEl.scrollTop || 0;
            window.__auokShotOrigX = bestEl.scrollLeft || 0;
            scrollH = bestEl.scrollHeight;
            viewH = bestEl.clientHeight;
            var bestRect = bestEl.getBoundingClientRect();
            containerTop = Math.max(0, Math.round(bestRect.top));
            containerBottom = Math.min(winH, Math.round(bestRect.bottom));
            var prevElX = bestEl.scrollLeft;
            bestEl.scrollLeft = prevElX > 0 ? Math.max(0, prevElX - 2) : 2;
            var elScrollX = bestEl.scrollLeft !== prevElX;
            bestEl.scrollLeft = prevElX;
            scrollW = elScrollX ? bestEl.scrollWidth : winW;
            viewW = winW;
          }
        }

        return JSON.stringify({
          mode: mode,
          scrollHeight: Math.round(scrollH),
          viewportHeight: Math.round(viewH),
          windowHeight: Math.round(winH),
          scrollWidth: Math.round(scrollW),
          viewportWidth: Math.round(viewW),
          containerTop: containerTop,
          containerBottom: containerBottom,
          origY: Math.round(window.__auokShotOrigY || 0),
          origX: Math.round(window.__auokShotOrigX || 0)
        });
      } catch (e) {
        return JSON.stringify({ error: String(e) });
      }
    })();
  ''';

  static String _scrollToOnlyJs(int left, int top) => '''
    (function() {
      try {
        var target = window.__auokShotTarget;
        if (target) {
          target.scrollLeft = $left;
          target.scrollTop = $top;
        } else {
          window.scrollTo($left, $top);
        }
      } catch (_) {}
    })();
  ''';

  /// 等待渲染之后再读取真实坐标与最新动态文档高度/宽度
  static const String _readScrollMetricsJs = r'''
    (function() {
      try {
        var target = window.__auokShotTarget;
        if (target) {
          return JSON.stringify({
            top: Math.round(target.scrollTop || 0),
            left: Math.round(target.scrollLeft || 0),
            scrollHeight: Math.round(target.scrollHeight || 0),
            scrollWidth: Math.round(target.scrollWidth || 0)
          });
        }
        var docEl = document.documentElement;
        var body = document.body;
        var scrollRoot = document.scrollingElement || docEl || body;
        var sh = Math.max(
          scrollRoot ? scrollRoot.scrollHeight : 0,
          docEl ? docEl.scrollHeight : 0,
          body ? body.scrollHeight : 0
        );
        var sw = Math.max(
          scrollRoot ? scrollRoot.scrollWidth : 0,
          docEl ? docEl.scrollWidth : 0,
          body ? body.scrollWidth : 0
        );
        return JSON.stringify({
          top: Math.round(window.scrollY || (scrollRoot ? scrollRoot.scrollTop : 0) || 0),
          left: Math.round(window.scrollX || (scrollRoot ? scrollRoot.scrollLeft : 0) || 0),
          scrollHeight: Math.round(sh),
          scrollWidth: Math.round(sw)
        });
      } catch (e) {
        return JSON.stringify({ top: -1, left: -1, scrollHeight: 0, scrollWidth: 0 });
      }
    })();
  ''';

  static const String _restoreScrollJs = r'''
    (function() {
      try {
        var target = window.__auokShotTarget;
        if (target) {
          target.scrollLeft = window.__auokShotOrigX || 0;
          target.scrollTop = window.__auokShotOrigY || 0;
          target.style.scrollBehavior = window.__auokShotOrigTargetBehavior || '';
        } else {
          window.scrollTo(window.__auokShotOrigX || 0, window.__auokShotOrigY || 0);
        }
        if (document.documentElement) {
          document.documentElement.style.scrollBehavior = window.__auokShotOrigDocBehavior || '';
          if (window.__auokShotPatchedBg) {
            document.documentElement.style.backgroundColor = window.__auokShotOrigDocBg || '';
          }
        }
        if (document.body) {
          document.body.style.scrollBehavior = window.__auokShotOrigBodyBehavior || '';
        }
        var hideStyle = document.getElementById('__auok_shot_hide_scrollbar');
        if (hideStyle && hideStyle.parentNode) {
          hideStyle.parentNode.removeChild(hideStyle);
        }
        delete window.__auokShotTarget;
        delete window.__auokShotOrigDocBehavior;
        delete window.__auokShotOrigBodyBehavior;
        delete window.__auokShotOrigTargetBehavior;
        delete window.__auokShotOrigDocBg;
        delete window.__auokShotPatchedBg;
        delete window.__auokShotOrigX;
        delete window.__auokShotOrigY;
      } catch (_) {}
    })();
  ''';

  /// 滚动至指定坐标，等待渲染一帧后读取真实偏移和最新文档尺寸
  static Future<({int top, int left, int scrollHeight, int scrollWidth})>
      _scrollAndMeasure(
    InAppWebViewController controller,
    int left,
    int top, {
    int settleMs = 220,
  }) async {
    await controller.evaluateJavascript(source: _scrollToOnlyJs(left, top));
    await Future<void>.delayed(Duration(milliseconds: settleMs));
    final raw = await controller.evaluateJavascript(source: _readScrollMetricsJs);
    if (raw is String && raw.startsWith('{')) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          return (
            top: (decoded['top'] as num?)?.toInt() ?? top,
            left: (decoded['left'] as num?)?.toInt() ?? left,
            scrollHeight: (decoded['scrollHeight'] as num?)?.toInt() ?? 0,
            scrollWidth: (decoded['scrollWidth'] as num?)?.toInt() ?? 0,
          );
        }
      } catch (_) {}
    }
    return (top: top, left: left, scrollHeight: 0, scrollWidth: 0);
  }

  /// 执行网页自动滚动长截图并合成为 PNG 字节流（支持纵向与横向溢出全景拼接）
  static Future<LongScreenshotResult?> captureWebPage(
    InAppWebViewController controller, {
    bool isDarkMode = false,
    void Function(int frameCount, int estimatedHeightPx)? onProgress,
    bool Function()? shouldCancel,
    bool Function()? shouldFinishEarly,
  }) async {
    final List<CapturedSlice> slices = [];
    final ui.Color canvasBg =
        isDarkMode ? const ui.Color(0xFF121212) : const ui.Color(0xFFFFFFFF);
    try {
      // 先隐藏网页横竖滚动条并补全透明根背景（防止日间白底截成透明后在查看器中变黑）
      await controller.evaluateJavascript(
        source: _buildPrepareCaptureStyleJs(isDarkMode),
      );
      await Future<void>.delayed(const Duration(milliseconds: 90));
      if (shouldCancel?.call() == true) return null;

      final rawMeta =
          await controller.evaluateJavascript(source: _prepareScrollJs);
      if (shouldCancel?.call() == true) return null;

      Map<String, dynamic> meta = {};
      if (rawMeta is String && rawMeta.isNotEmpty) {
        final decoded = jsonDecode(rawMeta);
        if (decoded is Map<String, dynamic>) meta = decoded;
      } else if (rawMeta is Map) {
        meta = Map<String, dynamic>.from(rawMeta);
      }

      final String mode = (meta['mode'] as String?) ?? 'window';
      final int viewportHeight = (meta['viewportHeight'] as num?)?.toInt() ?? 0;
      final int windowHeight = (meta['windowHeight'] as num?)?.toInt() ?? viewportHeight;
      final int viewportWidth = (meta['viewportWidth'] as num?)?.toInt() ?? 0;
      final int containerBottomCss =
          (meta['containerBottom'] as num?)?.toInt() ?? windowHeight;
      int scrollHeight = (meta['scrollHeight'] as num?)?.toInt() ?? 0;
      int scrollWidth = (meta['scrollWidth'] as num?)?.toInt() ?? viewportWidth;

      // 既无法纵向滚动也无法横向滚动时，直接截取当前单屏画面
      final bool canScrollVertically =
          viewportHeight > 0 && scrollHeight > viewportHeight + 4;
      final bool canScrollHorizontally =
          viewportWidth > 0 && scrollWidth > viewportWidth + 32;

      if (!canScrollVertically && !canScrollHorizontally) {
        final singleBytes = await _takePngBytes(controller);
        if (singleBytes == null || shouldCancel?.call() == true) return null;
        final img = await _decodeUiImage(singleBytes);
        slices.add(CapturedSlice(
          image: img,
          srcTopPx: 0,
          sliceHeightPx: img.height,
          srcLeftPx: 0,
          sliceWidthPx: img.width,
          dstLeftPx: 0,
          dstTopPx: 0,
        ));
        onProgress?.call(1, img.height);
        return await stitchSlices(slices, backgroundColor: canvasBg);
      }

      // 1. 回到左上角 (0, 0) 截取首帧并标定真实设备像素比 scaleX / scaleY
      final originMetrics = await _scrollAndMeasure(controller, 0, 0, settleMs: 200);
      if (shouldCancel?.call() == true) return null;
      if (originMetrics.scrollHeight > scrollHeight) {
        scrollHeight = originMetrics.scrollHeight;
      }
      if (originMetrics.scrollWidth > scrollWidth) {
        scrollWidth = originMetrics.scrollWidth;
      }

      final firstBytes = await _takePngBytes(controller);
      if (firstBytes == null || shouldCancel?.call() == true) return null;
      final firstImg = await _decodeUiImage(firstBytes);
      bool firstImgOwnedBySlices = false;

      final double scaleY = windowHeight > 0
          ? firstImg.height / windowHeight
          : 1.0;
      final double scaleX = viewportWidth > 0
          ? firstImg.width / viewportWidth
          : scaleY;

      // 若是内部滚动容器模式且容器下方还有固定底栏，纵向递增切片需要对齐容器底边以避免重复底栏
      final bool isElementWithFooter = mode == 'element' &&
          containerBottomCss < windowHeight - 2 &&
          containerBottomCss > 40;
      final int firstBottomPx = isElementWithFooter
          ? math.min(firstImg.height, (containerBottomCss * scaleY).round())
          : firstImg.height;

      // 辅助捕获“指定 y 偏移下的一整横行”（若页面无横向溢出，仅截 1 列）
      int frameCount = 0;
      int currentDstY = 0;

      Future<bool> captureHorizontalRow({
        required int targetYCss,
        required int srcTopPx,
        required int sliceHeightPx,
        required int dstTopPx,
      }) async {
        // 第 0 列 (left = 0)
        int currentLeftCss = 0;
        final int stepXCss = math.max(80, (viewportWidth * 0.80).floor());
        int maxScrollXCss = canScrollHorizontally
            ? math.max(0, scrollWidth - viewportWidth)
            : 0;

        // 截第 0 列（若 Y==0 且 X==0 且刚刚已截过 firstImg，可直接复用避免重复截屏）
        final ui.Image col0Img;
        if (targetYCss == 0 && frameCount == 0) {
          col0Img = firstImg;
          firstImgOwnedBySlices = true;
        } else {
          final bytes0 = await _takePngBytes(controller);
          if (bytes0 == null || shouldCancel?.call() == true) return false;
          col0Img = await _decodeUiImage(bytes0);
        }

        slices.add(CapturedSlice(
          image: col0Img,
          srcTopPx: srcTopPx,
          sliceHeightPx: sliceHeightPx,
          srcLeftPx: 0,
          sliceWidthPx: col0Img.width,
          dstLeftPx: 0,
          dstTopPx: dstTopPx,
        ));
        frameCount++;

        int currentDstX = col0Img.width;
        int colCount = 1;
        while (canScrollHorizontally &&
            colCount < maxHorizontalCols &&
            currentLeftCss < maxScrollXCss) {
          if (shouldCancel?.call() == true) return false;
          final int nextLeftCss =
              math.min(maxScrollXCss, currentLeftCss + stepXCss);
          if (nextLeftCss <= currentLeftCss) break;

          final m = await _scrollAndMeasure(controller, nextLeftCss, targetYCss,
              settleMs: 180);
          if (shouldCancel?.call() == true) return false;
          final int deltaXCss = m.left - currentLeftCss;
          if (deltaXCss <= 0) break;

          final bytesX = await _takePngBytes(controller);
          if (bytesX == null || shouldCancel?.call() == true) return false;
          final imgX = await _decodeUiImage(bytesX);

          final int sliceWidthPx =
              math.min(imgX.width, math.max(1, (deltaXCss * scaleX).round()));
          final int srcLeftPx = math.max(0, imgX.width - sliceWidthPx);

          slices.add(CapturedSlice(
            image: imgX,
            srcTopPx: srcTopPx,
            sliceHeightPx: sliceHeightPx,
            srcLeftPx: srcLeftPx,
            sliceWidthPx: sliceWidthPx,
            dstLeftPx: currentDstX,
            dstTopPx: dstTopPx,
          ));
          currentDstX += sliceWidthPx;
          currentLeftCss = m.left;
          colCount++;
          frameCount++;
        }

        // 若本行滚了横向，切回 left=0 为下一行垂直推进做好准备
        if (currentLeftCss > 0) {
          await controller.evaluateJavascript(
              source: _scrollToOnlyJs(0, targetYCss));
        }
        return true;
      }

      // 捕获第 0 行（top = 0）
      try {
        final okRow0 = await captureHorizontalRow(
          targetYCss: 0,
          srcTopPx: 0,
          sliceHeightPx: firstBottomPx,
          dstTopPx: 0,
        );
        if (!okRow0 || shouldCancel?.call() == true) return null;
      } finally {
        if (!firstImgOwnedBySlices) {
          try {
            firstImg.dispose();
          } catch (_) {}
        }
      }
      currentDstY += firstBottomPx;
      onProgress?.call(frameCount, currentDstY);

      // 纵向步进（85% 视口高度，保留 15% 重叠防吸顶导航条重复）
      final int stepYCss = math.max(80, (viewportHeight * 0.85).floor());
      int currentTopCss = 0;
      int maxScrollYCss = math.max(0, scrollHeight - viewportHeight);
      int rowStepCount = 1;

      while (rowStepCount < maxCaptureFrames &&
          currentTopCss < maxScrollYCss) {
        if (shouldCancel?.call() == true) return null;
        if (shouldFinishEarly?.call() == true) break;

        final int targetTopCss =
            math.min(maxScrollYCss, currentTopCss + stepYCss);
        if (targetTopCss <= currentTopCss) break;

        final metrics = await _scrollAndMeasure(controller, 0, targetTopCss,
            settleMs: 220);
        if (shouldCancel?.call() == true) return null;

        if (metrics.scrollHeight > scrollHeight) {
          scrollHeight = metrics.scrollHeight;
          maxScrollYCss = math.max(0, scrollHeight - viewportHeight);
        }
        if (metrics.scrollWidth > scrollWidth) {
          scrollWidth = metrics.scrollWidth;
        }

        final int deltaYCss = metrics.top - currentTopCss;
        if (deltaYCss <= 0) break;

        final int sliceHeightPx = math
            .min(firstBottomPx, math.max(1, (deltaYCss * scaleY).round()));
        final int srcTopPx = math.max(0, firstBottomPx - sliceHeightPx);

        final okRow = await captureHorizontalRow(
          targetYCss: metrics.top,
          srcTopPx: srcTopPx,
          sliceHeightPx: sliceHeightPx,
          dstTopPx: currentDstY,
        );
        if (!okRow || shouldCancel?.call() == true) return null;

        currentDstY += sliceHeightPx;
        currentTopCss = metrics.top;
        rowStepCount++;
        onProgress?.call(frameCount, currentDstY);

        if (shouldFinishEarly?.call() == true) break;
      }

      // 若是带固定底栏的内部滚动容器，最后补拼出底栏区域
      if (isElementWithFooter && firstBottomPx < firstImg.height) {
        final int footerHeight = firstImg.height - firstBottomPx;
        final okFooter = await captureHorizontalRow(
          targetYCss: currentTopCss,
          srcTopPx: firstBottomPx,
          sliceHeightPx: footerHeight,
          dstTopPx: currentDstY,
        );
        if (!okFooter || shouldCancel?.call() == true) return null;
        currentDstY += footerHeight;
      }

      if (shouldCancel?.call() == true) return null;
      return await stitchSlices(slices, backgroundColor: canvasBg);
    } finally {
      // 还原原始滚动位置、滚动行为并恢复网页原生滚动条显示
      try {
        await controller.evaluateJavascript(source: _restoreScrollJs);
      } catch (_) {}
      for (final s in slices) {
        try {
          s.image.dispose();
        } catch (_) {}
      }
    }
  }

  static Future<Uint8List?> _takePngBytes(
      InAppWebViewController controller) async {
    try {
      return await controller.takeScreenshot(
        screenshotConfiguration: ScreenshotConfiguration(
          compressFormat: CompressFormat.PNG,
          quality: 100,
        ),
      );
    } catch (_) {
      return null;
    }
  }

  static Future<ui.Image> _decodeUiImage(Uint8List bytes) async {
    final codec = await ui.instantiateImageCodec(bytes);
    final frame = await codec.getNextFrame();
    codec.dispose();
    return frame.image;
  }

  /// 将多帧截图片段（单列纵向或二维网格横纵片段）精确无缝拼接成整张长图 PNG
  /// 超出安全纹理尺寸时自动等比缩放，防止超大纹理触发黑图或 OOM
  static Future<LongScreenshotResult?> stitchSlices(
    List<CapturedSlice> slices, {
    ui.Color backgroundColor = const ui.Color(0xFFFFFFFF),
  }) async {
    if (slices.isEmpty) return null;

    int rawWidth = 0;
    int rawHeight = 0;
    int autoDstY = 0;

    final List<
        ({
          ui.Image image,
          int srcLeft,
          int srcTop,
          int srcW,
          int srcH,
          int dstLeft,
          int dstTop,
        })> normalized = [];

    for (final s in slices) {
      final int srcW =
          s.sliceWidthPx > 0 ? s.sliceWidthPx : s.image.width;
      final int srcH = s.sliceHeightPx;
      if (srcW <= 0 || srcH <= 0) continue;

      final int dstTop = s.dstTopPx >= 0 ? s.dstTopPx : autoDstY;
      final int dstLeft = s.dstLeftPx;
      normalized.add((
        image: s.image,
        srcLeft: s.srcLeftPx,
        srcTop: s.srcTopPx,
        srcW: srcW,
        srcH: srcH,
        dstLeft: dstLeft,
        dstTop: dstTop,
      ));

      rawWidth = math.max(rawWidth, dstLeft + srcW);
      rawHeight = math.max(rawHeight, dstTop + srcH);
      if (s.dstTopPx < 0) {
        autoDstY += srcH;
      }
    }

    if (rawWidth <= 0 || rawHeight <= 0 || normalized.isEmpty) return null;

    final double scaleByH = rawHeight > maxCanvasHeightPx
        ? maxCanvasHeightPx / rawHeight
        : 1.0;
    final double scaleByW = rawWidth > maxCanvasWidthPx
        ? maxCanvasWidthPx / rawWidth
        : 1.0;
    final double fitScale = math.min(scaleByH, scaleByW);

    final int targetWidth = math.max(1, (rawWidth * fitScale).round());
    final int targetHeight = math.max(1, (rawHeight * fitScale).round());

    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(
      recorder,
      ui.Rect.fromLTWH(0, 0, targetWidth.toDouble(), targetHeight.toDouble()),
    );
    // 先铺一层不透明底色，防止 WebView 默认透明通道导致 PNG 在浅/深色背景下发黑变夜色
    canvas.drawRect(
      ui.Rect.fromLTWH(0, 0, targetWidth.toDouble(), targetHeight.toDouble()),
      ui.Paint()..color = backgroundColor,
    );
    final paint = ui.Paint()..filterQuality = ui.FilterQuality.medium;

    for (final item in normalized) {
      final srcRect = ui.Rect.fromLTWH(
        item.srcLeft.toDouble(),
        item.srcTop.toDouble(),
        item.srcW.toDouble(),
        item.srcH.toDouble(),
      );
      final dstRect = ui.Rect.fromLTWH(
        item.dstLeft * fitScale,
        item.dstTop * fitScale,
        item.srcW * fitScale,
        item.srcH * fitScale,
      );
      canvas.drawImageRect(item.image, srcRect, dstRect, paint);
    }

    final picture = recorder.endRecording();
    ui.Image? mergedImage;
    try {
      mergedImage = await picture.toImage(targetWidth, targetHeight);
      final byteData =
          await mergedImage.toByteData(format: ui.ImageByteFormat.png);
      if (byteData == null) return null;
      return LongScreenshotResult(
        pngBytes: byteData.buffer.asUint8List(),
        width: targetWidth,
        height: targetHeight,
        frameCount: slices.length,
      );
    } finally {
      picture.dispose();
      mergedImage?.dispose();
    }
  }

  /// 生成安全且带时间戳的长截图文件名
  static String buildFileName({String? pageTitle}) {
    final now = DateTime.now();
    final stamp = '${now.year}'
        '${now.month.toString().padLeft(2, '0')}'
        '${now.day.toString().padLeft(2, '0')}_'
        '${now.hour.toString().padLeft(2, '0')}'
        '${now.minute.toString().padLeft(2, '0')}'
        '${now.second.toString().padLeft(2, '0')}';

    final sanitized = (pageTitle ?? '')
        .replaceAll(RegExp(r'[\\/:*?"<>|\r\n\t]+'), '_')
        .trim();
    final shortTitle = sanitized.length > 24
        ? sanitized.substring(0, 24).trim()
        : sanitized;
    if (shortTitle.isEmpty || shortTitle == '_') {
      return 'auok_longshot_$stamp.png';
    }
    return 'auok_longshot_${shortTitle}_$stamp.png';
  }

  /// 将长截图导出到临时文件（用于原生分享或二次打开）
  static Future<String> writeTempPng(Uint8List pngBytes, {String? fileName}) async {
    final tempDir = await getTemporaryDirectory();
    final name = fileName ?? buildFileName();
    final file = File(path.join(tempDir.path, name));
    await file.writeAsBytes(pngBytes, flush: true);
    return file.path;
  }

  /// 跨平台保存长截图：
  /// - Android/iOS 优先写入系统相册（失败时回退保存到下载目录）
  /// - Windows 桌面端直接保存到下载目录
  static Future<LongScreenshotSaveResult> saveScreenshot(
    Uint8List pngBytes, {
    String? pageTitle,
  }) async {
    final fileName = buildFileName(pageTitle: pageTitle);

    // 移动端优先存入系统相册
    if (!kIsWeb && (Platform.isAndroid || Platform.isIOS)) {
      try {
        final saved = await mediaChannel.invokeMethod<bool>(
          'saveImageToGallery',
          {
            'bytes': pngBytes,
            'fileName': fileName,
          },
        );
        if (saved == true) {
          final tempPath = await writeTempPng(pngBytes, fileName: fileName);
          return LongScreenshotSaveResult(
            success: true,
            savedToGallery: true,
            filePath: tempPath,
            message: '长截图已保存至系统相册',
          );
        }
      } catch (e) {
        debugPrint('保存至相册失败，回退到本地下载目录: $e');
      }
    }

    // 桌面端或相册回退路径：写入下载目录
    try {
      final dir = await DownloadService.getDownloadDirectory();
      final savePath =
          await DownloadService.getUniqueFilePath(path.join(dir, fileName));
      await File(savePath).writeAsBytes(pngBytes, flush: true);
      return LongScreenshotSaveResult(
        success: true,
        savedToGallery: false,
        filePath: savePath,
        message: '长截图已保存至: $savePath',
      );
    } catch (e) {
      return LongScreenshotSaveResult(
        success: false,
        savedToGallery: false,
        message: '保存长截图失败: $e',
      );
    }
  }
}
