import 'site_browser_bridge.dart';

/// Fail-closed non-Web stub for [SiteBrowserBridge].
class _StubSiteBrowserBridge extends SiteBrowserBridge {
  const _StubSiteBrowserBridge();

  @override
  Future<SiteSessionStatus> checkSession() async =>
      SiteSessionStatus.unauthorized;

  @override
  Future<void> logout() async {}

  @override
  void replaceLocation(String url) {}

  @override
  void openLegalPath(String path) {}
}

SiteBrowserBridge createPlatformSiteBrowserBridge() =>
    const _StubSiteBrowserBridge();
