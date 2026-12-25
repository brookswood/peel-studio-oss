import 'dart:convert';
import 'dart:js_interop';

import 'site_browser_bridge.dart';

@JS('window.fetch')
external JSPromise<_JsResponse> _jsFetch(JSString url, JSAny? options);

@JS('window.location.replace')
external void _jsLocationReplace(JSString url);

@JS('window.location.assign')
external void _jsLocationAssign(JSString url);

@JS('window.open')
external JSAny? _jsWindowOpen(
  JSString url,
  JSString target,
  JSString features,
);

extension type _JsResponse(JSObject _) implements JSObject {
  external JSNumber get status;
  external JSPromise<JSString> text();
}

/// Web implementation of [SiteBrowserBridge] using `dart:js_interop`.
class _WebSiteBrowserBridge extends SiteBrowserBridge {
  const _WebSiteBrowserBridge();

  static const String _sessionEndpoint = '/web/auth/session';
  static const String _logoutEndpoint = '/web/auth/logout';

  @override
  Future<SiteSessionStatus> checkSession() async {
    try {
      final JSAny? options = <String, Object>{
        'method': 'GET',
        'credentials': 'same-origin',
        'cache': 'no-store',
        'headers': <String, String>{
          'Accept': 'application/json',
        },
      }.jsify();

      final _JsResponse response =
          await _jsFetch(_sessionEndpoint.toJS, options).toDart;
      final int statusCode = response.status.toDartInt;
      if (statusCode != 200) {
        return classifySessionResponse(statusCode: statusCode);
      }

      final String rawBody = (await response.text().toDart).toDart;
      final Object? decoded = jsonDecode(rawBody);
      return classifySessionResponse(
        statusCode: statusCode,
        decodedJson: decoded,
      );
    } catch (_) {
      return SiteSessionStatus.transientError;
    }
  }

  @override
  Future<void> logout() async {
    try {
      final JSAny? options = <String, Object>{
        'method': 'POST',
        'credentials': 'same-origin',
        'cache': 'no-store',
        'headers': <String, String>{
          'Accept': 'application/json',
        },
      }.jsify();
      await _jsFetch(_logoutEndpoint.toJS, options).toDart;
    } catch (_) {
      // Best-effort logout; caller still clears local state and redirects.
    }
  }

  @override
  void replaceLocation(String url) {
    _jsLocationReplace(url.toJS);
  }

  @override
  void openLegalPath(String path) {
    final JSAny? opened = _jsWindowOpen(
      path.toJS,
      '_blank'.toJS,
      'noopener,noreferrer'.toJS,
    );
    if (opened == null) {
      _jsLocationAssign(path.toJS);
    }
  }
}

SiteBrowserBridge createPlatformSiteBrowserBridge() =>
    const _WebSiteBrowserBridge();
