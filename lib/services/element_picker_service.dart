import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import '../models/browser_tab.dart';

/// 拾取到的网页元素结构化信息
class PickedElementInfo {
  final String selector;
  final String tagName;
  final String text;
  final String? href;
  final String? imgSrc;
  final Map<String, String> attributes;

  const PickedElementInfo({
    required this.selector,
    required this.tagName,
    required this.text,
    this.href,
    this.imgSrc,
    this.attributes = const {},
  });

  factory PickedElementInfo.fromJsonString(String raw) {
    final map = jsonDecode(raw) as Map<String, dynamic>;
    final rawAttrs = map['attributes'];
    final attrs = <String, String>{};
    if (rawAttrs is Map) {
      rawAttrs.forEach((k, v) {
        if (v != null && v.toString().isNotEmpty) {
          attrs[k.toString()] = v.toString();
        }
      });
    }
    return PickedElementInfo(
      selector: (map['selector'] ?? '').toString(),
      tagName: (map['tagName'] ?? '').toString(),
      text: (map['text'] ?? '').toString(),
      href: map['href']?.toString(),
      imgSrc: map['imgSrc']?.toString(),
      attributes: attrs,
    );
  }
}

/// 网页元素高亮拾取服务（注入轻量捕获遮罩，阻止点击触发跳转并回传 CSS 选择器与文本）
class ElementPickerService {
  ElementPickerService._();

  /// 当前活跃拾取回调（由发起拾取的界面注册，收到结果后自动派发并清理）
  static void Function(BrowserTab tab, PickedElementInfo info)? onPicked;

  static const String _startPickerJs = r'''
    (function() {
      try {
        if (window.__auokPickerActive) return true;
        window.__auokPickerActive = true;

        var box = document.createElement('div');
        box.id = '__auok_picker_box';
        box.style.cssText = 'position:fixed;pointer-events:none;z-index:2147483646;border:2px solid #2979FF;background:rgba(41,121,255,0.16);border-radius:4px;transition:all 60ms ease;display:none;';
        var label = document.createElement('div');
        label.id = '__auok_picker_label';
        label.style.cssText = 'position:fixed;pointer-events:none;z-index:2147483647;background:#1A237E;color:#fff;font-size:11px;padding:2px 6px;border-radius:4px;font-family:monospace;white-space:nowrap;max-width:260px;overflow:hidden;text-overflow:ellipsis;display:none;';
        (document.body || document.documentElement).appendChild(box);
        (document.body || document.documentElement).appendChild(label);

        function buildCssSelector(el) {
          if (!el || el.nodeType !== 1) return '';
          if (el.id && /^[a-zA-Z_][\w-]*$/.test(el.id)) {
            if (document.querySelectorAll('#' + CSS.escape(el.id)).length === 1) {
              return '#' + CSS.escape(el.id);
            }
          }
          var parts = [];
          var curr = el;
          while (curr && curr.nodeType === 1 && curr !== document.documentElement) {
            var seg = curr.tagName.toLowerCase();
            if (curr.id && /^[a-zA-Z_][\w-]*$/.test(curr.id)) {
              seg = '#' + CSS.escape(curr.id);
              parts.unshift(seg);
              break;
            }
            if (curr.classList && curr.classList.length > 0) {
              var cls = Array.prototype.slice.call(curr.classList)
                .filter(function(c) { return c && c.indexOf('__auok') === -1 && /^[a-zA-Z_][\w-]*$/.test(c); })
                .slice(0, 2);
              if (cls.length > 0) {
                seg += '.' + cls.map(function(c) { return CSS.escape(c); }).join('.');
              }
            }
            var parent = curr.parentElement;
            if (parent) {
              var sameTag = Array.prototype.filter.call(parent.children, function(ch) {
                return ch.tagName === curr.tagName;
              });
              if (sameTag.length > 1) {
                var idx = sameTag.indexOf(curr) + 1;
                seg += ':nth-of-type(' + idx + ')';
              }
            }
            parts.unshift(seg);
            var candidate = parts.join(' > ');
            try {
              if (document.querySelectorAll(candidate).length === 1) {
                return candidate;
              }
            } catch (_) {}
            curr = parent;
          }
          return parts.join(' > ');
        }

        function updateHighlight(target) {
          if (!target || target.id === '__auok_picker_box' || target.id === '__auok_picker_label') return;
          var rect = target.getBoundingClientRect();
          box.style.display = 'block';
          box.style.left = rect.left + 'px';
          box.style.top = rect.top + 'px';
          box.style.width = rect.width + 'px';
          box.style.height = rect.height + 'px';
          label.style.display = 'block';
          label.textContent = buildCssSelector(target);
          label.style.left = Math.max(4, Math.min(window.innerWidth - 180, rect.left)) + 'px';
          label.style.top = (rect.top > 24 ? rect.top - 22 : rect.bottom + 4) + 'px';
        }

        function cleanup() {
          window.__auokPickerActive = false;
          document.removeEventListener('mousemove', onMove, true);
          document.removeEventListener('pointerdown', onDown, true);
          document.removeEventListener('click', onClick, true);
          var b = document.getElementById('__auok_picker_box');
          if (b && b.parentNode) b.parentNode.removeChild(b);
          var l = document.getElementById('__auok_picker_label');
          if (l && l.parentNode) l.parentNode.removeChild(l);
          window.__auokPickerCleanup = null;
        }

        function onMove(e) {
          if (!window.__auokPickerActive) return;
          updateHighlight(e.target);
        }

        function onDown(e) {
          if (!window.__auokPickerActive) return;
          updateHighlight(e.target);
        }

        function onClick(e) {
          if (!window.__auokPickerActive) return;
          e.preventDefault();
          e.stopPropagation();
          if (e.stopImmediatePropagation) e.stopImmediatePropagation();

          var el = e.target;
          var attrs = {};
          if (el && el.attributes) {
            for (var i = 0; i < el.attributes.length; i++) {
              var a = el.attributes[i];
              if (a && a.name && a.name.indexOf('__auok') === -1) {
                attrs[a.name] = a.value || '';
              }
            }
          }
          var payload = JSON.stringify({
            selector: buildCssSelector(el),
            tagName: el ? el.tagName.toLowerCase() : '',
            text: el ? ((el.innerText || el.textContent || el.value || '').trim().slice(0, 200)) : '',
            href: el ? (el.href || el.getAttribute && el.getAttribute('href') || null) : null,
            imgSrc: el ? (el.getAttribute && (el.getAttribute('data-auok-noimg-src') || el.getAttribute('src')) || null) : null,
            attributes: attrs
          });
          cleanup();
          if (window.flutter_inappwebview && window.flutter_inappwebview.callHandler) {
            window.flutter_inappwebview.callHandler('auokElementPicked', payload);
          }
        }

        window.__auokPickerCleanup = cleanup;
        document.addEventListener('mousemove', onMove, true);
        document.addEventListener('pointerdown', onDown, true);
        document.addEventListener('click', onClick, true);
        return true;
      } catch (e) {
        return false;
      }
    })();
  ''';

  static const String _stopPickerJs = r'''
    (function() {
      try {
        if (typeof window.__auokPickerCleanup === 'function') {
          window.__auokPickerCleanup();
        }
      } catch (_) {}
    })();
  ''';

  static Future<bool> startPicker(InAppWebViewController controller) async {
    try {
      final res = await controller.evaluateJavascript(source: _startPickerJs);
      return res == true || res?.toString() == 'true';
    } catch (e) {
      debugPrint('启动元素拾取器失败: $e');
      return false;
    }
  }

  static Future<void> stopPicker(InAppWebViewController controller) async {
    try {
      await controller.evaluateJavascript(source: _stopPickerJs);
    } catch (_) {}
  }
}
