/// Window controls, with an Android equivalent for each one that exists.
///
/// `window_manager` has no Android implementation, so this module is the only
/// place that talks to it. On Android, fullscreen becomes immersive mode and
/// closing the window becomes the system back action.
library;

import 'package:flutter/services.dart';
import 'package:window_manager/window_manager.dart';

import 'platform.dart';

/// Fullscreen, close and quit, translated to the running platform.
class VellumWindow {
  VellumWindow._();

  /// Whether Android is currently in immersive (fullscreen) mode.
  static bool _immersive = false;

  /// Initializes the desktop window plugin; a no-op on Android and iOS.
  static Future<void> initialize() async {
    if (VellumPlatform.isDesktop) await windowManager.ensureInitialized();
  }

  /// Shows and focuses the desktop window once the runner is ready.
  ///
  /// Android shows its own activity, so this does nothing there.
  static Future<void> show({VoidCallback? onReady}) async {
    if (!VellumPlatform.isDesktop) return;
    await windowManager.waitUntilReadyToShow(
      const WindowOptions(
        title: 'Vellum',
        size: Size(1100, 750),
        minimumSize: Size(480, 600),
        center: true,
        titleBarStyle: TitleBarStyle.normal,
      ),
      () async {
        await windowManager.show();
        await windowManager.focus();
        onReady?.call();
      },
    );
  }

  /// True when the window has no system decoration or status bar.
  static Future<bool> isFullscreen() async {
    if (!VellumPlatform.isDesktop) return _immersive;
    try {
      return await windowManager.isFullScreen();
    } catch (_) {
      return false;
    }
  }

  /// Enters or leaves fullscreen, hiding the status and navigation bars on
  /// Android.
  static Future<void> setFullscreen(bool value) async {
    if (!VellumPlatform.isDesktop) {
      _immersive = value;
      await SystemChrome.setEnabledSystemUIMode(
        value ? SystemUiMode.immersiveSticky : SystemUiMode.edgeToEdge,
      );
      return;
    }
    await windowManager.setFullScreen(value);
  }

  /// Toggles fullscreen; safe to call on every platform.
  static Future<void> toggleFullscreen() async {
    try {
      await setFullscreen(!await isFullscreen());
    } catch (_) {
      // Window management is unavailable outside a desktop window.
    }
  }

  /// Closes the window; on Android this leaves the app through the system.
  static Future<void> close() async {
    if (!VellumPlatform.isDesktop) {
      await SystemNavigator.pop();
      return;
    }
    await windowManager.close();
  }

  /// Quits the application.
  static Future<void> quit() async {
    if (!VellumPlatform.isDesktop) {
      await SystemNavigator.pop();
      return;
    }
    await windowManager.destroy();
  }
}
