/// App-facing facade over the plugin sidecar.
///
/// Owns a [SidecarClient] bound to one plugin directory.  Starts the
/// sidecar and loads every plugin zip in the directory on [start].
library;

import 'dart:async';

import 'package:flutter/foundation.dart';

import '../store/store_plugin.dart';
import 'sidecar_client.dart';

export 'sidecar_client.dart'
    show PluginInfo, PluginLoadResult, LoadedPlugins, SidecarException;

class PluginController extends ChangeNotifier {
  PluginController({
    required this.pluginDir,
    SidecarClient? client,
    List<Store> builtInStores = const [],
  }) : client = client ?? SidecarClient(),
       _builtInStores = {for (final store in builtInStores) store.name: store} {
    // A fresh sidecar process starts with an empty plugin registry; reload it
    // before retried requests reach the plugins.
    this.client.onRestart = _restoreAfterRestart;
  }

  final String pluginDir;
  final SidecarClient client;

  /// Stores that run in-process because the platform cannot host the Python
  /// sidecar (Android).  They need no start() and take precedence over a
  /// same-named sidecar store.
  final Map<String, Store> _builtInStores;

  bool _started = false;
  bool _disposed = false;
  Future<void>? _starting;
  List<PluginInfo> _metadata = const [];
  List<PluginInfo> _stores = const [];

  /// Start the sidecar (if not already running) and load all plugins.
  ///
  /// Concurrent callers share one in-flight start.  Idempotent while the
  /// plugins are loaded and the client is healthy; when the client spent its
  /// restart budget and went down, this is the way back: the client is
  /// respawned and the plugins are loaded into the fresh process.
  Future<void> start() {
    if (_started && client.isHealthy) return Future<void>.value();
    return _starting ??= _start();
  }

  Future<void> _start() async {
    try {
      if (!client.isHealthy) {
        // Only an explicit start clears a spent restart budget; the client
        // will not respawn on demand anymore.
        _clearPlugins();
        await client.start();
      }
      await _loadAll();
    } finally {
      _starting = null;
    }
  }

  Future<void> _loadAll() async {
    final loaded = await client.loadAll(pluginDir);
    _metadata = loaded.metadata;
    _stores = loaded.stores;
    _started = true;
    debugPrint(
      'Vellum: loaded ${_metadata.length} metadata plugins and '
      '${_stores.length} store plugins',
    );
    _notify();
  }

  /// Re-loads every plugin after the sidecar process was respawned.
  Future<void> _restoreAfterRestart() async {
    if (_disposed) return;
    _clearPlugins();
    await _loadAll();
  }

  /// Forgets the loaded plugins because a fresh sidecar process starts with an
  /// empty registry; the old lists would describe plugins that no longer exist.
  void _clearPlugins() {
    _started = false;
    _metadata = const [];
    _stores = const [];
    _notify();
  }

  Future<void> _ensureStarted() async {
    if (!_started) await start();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  /// Install a plugin zip: the sidecar copies it into [pluginDir] and loads
  /// it.  Returns the load result (`kind` is `'metadata'` or `'store'`).
  Future<PluginLoadResult> addPlugin(String zipPath) async {
    await _ensureStarted();
    final result = await client.load(pluginDir, zipPath);
    await _refresh();
    return result;
  }

  /// Remove a metadata plugin by name (metadata plugins only).
  Future<bool> removePlugin(String name) async {
    await _ensureStarted();
    final removed = await client.unload(pluginDir, name);
    await _refresh();
    return removed;
  }

  Future<void> _refresh() async {
    final loaded = await client.loaded(pluginDir);
    _metadata = loaded.metadata;
    _stores = loaded.stores;
    _notify();
  }

  /// Currently loaded metadata plugins.
  List<PluginInfo> metadataPlugins() => List.unmodifiable(_metadata);

  /// Built-in stores plus currently loaded sidecar store plugins.
  List<PluginInfo> storePlugins() => List.unmodifiable([
    for (final store in _builtInStores.values)
      PluginInfo(
        name: store.name,
        version: store.version,
        description: store.description,
      ),
    for (final info in _stores)
      if (!_builtInStores.containsKey(info.name)) info,
  ]);

  Future<List<Map<String, Object?>>> metadataSearch({
    String title = '',
    List<String>? authors,
    String isbn = '',
    double timeout = 15.0,
  }) async {
    await _ensureStarted();
    return client.metadataSearch(
      title: title,
      authors: authors,
      isbn: isbn,
      timeout: timeout,
    );
  }

  Future<Uint8List?> downloadCover(
    Map<String, Object?> meta, {
    double timeout = 15.0,
  }) async {
    await _ensureStarted();
    return client.downloadCover(meta, timeout: timeout);
  }

  Future<List<Map<String, Object?>>> storeSearch(
    String store,
    String query, {
    int maxResults = 10,
    double timeout = 60.0,
  }) async {
    final builtIn = _builtInStores[store];
    if (builtIn != null) {
      return builtIn.search(query, maxResults: maxResults, timeout: timeout);
    }
    await _ensureStarted();
    return client.storeSearch(
      store,
      query,
      maxResults: maxResults,
      timeout: timeout,
    );
  }

  Future<Map<String, Object?>?> storeFetchDownload(
    String store,
    Map<String, Object?> result, {
    double timeout = 60.0,
  }) async {
    final builtIn = _builtInStores[store];
    if (builtIn != null) {
      return builtIn.fetchDownload(result, timeout: timeout);
    }
    await _ensureStarted();
    return client.storeFetchDownload(store, result, timeout: timeout);
  }

  /// Kill the sidecar process.
  @override
  void dispose() {
    _disposed = true;
    client.onRestart = null;
    unawaited(client.dispose());
    for (final store in _builtInStores.values) {
      store.close();
    }
    super.dispose();
  }
}
