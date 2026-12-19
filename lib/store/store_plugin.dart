/// In-process store contract for stores that do not need the Python sidecar.
///
/// [PluginController] exposes these stores next to store plugins loaded from
/// the sidecar, so platforms without Python can still search and download.
library;

abstract class Store {
  /// Display name; also the key callers pass to [PluginController].
  String get name;

  String get version;

  String get description;

  /// Searches the store and returns rows shaped like the sidecar's
  /// `StoreResult` JSON maps.
  Future<List<Map<String, Object?>>> search(
    String query, {
    int maxResults = 10,
    double timeout = 60.0,
  });

  /// Resolves [result] to a direct download URL, or returns null when no
  /// trusted link can be found.
  Future<Map<String, Object?>?> fetchDownload(
    Map<String, Object?> result, {
    double timeout = 60.0,
  });

  /// Releases resources; stores without any may keep this no-op.
  void close() {}
}
