// ignore_for_file: avoid_web_libraries_in_flutter
import 'dart:html' as html;
import 'dart:js_util' as js_util;
import 'package:flutter/material.dart';

/// Keyboard-only use: when the browser tab/window is left and then returned to,
/// Flutter web drops the focus of the text field you were typing in (the browser
/// blurs the hidden input and Flutter unfocuses the field). This remembers the
/// last focused text field and gives it focus back when the tab comes back.
class FocusRestorer {
  static bool _installed = false;
  static FocusNode? _last;

  static bool _isEditable(FocusNode? n) {
    final c = n?.context;
    if (c == null) return false;
    return c.widget is EditableText || c.findAncestorWidgetOfExactType<EditableText>() != null;
  }

  /// The browser's own document.hasFocus(): false while the tab/window is in the background.
  static bool _tabActive() {
    try {
      return js_util.callMethod(html.document, 'hasFocus', const []) == true;
    } catch (_) {
      return true;
    }
  }

  static void install() {
    if (_installed) return;
    _installed = true;

    FocusManager.instance.addListener(() {
      final p = FocusManager.instance.primaryFocus;
      if (_isEditable(p)) {
        _last = p;
      } else if (_tabActive()) {
        // Focus moved on while the tab was active (user clicked elsewhere or
        // the screen changed) — nothing to restore later.
        _last = null;
      }
    });

    void restore() {
      final n = _last;
      if (n == null) return;
      final cur = FocusManager.instance.primaryFocus;
      if (_isEditable(cur)) return; // already focused
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final ctx = n.context;
        if (ctx == null || !n.canRequestFocus) return;
        // Skip if the field's screen/dialog is no longer the top one.
        final route = ModalRoute.of(ctx);
        if (route != null && !route.isCurrent) return;
        n.requestFocus();
      });
    }

    html.window.addEventListener('focus', (_) => restore());
    html.document.addEventListener('visibilitychange', (_) {
      if (html.document.visibilityState == 'visible') restore();
    });
  }
}
