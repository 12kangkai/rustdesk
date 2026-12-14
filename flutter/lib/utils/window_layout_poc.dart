import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui';

import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:window_size/window_size.dart';

import '../desktop/pages/remote_page.dart';
import '../desktop/widgets/tabbar_widget.dart';

const windowLayoutPocEnabled = bool.fromEnvironment('RUSTDESK_LAYOUT_POC');
const windowLayoutPocMethod = 'window_layout_poc_v1';

// cddc2e6's Windows method is spelled differently from its Dart wrapper.
Future<bool> _isFullscreen(int windowId) async =>
    await const MethodChannel('mixin.one/flutter_multi_window')
        .invokeMethod<bool>('isFullscreen', {'windowId': windowId}) ??
    false;

Map<String, dynamic> pocRect(Rect r) =>
    {'x': r.left, 'y': r.top, 'width': r.width, 'height': r.height};

Rect parsePocRect(dynamic value) {
  if (value is! Map) throw const FormatException('rect must be an object');
  final numbers = ['x', 'y', 'width', 'height'].map((key) {
    final n = value[key];
    if (n is! num || !n.isFinite || n != n.round() || n.abs() > 100000) {
      throw FormatException('$key must be an integer within +/-100000');
    }
    return n.toDouble();
  }).toList();
  if (numbers[2] < 200 || numbers[3] < 200) {
    throw const FormatException('minimum POC outer size is 200x200');
  }
  return Rect.fromLTWH(numbers[0], numbers[1], numbers[2], numbers[3]);
}

Map<String, dynamic> _reply(Map q, {String? error, String? message}) => {
      'request_id': q['request_id'],
      'session_id': q['session_id'],
      'operation_status': error == null ? 'observed' : 'error',
      'requested_rect': q['rect'],
      'actual_rect': null,
      'coordinate_unit': 'physical_pixel',
      'coordinate_origin': 'virtual_desktop',
      'rect_boundary': 'GetWindowRect_outer_including_invisible_resize_border',
      'window_visibility': null,
      'window_mode': null,
      'error_code': error,
      'error_message': message,
      'poc_build': 'layout-poc-v1',
    };

void _checkDeadline(Map q) {
  if (q['deadline_ms'] is! int ||
      DateTime.now().millisecondsSinceEpoch >= q['deadline_ms']) {
    throw const FormatException('request expired before execution');
  }
}

// A topology snapshot token, not a persistent Windows display identity.
String _screenId(Screen s) =>
    jsonEncode([pocRect(s.frame), pocRect(s.visibleFrame), s.scaleFactor]);

Future<Map<String, dynamic>> _dispatch(Map<String, dynamic> q) async {
  _checkDeadline(q);
  final screens = await getScreenList();
  if (q['operation'] == 'displays') {
    return _reply(q)
      ..['displays'] = screens
          .map((s) => {
                'display_id': _screenId(s),
                'frame': pocRect(s.frame),
                'work_area': pocRect(s.visibleFrame),
                'scale_factor': s.scaleFactor,
              })
          .toList();
  }
  if (!['list', 'get', 'layout', 'hide', 'active'].contains(q['operation'])) {
    return _reply(q, error: 'UNSUPPORTED_OPERATION');
  }
  if (q['operation'] == 'layout') {
    final rect = parsePocRect(q['rect']);
    final matches = screens.where((s) => _screenId(s) == q['display_id']);
    if (matches.length != 1) {
      return _reply(q, error: 'DISPLAY_CHANGED_OR_MISSING');
    }
    if (matches.single.visibleFrame.intersect(rect) != rect) {
      return _reply(q, error: 'OUTSIDE_WORK_AREA');
    }
  }
  final sessions = <dynamic>[];
  for (final id in await DesktopMultiWindow.getAllSubWindowIds()) {
    final result = await DesktopMultiWindow.invokeMethod(
        id, windowLayoutPocMethod, jsonEncode({...q, 'operation': 'list'}));
    if (result is String) sessions.addAll(jsonDecode(result)['sessions']);
  }
  if (q['operation'] == 'list') return _reply(q)..['sessions'] = sessions;
  final matches = sessions.where((s) => s['session_id'] == q['session_id']);
  if (matches.length != 1) {
    return _reply(q,
        error: matches.isEmpty ? 'SESSION_NOT_FOUND' : 'AMBIGUOUS_SESSION');
  }
  _checkDeadline(q);
  final result = await DesktopMultiWindow.invokeMethod(
      matches.single['window_id'], windowLayoutPocMethod, jsonEncode(q));
  if (result is! String) return _reply(q, error: 'WINDOW_UNAVAILABLE');
  return Map<String, dynamic>.from(jsonDecode(result));
}

Future<void> startWindowLayoutPoc() async {
  if (!windowLayoutPocEnabled || !Platform.isWindows) return;
  final token = Platform.environment['RUSTDESK_LAYOUT_TOKEN'] ?? '';
  final port = int.tryParse(Platform.environment['RUSTDESK_LAYOUT_PORT'] ?? '');
  if (token.length < 32 || port == null || port < 1024 || port > 65535) {
    debugPrint('layout POC disabled: token >=32 characters and port required');
    return;
  }
  try {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, port);
    server.idleTimeout = const Duration(seconds: 5);
    // Do not time out dispatch and start another mutation: the first native
    // operation might still run. Clients time out independently, as unknown.
    await for (final request in server) {
      Map<String, dynamic> q = {};
      Map<String, dynamic> response;
      try {
        if (request.method != 'POST' ||
            request.headers.value('authorization') != 'Bearer $token') {
          request.response.statusCode = HttpStatus.unauthorized;
          response = _reply(q, error: 'UNAUTHORIZED');
        } else if (request.contentLength < 0 || request.contentLength > 8192) {
          response = _reply(q, error: 'INVALID_REQUEST_SIZE');
        } else {
          final body = await utf8.decoder
              .bind(request)
              .join()
              .timeout(const Duration(seconds: 2));
          q = Map<String, dynamic>.from(jsonDecode(body));
          if (q['request_id'] is! String ||
              (q['request_id'] as String).length > 128) {
            throw const FormatException(
                'request_id required, maximum 128 characters');
          }
          response = await _dispatch(q);
        }
      } catch (e) {
        response = _reply(q, error: 'REQUEST_FAILED', message: e.toString());
      }
      try {
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode(response));
        await request.response.close();
      } catch (e) {
        debugPrint('layout POC reply unavailable: $e');
      }
    }
  } catch (e) {
    debugPrint('layout POC listener unavailable: $e');
  }
}

Future<String> handleWindowLayoutPoc(
    dynamic arguments, int windowId, DesktopTabController tabs) async {
  final q = Map<String, dynamic>.from(jsonDecode(arguments as String));
  try {
    List<RemotePage> pages() => tabs.state.value.tabs
        .map((tab) => tab.page)
        .whereType<RemotePage>()
        .toList();
    bool valid() =>
        pages().length == 1 &&
        pages().single.ffi.sessionId.toString() == q['session_id'];
    if (q['operation'] == 'list') {
      return jsonEncode(_reply(q)
        ..['sessions'] = pages()
            .map((p) => {
                  'peer_id': p.id,
                  'session_id': p.ffi.sessionId.toString(),
                  'window_id': windowId,
                  'tab_count': tabs.length,
                  'peer_info_received': p.ffi.ffiModel.pi.displays.isNotEmpty,
                  'first_image_received':
                      !p.ffi.ffiModel.waitForFirstImage.value,
                })
            .toList());
    }
    if (!valid()) {
      return jsonEncode(_reply(q, error: 'SESSION_MISSING_OR_SHARED'));
    }
    final window = WindowController.fromWindowId(windowId);
    final mode = await _isFullscreen(windowId)
        ? 'fullscreen'
        : await window.isMaximized()
            ? 'maximized'
            : await window.isMinimized()
                ? 'minimized'
                : 'normal';
    if (q['operation'] != 'get' && mode != 'normal') {
      return jsonEncode(
          _reply(q, error: 'WINDOW_MODE_UNSUPPORTED')..['window_mode'] = mode);
    }
    _checkDeadline(q);
    if (!valid()) return jsonEncode(_reply(q, error: 'SESSION_NOT_FOUND'));
    Rect? wanted;
    switch (q['operation']) {
      case 'layout':
        wanted = parsePocRect(q['rect']);
        await window.setFrame(wanted);
        break;
      case 'hide':
        await window.hide();
        break;
      case 'active':
        // This plugin's show always requests foreground. Never imply otherwise.
        if (q['focus'] != true) {
          return jsonEncode(_reply(q, error: 'NO_FOCUS_SHOW_UNSUPPORTED'));
        }
        await window.show();
        break;
    }
    final first = await window.getFrame();
    await Future<void>.delayed(const Duration(milliseconds: 150));
    final actual = await window.getFrame();
    final hidden = await window.isHidden();
    final actualMode = await _isFullscreen(windowId)
        ? 'fullscreen'
        : await window.isMaximized()
            ? 'maximized'
            : await window.isMinimized()
                ? 'minimized'
                : 'normal';
    if (!valid()) {
      return jsonEncode(_reply(q, error: 'SESSION_CHANGED_DURING_REQUEST'));
    }
    final result = _reply(q)
      ..['actual_rect'] = pocRect(actual)
      ..['window_id'] = windowId
      ..['window_visibility'] = hidden ? 'hidden' : 'visible'
      ..['window_mode'] = actualMode
      ..['identity_valid'] = true
      ..['stable_two_samples'] = first == actual
      ..['observation_interval_ms'] = 150;
    if (first != actual ||
        actualMode != mode ||
        (wanted != null && actual != wanted)) {
      result['operation_status'] = 'error';
      result['error_code'] = 'RECT_NOT_CONFIRMED';
    } else if ((q['operation'] == 'hide' && !hidden) ||
        (q['operation'] == 'active' && hidden)) {
      result['operation_status'] = 'error';
      result['error_code'] = 'VISIBILITY_NOT_CONFIRMED';
    }
    return jsonEncode(result);
  } catch (e) {
    return jsonEncode(
        _reply(q, error: 'WINDOW_REQUEST_FAILED', message: e.toString()));
  }
}
