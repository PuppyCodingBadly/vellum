/// Services whose implementation differs between desktop and mobile.
///
/// One module owns every "which platform am I on?" decision, so callers ask
/// for a capability ([supportsPlugins], [pickerCopiesFiles]) instead of
/// testing the platform themselves.
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// Desktop/mobile capabilities and the writable directories Vellum uses.
///
/// [initialize] must run once before the services are built; every getter has
/// a desktop fallback so tests and tools that never call it behave as before.
class VellumPlatform {
  VellumPlatform._();

  static bool get isAndroid => Platform.isAndroid;

  static bool get isIOS => Platform.isIOS;

  /// Linux, macOS or Windows: the platforms with a real desktop window.
  static bool get isDesktop => !isAndroid && !isIOS;

  /// Whether the Python calibre-plugin sidecar can run.
  ///
  /// Android has no bundled Python interpreter and no way to spawn the
  /// sidecar, so plugins are a desktop feature.
  static bool get supportsPlugins => isDesktop;

  /// Whether a folder picker can return a usable directory path.
  ///
  /// Android's storage access framework hands out document trees, not plain
  /// paths, and `file_selector` does not implement directory picking there.
  static bool get supportsDirectoryPicker => isDesktop;

  /// Whether a file picker returns a temporary copy of each chosen file.
  ///
  /// Android's picker copies the document into the app cache; the copy can be
  /// evicted, so imports must move the file into the library first.
  static bool get pickerCopiesFiles => !isDesktop;

  /// Whether the Tesseract CLI is available for OCR reflow of scanned PDFs.
  static bool get supportsOcr => isDesktop;

  static String? _dataDir;
  static String? _cacheDir;

  /// Resolves the platform's data and cache directories and creates them.
  ///
  /// Android's `path_provider` roots live inside the app's private storage, so
  /// no storage permission is required. Desktop keeps the XDG layout Vellum
  /// has always used.
  static Future<void> initialize() async {
    if (isDesktop) {
      _dataDir ??= _desktopDataDir();
      _cacheDir ??= _desktopCacheDir();
    } else {
      final support = await getApplicationSupportDirectory();
      final cache = await getApplicationCacheDirectory();
      _dataDir = p.join(support.path, 'vellum');
      _cacheDir = p.join(cache.path, 'vellum');
    }
    Directory(dataDir).createSync(recursive: true);
    Directory(cacheDir).createSync(recursive: true);
  }

  /// Writable application data: config, library, covers, plugins.
  static String get dataDir => _dataDir ??= _desktopDataDir();

  /// Disposable reader caches.
  static String get cacheDir => _cacheDir ??= _desktopCacheDir();

  /// `$XDG_CACHE_HOME/vellum`, or `~/.cache/vellum`.
  static String _desktopCacheDir() {
    final xdg = Platform.environment['XDG_CACHE_HOME'];
    final base = (xdg != null && xdg.isNotEmpty)
        ? xdg
        : '${Platform.environment['HOME'] ?? Directory.current.path}/.cache';
    return p.join(base, 'vellum');
  }

  /// `$XDG_DATA_HOME/vellum`, or `~/.local/share/vellum`.
  static String _desktopDataDir() {
    final xdg = Platform.environment['XDG_DATA_HOME'];
    final base = (xdg != null && xdg.isNotEmpty)
        ? xdg
        : '${Platform.environment['HOME'] ?? Directory.current.path}/.local/share';
    return p.join(base, 'vellum');
  }
}
