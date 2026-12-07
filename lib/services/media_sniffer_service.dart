import 'dart:convert';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

/// 网页音视频媒体嗅探工具（支持 DOM 媒体扫描及 XHR/Fetch 动态流捕捉）
class MediaSnifferService {
  MediaSnifferService._();

  static final RegExp _mediaUrlRegex = RegExp(
    r'\.(mp4|m3u8|mpd|flv|webm|mov|mp3|aac|m4a|ogg|wav)(\?.*|#.*)?$',
    caseSensitive: false,
  );

  /// 判断资源 URL 是否为常见可播放/下载音视频流
  static bool isMediaUrl(String url) {
    final trimmed = url.trim();
    if (trimmed.isEmpty ||
        trimmed.startsWith('data:') ||
        trimmed.startsWith('blob:null')) {
      return false;
    }
    return _mediaUrlRegex.hasMatch(trimmed);
  }

  /// 注入页面扫描与网络拦截脚本（通过 auokMediaDetected 回传嗅探到的视频链接）
  static const String mediaSnifferJs = r'''
    (function() {
      try {
        var report = function(rawUrl) {
          if (!rawUrl || typeof rawUrl !== 'string') return;
          if (!/\.(mp4|m3u8|mpd|flv|webm|mov|mp3|aac|m4a|ogg|wav)(\?.*|#.*)?$/i.test(rawUrl) && rawUrl.indexOf('blob:') !== 0) {
            return;
          }
          if (window.flutter_inappwebview && window.flutter_inappwebview.callHandler) {
            window.flutter_inappwebview.callHandler('auokMediaDetected', rawUrl);
          }
        };

        var scanDom = function() {
          var els = document.querySelectorAll('video, audio, video source, audio source');
          for (var i = 0; i < els.length; i++) {
            var el = els[i];
            var src = el.currentSrc || el.src || (el.getAttribute && el.getAttribute('src'));
            if (src) report(src);
          }
        };

        scanDom();

        if (!window.__auokMediaHooked) {
          window.__auokMediaHooked = true;
          if (typeof window.fetch === 'function') {
            var origFetch = window.fetch;
            window.fetch = function(input) {
              try {
                var u = typeof input === 'string' ? input : (input && input.url);
                if (u) report(u);
              } catch (_) {}
              return origFetch.apply(this, arguments);
            };
          }
          if (typeof XMLHttpRequest !== 'undefined' && XMLHttpRequest.prototype) {
            var origOpen = XMLHttpRequest.prototype.open;
            XMLHttpRequest.prototype.open = function(method, url) {
              try {
                if (typeof url === 'string') report(url);
              } catch (_) {}
              return origOpen.apply(this, arguments);
            };
          }
        }
      } catch (_) {}
    })();
  ''';
}

/// 跨平台页内关键词查找与高亮跳转服务（兼容 Windows / Android / iOS）
class InPageFindService {
  InPageFindService._();

  static Future<({int total, int currentIndex})> findAll(
    InAppWebViewController controller,
    String query,
  ) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty) {
      await clearHighlights(controller);
      return (total: 0, currentIndex: 0);
    }

    final queryJson = jsonEncode(trimmed);
    final js = '''
      (function() {
        try {
          if (typeof window.__auokClearFind === 'function') {
            window.__auokClearFind();
          }

          var keyword = $queryJson.toLowerCase();
          if (!keyword || !document.body) {
            return JSON.stringify({ total: 0, current: 0 });
          }

          var styleId = '__auok_find_style';
          if (!document.getElementById(styleId)) {
            var st = document.createElement('style');
            st.id = styleId;
            st.textContent =
              'mark.__auok_find_mark { background: #FFF59D !important; color: #111 !important; padding: 0 1px !important; border-radius: 2px !important; } ' +
              'mark.__auok_find_mark.__auok_find_active { background: #FF9800 !important; color: #fff !important; outline: 2px solid #E65100 !important; }';
            (document.head || document.documentElement).appendChild(st);
          }

          var walker = document.createTreeWalker(
            document.body,
            NodeFilter.SHOW_TEXT,
            {
              acceptNode: function(node) {
                var p = node.parentNode;
                if (!p) return NodeFilter.FILTER_REJECT;
                var tag = p.tagName;
                if (tag === 'SCRIPT' || tag === 'STYLE' || tag === 'NOSCRIPT' || tag === 'TEXTAREA') {
                  return NodeFilter.FILTER_REJECT;
                }
                if (p.classList && p.classList.contains('__auok_find_mark')) {
                  return NodeFilter.FILTER_REJECT;
                }
                return node.nodeValue && node.nodeValue.toLowerCase().indexOf(keyword) !== -1
                  ? NodeFilter.FILTER_ACCEPT
                  : NodeFilter.FILTER_REJECT;
              }
            }
          );

          var nodes = [];
          while (walker.nextNode()) nodes.push(walker.currentNode);

          var marks = [];
          for (var i = 0; i < nodes.length && marks.length < 500; i++) {
            var textNode = nodes[i];
            var rawText = textNode.nodeValue;
            var lowerText = rawText.toLowerCase();
            var idx = lowerText.indexOf(keyword);
            if (idx === -1) continue;

            var frag = document.createDocumentFragment();
            var pos = 0;
            while (idx !== -1 && marks.length < 500) {
              if (idx > pos) {
                frag.appendChild(document.createTextNode(rawText.slice(pos, idx)));
              }
              var mark = document.createElement('mark');
              mark.className = '__auok_find_mark';
              mark.textContent = rawText.slice(idx, idx + keyword.length);
              frag.appendChild(mark);
              marks.push(mark);
              pos = idx + keyword.length;
              idx = lowerText.indexOf(keyword, pos);
            }
            if (pos < rawText.length) {
              frag.appendChild(document.createTextNode(rawText.slice(pos)));
            }
            if (textNode.parentNode) {
              textNode.parentNode.replaceChild(frag, textNode);
            }
          }

          window.__auokFindMarks = marks;
          window.__auokFindIndex = marks.length > 0 ? 0 : -1;

          window.__auokActivateMark = function(targetIdx) {
            var list = window.__auokFindMarks || [];
            if (list.length === 0) return JSON.stringify({ total: 0, current: 0 });
            var normalized = ((targetIdx % list.length) + list.length) % list.length;
            for (var k = 0; k < list.length; k++) {
              list[k].classList.remove('__auok_find_active');
            }
            var active = list[normalized];
            active.classList.add('__auok_find_active');
            window.__auokFindIndex = normalized;
            try {
              active.scrollIntoView({ behavior: 'smooth', block: 'center', inline: 'nearest' });
            } catch (_) {
              active.scrollIntoView();
            }
            return JSON.stringify({ total: list.length, current: normalized + 1 });
          };

          window.__auokClearFind = function() {
            var list = document.querySelectorAll('mark.__auok_find_mark');
            for (var m = 0; m < list.length; m++) {
              var mk = list[m];
              var parent = mk.parentNode;
              if (parent) {
                parent.replaceChild(document.createTextNode(mk.textContent || ''), mk);
                parent.normalize();
              }
            }
            window.__auokFindMarks = [];
            window.__auokFindIndex = -1;
          };

          if (marks.length > 0) {
            return window.__auokActivateMark(0);
          }
          return JSON.stringify({ total: 0, current: 0 });
        } catch (e) {
          return JSON.stringify({ total: 0, current: 0 });
        }
      })();
    ''';

    return _parseFindResult(await controller.evaluateJavascript(source: js));
  }

  static Future<({int total, int currentIndex})> stepMatch(
    InAppWebViewController controller, {
    required bool forward,
  }) async {
    final delta = forward ? 1 : -1;
    final js = '''
      (function() {
        try {
          if (typeof window.__auokActivateMark === 'function') {
            var next = (window.__auokFindIndex || 0) + ($delta);
            return window.__auokActivateMark(next);
          }
        } catch (_) {}
        return JSON.stringify({ total: 0, current: 0 });
      })();
    ''';
    return _parseFindResult(await controller.evaluateJavascript(source: js));
  }

  static Future<void> clearHighlights(InAppWebViewController controller) async {
    try {
      await controller.evaluateJavascript(source: '''
        (function() {
          try {
            if (typeof window.__auokClearFind === 'function') window.__auokClearFind();
          } catch (_) {}
        })();
      ''');
    } catch (_) {}
  }

  static ({int total, int currentIndex}) _parseFindResult(dynamic raw) {
    if (raw is String && raw.startsWith('{')) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          return (
            total: (decoded['total'] as num?)?.toInt() ?? 0,
            currentIndex: (decoded['current'] as num?)?.toInt() ?? 0,
          );
        }
      } catch (_) {}
    }
    return (total: 0, currentIndex: 0);
  }
}
