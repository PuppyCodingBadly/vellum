/// Dart port of the Library Genesis store plugin.
///
/// The plugin was written for calibre/Vellum's Python sidecar, which Android
/// cannot run. This class keeps the same JSON API flow, mirror health and
/// validation rules so the functionality ships as a built-in Android store.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'store_plugin.dart';

const String libgenVersion = '0.2.0';
const String libgenUserAgent = 'LibgenStorePlugin/$libgenVersion';

/// Frontends that expose the same JSON search and download endpoints.
const List<String> libgenMirrors = [
  'https://libgen.me',
  'https://libgen.net',
  'https://libgen.xyz',
  'https://libgen.pw',
  'https://randombook.org',
];

const double libgenDefaultTimeout = 60.0;
const double libgenMaxTimeout = 120.0;
const double libgenMaxRequestTimeout = 15.0;
const double libgenMaxResolveRequestTimeout = 8.0;
const double libgenMaxMirrorSearchTime = 25.0;
const int libgenMaxResponseBytes = 8 * 1024 * 1024;
const int libgenMaxQueryLength = 500;
const int libgenMaxSearchResults = 200;
const int libgenMaxRetries = 3;
const double libgenMirrorFailureCooldown = 60.0;
const int _maxRedirects = 10;

/// Response status that callers may retry when it is 429 or a server error.
class _HttpStatusException implements Exception {
  const _HttpStatusException(this.statusCode);

  final int statusCode;

  @override
  String toString() => 'HttpStatusException($statusCode)';
}

/// A Library Genesis search and download resolver that runs in-process.
///
/// [mirrors] and [client] are injectable for tests; production uses the
/// public HTTPS mirrors and a fresh [http.Client].
class LibgenStore implements Store {
  LibgenStore({List<String> mirrors = libgenMirrors, http.Client? client})
    : _mirrors = List.unmodifiable([
        for (final mirror in mirrors)
          if (_urlOrigin(mirror) case final origin?) origin,
      ]),
      _mirrorOrigins = {
        for (final mirror in mirrors)
          if (_urlOrigin(mirror) case final origin?) origin,
      },
      _client = client ?? http.Client(),
      _ownsClient = client == null;

  final List<String> _mirrors;
  final Set<String> _mirrorOrigins;
  final http.Client _client;
  final bool _ownsClient;
  final Stopwatch _clock = Stopwatch()..start();

  String? _lastGoodMirror;
  final Map<String, double> _unavailableUntil = {};

  @override
  String get name => 'Library Genesis';

  @override
  String get version => libgenVersion;

  @override
  String get description =>
      'Searches Library Genesis and resolves direct ebook downloads.';

  @override
  void close() {
    if (_ownsClient) _client.close();
  }

  double _now() => _clock.elapsedMicroseconds / 1000000.0;

  // -- URL validation -------------------------------------------------------

  /// Normalized HTTP origin, matching the Python plugin's validation: no
  /// credentials, whitespace, percent-escapes in the host, or bad ports.
  static String? _urlOrigin(Object? value) {
    if (value == null) return null;
    final raw = value.toString();
    final Uri uri;
    try {
      uri = Uri.parse(raw);
    } on FormatException {
      return null;
    }
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') return null;

    // Dart normalizes credentials, spaces and percent-escapes away while
    // parsing, so inspect the raw authority before trusting the parsed host.
    final schemeEnd = raw.indexOf('://');
    if (schemeEnd >= 0) {
      final rest = raw.substring(schemeEnd + 3);
      var end = rest.length;
      for (final separator in const ['/', '?', '#']) {
        final index = rest.indexOf(separator);
        if (index >= 0 && index < end) end = index;
      }
      final authority = rest.substring(0, end);
      if (authority.contains('@') ||
          authority.contains('%') ||
          RegExp(r'\s').hasMatch(authority)) {
        return null;
      }
    }

    final host = uri.host;
    if (host.isEmpty || host.contains('%') || RegExp(r'\s').hasMatch(host)) {
      return null;
    }
    var normalizedHost = host.toLowerCase().replaceFirst(RegExp(r'\.+$'), '');
    if (normalizedHost.isEmpty) return null;

    final port = uri.hasPort ? uri.port : (scheme == 'http' ? 80 : 443);
    if (port < 0 || port > 65535) return null;
    final authorityHost = normalizedHost.contains(':')
        ? '[$normalizedHost]'
        : normalizedHost;
    final defaultPort = scheme == 'http' ? 80 : 443;
    final authority = port == defaultPort
        ? authorityHost
        : '$authorityHost:$port';
    return '$scheme://$authority';
  }

  /// A well-formed HTTP(S) URL without credentials or a fragment.
  static String? _safeHttpUrl(Object? value, {String? base}) {
    if (value == null) return null;
    final raw = value.toString().trim();
    if (raw.isEmpty) return null;

    String candidate;
    if (base != null && _urlOrigin(raw) == null) {
      // Reject a malformed absolute URL instead of letting resolve normalize
      // it into something that looks valid (for example a bad host escape).
      if (_hasScheme(raw)) return null;
      try {
        candidate = Uri.parse(base).resolve(raw).toString();
      } on FormatException {
        return null;
      }
    } else {
      candidate = raw;
    }

    final Uri uri;
    try {
      uri = Uri.parse(candidate);
    } on FormatException {
      return null;
    }
    final origin = _urlOrigin(candidate);
    if (origin == null || uri.fragment.isNotEmpty) return null;
    final path = uri.path.isEmpty ? '/' : uri.path;
    final query = uri.query.isEmpty ? '' : '?${uri.query}';
    return '$origin$path$query';
  }

  static bool _hasScheme(String value) =>
      RegExp(r'^[A-Za-z][A-Za-z0-9+.-]*:').hasMatch(value);

  static String _hostForLog(Object? value) {
    try {
      final host = Uri.parse(value.toString()).host;
      return host.isEmpty ? 'unknown host' : host;
    } on FormatException {
      return 'unknown host';
    }
  }

  static void _logFailure(String message, Object error) {
    developer.log('$message (${error.runtimeType})', name: 'vellum.libgen');
  }

  // -- HTTP -----------------------------------------------------------------

  Map<String, String> _headers() => const {
    'User-Agent': libgenUserAgent,
    'Accept': 'application/json, */*;q=0.8',
    'Accept-Encoding': 'identity',
    'Accept-Language': 'en-US,en;q=0.8',
  };

  /// Fetches [url], following only same-origin redirects and capping the body.
  ///
  /// [data] null sends GET; an empty byte list sends POST with an empty body,
  /// which the decrypt endpoint requires.
  Future<Uint8List> _fetch(
    String url,
    double timeout, {
    Uint8List? data,
  }) async {
    var current = _safeHttpUrl(url);
    if (current == null) {
      throw const FormatException('invalid HTTP request URL');
    }
    if (!timeout.isFinite || timeout <= 0) {
      throw TimeoutException('Library Genesis request timed out');
    }

    final abort = Completer<void>();
    final timer = Timer(
      Duration(microseconds: (timeout * 1000000).round()),
      () {
        if (!abort.isCompleted) abort.complete();
      },
    );
    try {
      var method = data == null ? 'GET' : 'POST';
      var body = data;
      for (var redirects = 0; ; redirects++) {
        final response = await _send(current!, method, body, abort.future);
        final status = response.statusCode;
        if (_isRedirect(status)) {
          final location = response.headers['location'];
          await response.stream.listen(null).cancel();
          if (location == null || location.isEmpty) {
            throw _HttpStatusException(status);
          }
          if (redirects >= _maxRedirects) {
            throw const HttpException('too many redirects');
          }
          final target = Uri.parse(current).resolve(location).toString();
          if (_urlOrigin(target) != _urlOrigin(current)) {
            throw StateError('refusing cross-origin redirect');
          }
          final safeTarget = _safeHttpUrl(target);
          if (safeTarget == null) {
            throw StateError('refusing invalid redirect target');
          }
          current = safeTarget;
          if (status == 303 ||
              (status != 307 && status != 308 && method == 'POST')) {
            method = 'GET';
            body = null;
          }
          continue;
        }
        if (status < 200 || status >= 300) {
          await response.stream.listen(null).cancel();
          throw _HttpStatusException(status);
        }
        return await _readCapped(response.stream, libgenMaxResponseBytes);
      }
    } on http.RequestAbortedException {
      if (abort.isCompleted) {
        throw TimeoutException('Library Genesis request timed out');
      }
      rethrow;
    } on http.ClientException {
      if (abort.isCompleted) {
        throw TimeoutException('Library Genesis request timed out');
      }
      rethrow;
    } finally {
      timer.cancel();
    }
  }

  Future<http.StreamedResponse> _send(
    String url,
    String method,
    Uint8List? body,
    Future<void> abortTrigger,
  ) async {
    final request = http.AbortableRequest(
      method,
      Uri.parse(url),
      abortTrigger: abortTrigger,
    );
    request.followRedirects = false;
    request.headers.addAll(_headers());
    if (body != null) request.bodyBytes = body;
    return _client.send(request);
  }

  static bool _isRedirect(int status) =>
      status == 301 ||
      status == 302 ||
      status == 303 ||
      status == 307 ||
      status == 308;

  static Future<Uint8List> _readCapped(
    Stream<List<int>> stream,
    int maxBytes,
  ) async {
    final builder = BytesBuilder(copy: false);
    var length = 0;
    await for (final chunk in stream) {
      length += chunk.length;
      if (length > maxBytes) {
        throw const FormatException(
          'Library Genesis response exceeded the size limit',
        );
      }
      builder.add(chunk);
    }
    return builder.takeBytes();
  }

  Future<Map<String, Object?>> _loadJson(
    String url,
    double timeout, {
    Uint8List? data,
  }) async {
    final raw = await _fetch(url, timeout, data: data);
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(raw, allowMalformed: true));
    } on FormatException catch (error) {
      throw FormatException(
        'invalid JSON response from Library Genesis: $error',
      );
    }
    if (decoded is! Map) {
      throw const FormatException(
        'unexpected JSON response from Library Genesis',
      );
    }
    final payload = Map<String, Object?>.from(decoded);
    if (payload['isError'] == true) {
      throw const FormatException('Library Genesis API reported an error');
    }
    return payload;
  }

  static bool _isTransient(Object error) {
    if (error is _HttpStatusException) {
      return error.statusCode >= 500 || error.statusCode == 429;
    }
    return error is TimeoutException ||
        error is IOException ||
        error is http.ClientException ||
        error is OSError;
  }

  Future<Map<String, Object?>> _loadJsonWithRetries(
    String url,
    double deadline,
    int retries, {
    Uint8List? data,
  }) async {
    Object? lastError;
    final attempts = retries + 1;
    for (var attempt = 0; attempt < attempts; attempt++) {
      final remaining = deadline - _now();
      if (remaining <= 0) break;
      final attemptsLeft = attempts - attempt;
      final requestTimeout = math.min(
        remaining / attemptsLeft,
        libgenMaxResolveRequestTimeout,
      );
      try {
        return await _loadJson(url, requestTimeout, data: data);
      } catch (error) {
        if (!_isTransient(error)) rethrow;
        lastError = error;
      }
      if (attempt + 1 < attempts) {
        final pause = math.min(
          0.1 * (1 << attempt),
          math.max(0.0, deadline - _now() - 0.01),
        );
        if (pause > 0) {
          await Future<void>.delayed(
            Duration(microseconds: (pause * 1000000).round()),
          );
        }
      }
    }
    if (lastError != null) throw lastError;
    throw TimeoutException('Library Genesis request timed out');
  }

  // -- Bounds and text helpers ---------------------------------------------

  static double _boundedTimeout(double value) {
    if (!value.isFinite) return libgenDefaultTimeout;
    return value.clamp(0.0, libgenMaxTimeout).toDouble();
  }

  static int _boundedCount(int value, {required int maximum}) =>
      value.clamp(0, maximum).toInt();

  static int _retryCount(int retries) =>
      retries.clamp(0, libgenMaxRetries).toInt();

  static String _truncate(String value, int limit) {
    if (value.length <= limit) return value;
    final buffer = StringBuffer();
    var count = 0;
    for (final rune in value.runes) {
      if (count >= limit) break;
      buffer.writeCharCode(rune);
      count++;
    }
    return buffer.toString();
  }

  /// Collapses whitespace and bounds a scalar value, matching the Python
  /// plugin's `_text`: booleans, lists, maps and null become empty strings.
  static String _text(Object? value, {int limit = 1000}) {
    if (value == null || value is bool) return '';
    if (value is! String && value is! num) return '';
    final collapsed = value
        .toString()
        .split(RegExp(r'\s+'))
        .where((part) => part.isNotEmpty)
        .join(' ');
    return _truncate(collapsed, limit);
  }

  static String _bookId(Object? value) {
    final text = _text(value, limit: 32);
    return RegExp(r'^[0-9]+$').hasMatch(text) ? text : '';
  }

  static String _authors(Object? value) {
    if (value is List) {
      final names = <String>[];
      for (final item in value) {
        final author = _text(item, limit: 300);
        if (author.isNotEmpty) names.add(author);
      }
      return _truncate(names.join(', '), 1000);
    }
    return _text(value, limit: 1000);
  }

  static String _format(Object? value) {
    var extension = _text(value, limit: 16).toUpperCase();
    extension = extension.replaceFirst(RegExp(r'^\.+'), '');
    return RegExp(r'^[A-Z0-9][A-Z0-9+_-]{0,11}$').hasMatch(extension)
        ? extension
        : '';
  }

  // -- Mirror state ---------------------------------------------------------

  List<String> _orderedMirrors() {
    final now = _now();
    var ready = [
      for (final mirror in _mirrors)
        if ((_unavailableUntil[mirror] ?? 0.0) <= now) mirror,
    ];
    final cached = _lastGoodMirror;
    if (ready.isEmpty) {
      // If every mirror recently failed, retry the whole set rather than
      // leaving the store unavailable for the entire cooldown period.
      ready = List.of(_mirrors);
    }
    final ordered = <String>{};
    if (cached != null && ready.contains(cached)) ordered.add(cached);
    ordered.addAll(ready);
    return ordered.toList();
  }

  void _rememberMirror(String baseUrl) {
    _lastGoodMirror = baseUrl;
    _unavailableUntil.remove(baseUrl);
  }

  void _markMirrorFailed(String baseUrl) {
    _unavailableUntil[baseUrl] = _now() + libgenMirrorFailureCooldown;
    if (_lastGoodMirror == baseUrl) _lastGoodMirror = null;
  }

  bool _trustedOrigin(String? origin, String? expectedOrigin) {
    if (origin == null) return false;
    return _mirrorOrigins.contains(origin) || origin == expectedOrigin;
  }

  // -- Query strings --------------------------------------------------------

  /// Non-empty values for [key] in [uri], matching Python's `parse_qs`.
  static List<String> _queryValues(Uri uri, String key) {
    if (!uri.hasQuery) return const [];
    final values = <String>[];
    for (final pair in uri.query.split('&')) {
      if (pair.isEmpty) continue;
      final equals = pair.indexOf('=');
      final rawName = equals < 0 ? pair : pair.substring(0, equals);
      final rawValue = equals < 0 ? '' : pair.substring(equals + 1);
      try {
        final name = Uri.decodeQueryComponent(rawName);
        final value = Uri.decodeQueryComponent(rawValue);
        if (name == key && value.isNotEmpty) values.add(value);
      } on ArgumentError {
        continue;
      } on FormatException {
        continue;
      }
    }
    return values;
  }

  // -- Search ---------------------------------------------------------------

  Future<List<Map<String, Object?>>> _searchSpa(
    String baseUrl,
    String query,
    int maxResults,
    double deadline,
  ) async {
    final results = <Map<String, Object?>>[];
    final seen = <String>{};
    var offset = 0;
    while (results.length < maxResults) {
      final remaining = deadline - _now();
      if (remaining <= 0) break;
      final params =
          'query=${Uri.encodeQueryComponent(query)}'
          '&collection=libgen&from=$offset';
      final payload = await _loadJson(
        '$baseUrl/api/search/by-params?$params',
        math.min(remaining, libgenMaxRequestTimeout),
      );
      final data = payload['result'];
      if (data is! Map) {
        throw const FormatException(
          'Library Genesis returned no result object',
        );
      }
      final books = data['books'];
      if (books is! List) {
        throw const FormatException('Library Genesis returned no book list');
      }
      final rawTotal = data['total'];
      final total = rawTotal is int && rawTotal >= 0 ? rawTotal : null;

      var newBooks = 0;
      for (final book in books) {
        if (book is! Map) continue;
        final bookId = _bookId(book['id']);
        if (bookId.isEmpty || seen.contains(bookId)) continue;
        final title = _text(book['title'], limit: 1000);
        final extension = _format(book['fileExtension']);
        if (title.isEmpty || extension.isEmpty) continue;

        seen.add(bookId);
        newBooks++;
        results.add({
          'title': title,
          'author': _authors(book['author']),
          'formats': extension,
          'detail_item': '$baseUrl/book/$bookId',
          'cover_url': '',
          'download_url': '',
          'store_name': name,
          'downloads': <String, String>{},
          // Preserve the origin so details can reject edited or injected
          // result URLs while still supporting custom mirrors and tests.
          '_libgen_origin': baseUrl,
        });
        if (results.length >= maxResults) break;
      }

      offset += books.length;
      if (newBooks == 0 ||
          books.isEmpty ||
          (total != null && offset >= total)) {
        break;
      }
    }
    return results;
  }

  @override
  Future<List<Map<String, Object?>>> search(
    String query, {
    int maxResults = 10,
    double timeout = libgenDefaultTimeout,
    String? baseUrl,
  }) async {
    final normalized = _text(query, limit: libgenMaxQueryLength + 1);
    final count = _boundedCount(maxResults, maximum: libgenMaxSearchResults);
    final boundedTimeout = _boundedTimeout(timeout);
    if (normalized.isEmpty ||
        normalized.length > libgenMaxQueryLength ||
        count <= 0 ||
        boundedTimeout <= 0) {
      return [];
    }

    final deadline = _now() + boundedTimeout;
    if (baseUrl != null && baseUrl.isNotEmpty) {
      final origin = _urlOrigin(baseUrl);
      if (origin == null) return [];
      try {
        return await _searchSpa(origin, normalized, count, deadline);
      } catch (error) {
        _logFailure(
          'Library Genesis search via ${_hostForLog(origin)} failed',
          error,
        );
        return [];
      }
    }

    for (final base in _orderedMirrors()) {
      final remaining = deadline - _now();
      if (remaining <= 0) break;
      final mirrorDeadline = math.min(
        deadline,
        _now() + libgenMaxMirrorSearchTime,
      );
      try {
        // Trying the actual search avoids a separate health-check request for
        // every mirror and also validates the endpoint we need.
        final results = await _searchSpa(
          base,
          normalized,
          count,
          mirrorDeadline,
        );
        _rememberMirror(base);
        return results;
      } catch (error) {
        _markMirrorFailed(base);
        _logFailure(
          'Library Genesis search via ${_hostForLog(base)} failed',
          error,
        );
      }
    }
    return [];
  }

  // -- Download resolution --------------------------------------------------

  @override
  Future<Map<String, Object?>?> fetchDownload(
    Map<String, Object?> result, {
    double timeout = libgenDefaultTimeout,
    int retries = 3,
  }) async {
    final detailItem = (result['detail_item'] ?? '').toString().trim();
    final safeDetail = _safeHttpUrl(detailItem);
    if (safeDetail == null) return null;
    final detailUri = Uri.parse(safeDetail);
    final match = RegExp(r'^/book/([0-9]+)/?$').firstMatch(detailUri.path);
    if (match == null || detailUri.query.isNotEmpty) return null;

    final bookId = match.group(1)!;
    final baseUrl = _urlOrigin(safeDetail)!;
    final expectedOrigin = _urlOrigin(result['_libgen_origin']);
    if (!_trustedOrigin(baseUrl, expectedOrigin)) return null;

    final boundedTimeout = _boundedTimeout(timeout);
    if (boundedTimeout <= 0) return null;
    final deadline = _now() + boundedTimeout;
    final boundedRetries = _retryCount(retries);

    final Map<String, Object?> payload;
    try {
      payload = await _loadJsonWithRetries(
        '$baseUrl/api/download/links-by-id?id=$bookId',
        deadline,
        boundedRetries,
      );
    } catch (error) {
      _logFailure(
        'Library Genesis link lookup via ${_hostForLog(baseUrl)} failed',
        error,
      );
      return null;
    }

    final resultData = payload['result'];
    if (resultData is! Map) return null;
    final links = resultData['links'];
    if (links is! List) return null;

    for (final landingValue in links) {
      final landingUrl = _safeHttpUrl(landingValue);
      if (landingUrl == null || landingUrl.length > 8192) continue;
      final landingOrigin = _urlOrigin(landingUrl)!;
      if (!_trustedOrigin(landingOrigin, baseUrl)) continue;
      final landingUri = Uri.parse(landingUrl);
      final tokenValues = _queryValues(landingUri, 'l');
      if (tokenValues.isEmpty) continue;
      final token = tokenValues.first;
      if (token.length > 8192) continue;

      final decryptUrl =
          '$landingOrigin/api/decrypt?l=${Uri.encodeQueryComponent(token)}';
      final Map<String, Object?> book;
      try {
        book = await _loadJsonWithRetries(
          decryptUrl,
          deadline,
          boundedRetries,
          data: Uint8List(0),
        );
      } catch (error) {
        _logFailure(
          'Library Genesis link decryption via ${_hostForLog(landingOrigin)} '
          'failed',
          error,
        );
        continue;
      }

      if (_bookId(book['id']) != bookId) continue;
      final downloadLink = _text(book['downloadLink'], limit: 8192);
      final downloadUrl = _safeHttpUrl(downloadLink, base: landingUrl);
      if (downloadUrl == null) continue;
      final downloadOrigin = _urlOrigin(downloadUrl)!;
      if (!_trustedOrigin(downloadOrigin, baseUrl)) continue;
      final downloadUri = Uri.parse(downloadUrl);
      final downloadIds = _queryValues(downloadUri, 'id');
      if (downloadIds.isNotEmpty &&
          (downloadIds.length != 1 || downloadIds.first != bookId)) {
        continue;
      }

      final imageLink = _text(book['imageLink'], limit: 8192);
      final coverUrl = imageLink.isEmpty
          ? null
          : _safeHttpUrl(imageLink, base: landingUrl);
      final updated = Map<String, Object?>.from(result);
      if (coverUrl != null && _trustedOrigin(_urlOrigin(coverUrl), baseUrl)) {
        updated['cover_url'] = coverUrl;
      }
      final formatName = _format(result['formats']).isEmpty
          ? 'EPUB'
          : _format(result['formats']);
      final downloads = <String, String>{};
      final existing = result['downloads'];
      if (existing is Map) {
        for (final entry in existing.entries) {
          final value = entry.value?.toString() ?? '';
          if (value.isNotEmpty) downloads[entry.key.toString()] = value;
        }
      }
      downloads[formatName] = downloadUrl;
      updated['formats'] = formatName;
      updated['download_url'] = downloadUrl;
      updated['downloads'] = downloads;
      return updated;
    }
    return null;
  }
}
