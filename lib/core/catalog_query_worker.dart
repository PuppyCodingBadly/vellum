/// Persistent SQLite reader for catalogue and full-text view queries.
library;

import 'dart:async';
import 'dart:isolate';

import 'db.dart';
import 'models.dart';
import 'sorting.dart';

/// Result of one catalogue view query.
class CatalogQueryResult {
  const CatalogQueryResult({
    required this.books,
    required this.contentBooks,
    required this.contentRows,
  });

  final List<Book> books;
  final List<Book> contentBooks;
  final List<Map<String, Object?>> contentRows;
}

/// Keeps synchronous SQLite view queries on one background isolate.
///
/// The isolate starts lazily and asynchronously: callers run [warmUp], and
/// only send queries once [isReady] is true. Until then they use their
/// synchronous path instead of waiting, so startup and tests never block on a
/// worker that is still spawning.
class CatalogQueryWorker {
  CatalogQueryWorker(this.path);

  static const Duration _startupTimeout = Duration(seconds: 10);
  static const Duration _queryTimeout = Duration(seconds: 30);

  final String path;
  final Map<int, Completer<Object?>> _pending = <int, Completer<Object?>>{};
  int _nextId = 0;
  bool _closed = false;
  Isolate? _isolate;
  ReceivePort? _receive;
  SendPort? _sendPort;
  Future<void>? _starting;

  /// True once the isolate has opened its connection and can take queries.
  bool get isReady => _sendPort != null && !_closed;

  /// Starts the worker isolate; idempotent. The returned future completes when
  /// the worker is ready and fails if it could not start.
  Future<void> warmUp() {
    if (_closed) {
      return Future<void>.error(
        const CatalogQueryException('Catalogue reader is closed'),
      );
    }
    return _starting ??= _start();
  }

  /// Searches and sorts on the warm worker, returning only matching catalogue
  /// books and the distinct books needed by full-text hits.
  ///
  /// Fails fast when the worker is not ready; check [isReady] first.
  Future<CatalogQueryResult> query({
    required String text,
    required bool includeHidden,
    required String sortKey,
  }) async {
    final port = _sendPort;
    if (_closed || port == null) {
      throw const CatalogQueryException('Catalogue reader is not ready');
    }
    final id = _nextId++;
    final completer = Completer<Object?>();
    _pending[id] = completer;
    port.send(<Object?>[id, text, includeHidden, sortKey]);
    try {
      final response = await completer.future.timeout(_queryTimeout);
      if (response is! Map) {
        throw const CatalogQueryException('Invalid catalogue response');
      }
      return CatalogQueryResult(
        books: [
          for (final raw in response['books'] as List)
            Book.fromMessage(raw as Map),
        ],
        contentBooks: [
          for (final raw in response['contentBooks'] as List)
            Book.fromMessage(raw as Map),
        ],
        contentRows: [
          for (final raw in response['contentRows'] as List)
            Map<String, Object?>.from(raw as Map),
        ],
      );
    } on TimeoutException {
      throw const CatalogQueryException('Catalogue query timed out');
    } finally {
      _pending.remove(id);
    }
  }

  Future<void> _start() async {
    final ready = Completer<SendPort>();
    final receive = ReceivePort();
    _receive = receive;
    receive.listen((message) {
      if (message is SendPort) {
        _sendPort = message;
        if (!ready.isCompleted) ready.complete(message);
        return;
      }
      if (message is! List || message.length != 3 || message[0] is! int) {
        return;
      }
      final completer = _pending.remove(message[0] as int);
      if (completer == null || completer.isCompleted) return;
      final error = message[2];
      if (error is String) {
        completer.completeError(CatalogQueryException(error));
      } else {
        completer.complete(message[1]);
      }
    });
    try {
      final isolate = await Isolate.spawn(_entry, <Object>[
        receive.sendPort,
        path,
      ], errorsAreFatal: false);
      _isolate = isolate;
      if (_closed) {
        // Disposed while the isolate was spawning.
        throw const CatalogQueryException('Catalogue reader is closed');
      }
      await ready.future.timeout(_startupTimeout);
    } catch (_) {
      receive.close();
      _receive = null;
      _sendPort = null;
      _isolate?.kill(priority: Isolate.immediate);
      _isolate = null;
      rethrow;
    }
    if (_closed) {
      // Disposed after the worker answered but before it could be used.
      _isolate?.kill(priority: Isolate.immediate);
      _isolate = null;
      _sendPort = null;
      throw const CatalogQueryException('Catalogue reader is closed');
    }
  }

  /// Closes the worker's SQLite connection and its receive port.
  void dispose() {
    if (_closed) return;
    _closed = true;
    final port = _sendPort;
    if (port != null) {
      port.send(const <Object>['close']);
    } else {
      _isolate?.kill(priority: Isolate.immediate);
    }
    _receive?.close();
    _receive = null;
    _sendPort = null;
    for (final completer in _pending.values) {
      if (!completer.isCompleted) {
        completer.completeError(
          const CatalogQueryException('Catalogue reader is closed'),
        );
      }
    }
    _pending.clear();
  }

  @pragma('vm:entry-point')
  static void _entry(List<Object> args) {
    final replyPort = args[0] as SendPort;
    final path = args[1] as String;
    final receive = ReceivePort();
    Library? library;
    String? openError;
    try {
      library = Library(path, ownsSchema: false);
    } catch (error) {
      openError = error.toString();
    }
    replyPort.send(receive.sendPort);
    receive.listen((message) {
      if (message is List && message.length == 1 && message[0] == 'close') {
        library?.close();
        library = null;
        receive.close();
        return;
      }
      if (message is! List || message.length != 4 || message[0] is! int) {
        return;
      }
      final id = message[0] as int;
      try {
        final db = library;
        if (db == null) throw StateError(openError ?? 'Library is closed');
        final query = message[1] as String;
        final includeHidden = message[2] as bool;
        final sortKey = message[3] as String;
        final result = _queryLibrary(
          db,
          query,
          includeHidden: includeHidden,
          sortKey: sortKey,
        );
        replyPort.send(<Object?>[id, result, null]);
      } catch (error) {
        replyPort.send(<Object?>[id, null, error.toString()]);
      }
    });
  }

  static Map<String, Object?> _queryLibrary(
    Library library,
    String query, {
    required bool includeHidden,
    required String sortKey,
  }) {
    final trimmed = query.trim();
    final found = trimmed.isEmpty
        ? library.allBooks(includeHidden: includeHidden)
        : library.search(trimmed, includeHidden: includeHidden);
    final books = sortBooks(found, key: sortKey);
    final rows = trimmed.isEmpty
        ? const <Map<String, Object?>>[]
        : library.searchBookContent(trimmed);
    final displayById = <int, Book>{
      for (final book in books)
        if (book.id != null) book.id!: book,
    };
    final contentIds = <int>{};
    for (final row in rows) {
      final id = row['book_id'];
      if (id is num) contentIds.add(id.toInt());
    }
    final missingContentBooks = library.booksByIds(
      contentIds.where((id) => !displayById.containsKey(id)),
      includeHidden: includeHidden,
    );
    final visibleById = <int, Book>{
      ...displayById,
      for (final book in missingContentBooks)
        if (book.id != null) book.id!: book,
    };
    final contentRows = <Map<String, Object?>>[];
    for (final row in rows) {
      final id = row['book_id'];
      if (id is! num || !visibleById.containsKey(id.toInt())) continue;
      contentRows.add(<String, Object?>{
        'book_id': id.toInt(),
        'chapter': row['chapter'],
        'title': row['title'],
        'snippet': row['snippet'],
      });
    }
    return <String, Object?>{
      'books': [for (final book in books) book.toMessage()],
      'contentBooks': [
        for (final book in missingContentBooks) book.toMessage(),
      ],
      'contentRows': contentRows,
    };
  }
}

/// Query worker failures are recoverable; [AppState] can fall back to the
/// synchronous library connection if a background connection cannot open.
class CatalogQueryException implements Exception {
  const CatalogQueryException(this.message);

  final String message;

  @override
  String toString() => message;
}
