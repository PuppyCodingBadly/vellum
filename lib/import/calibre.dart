/// Read books from a calibre library folder (``metadata.db``).
///
/// Ports `vellum/core/calibre.py`. The calibre database is opened through a
/// writable snapshot in a temp dir; the source library is never modified.
library;

import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import '../core/db.dart';
import '../core/models.dart';
import '../core/safe_paths.dart';
import '../formats/text_extract.dart';

/// Formats the built-in reader can open, most preferred first.
const _preferredFormats = ['epub', 'pdf', 'mobi', 'azw3'];

/// Outcome of one calibre library import.
class CalibreImportResult {
  int added = 0;
  int skipped = 0;
  int failed = 0;
  String firstError = '';
}

/// Return true when [folder] contains a calibre ``metadata.db``.
bool isCalibreLibrary(String folder) =>
    File(p.join(folder, 'metadata.db')).existsSync();

/// Import every book from the calibre library in [folder].
///
/// Books already imported (matched by `Book.sourceId`) are skipped.
/// [progress], if given, is called as `progress(done, total)` every
/// [_progressEveryRows] rows and once at the end.
///
/// For file-backed libraries the snapshot copy, catalogue scan and database
/// writes all run on a worker isolate that opens its own connection, so a
/// large calibre import never blocks the UI isolate. In-memory libraries (test
/// fixtures) yield to the event loop between rows on the calling isolate.
Future<CalibreImportResult> importCalibreLibrary(
  Library library,
  String folder, {
  void Function(int done, int total)? progress,
}) {
  if (library.path == ':memory:') {
    return _importCalibreLibrary(library, folder, progress);
  }
  return _importCalibreLibraryOnWorker(
    library.path,
    folder,
    progress: progress,
  );
}

const _progressEveryRows = 25;

Future<CalibreImportResult> _importCalibreLibraryOnWorker(
  String libraryPath,
  String folder, {
  void Function(int done, int total)? progress,
}) async {
  final receive = ReceivePort();
  final result = Completer<CalibreImportResult>();
  receive.listen((message) {
    if (result.isCompleted || message is! List || message.isEmpty) return;
    switch (message[0]) {
      case 'progress':
        progress?.call(message[1] as int, message[2] as int);
      case 'done':
        result.complete(
          CalibreImportResult()
            ..added = message[1] as int
            ..skipped = message[2] as int
            ..failed = message[3] as int
            ..firstError = message[4] as String,
        );
        receive.close();
      case 'error':
        final stack = message[2];
        result.completeError(
          message[1]!,
          stack is StackTrace ? stack : StackTrace.current,
        );
        receive.close();
      default:
        result.completeError(StateError('Invalid calibre worker message'));
        receive.close();
    }
  });
  try {
    await Isolate.spawn<List<Object?>>(_importCalibreWorker, <Object?>[
      receive.sendPort,
      libraryPath,
      folder,
    ], debugName: 'vellum-calibre-import');
  } catch (_) {
    receive.close();
    rethrow;
  }
  return result.future;
}

/// Worker entry [Isolate.spawn] runs; messages arrive in send order so the
/// final result cannot overtake the last progress update.
@pragma('vm:entry-point')
Future<void> _importCalibreWorker(List<Object?> args) async {
  final replyPort = args[0] as SendPort;
  final libraryPath = args[1] as String;
  final folder = args[2] as String;
  Library? library;
  try {
    library = Library(libraryPath, ownsSchema: false);
    final imported = await _importCalibreLibrary(
      library,
      folder,
      (done, total) => replyPort.send(<Object?>['progress', done, total]),
      yieldBetweenRows: false,
    );
    replyPort.send(<Object?>[
      'done',
      imported.added,
      imported.skipped,
      imported.failed,
      imported.firstError,
    ]);
  } catch (error, stack) {
    replyPort.send(<Object?>['error', error, stack]);
  } finally {
    library?.close();
  }
}

Future<CalibreImportResult> _importCalibreLibrary(
  Library library,
  String folder,
  void Function(int, int)? progress, {
  bool yieldBetweenRows = true,
}) async {
  final root = Directory(folder).absolute.path;
  final dbPath = p.join(root, 'metadata.db');
  if (!File(dbPath).existsSync()) {
    throw ArgumentError('no metadata.db in $folder');
  }

  final db = _openDatabase(dbPath, _snapshotRoot(library));
  final paths = _LibraryPaths(root);
  try {
    final conn = db.db;
    if (!_hasTable(conn, 'books')) {
      throw ArgumentError('$dbPath is not a calibre metadata database');
    }
    final bookCols = _columns(conn, 'books');
    final schema = _CalibreSchema.inspect(conn);
    const wanted = [
      'id',
      'title',
      'sort',
      'isbn',
      'pubdate',
      'path',
      'uuid',
      'has_cover',
    ];
    final selected = wanted.where(bookCols.contains).toList();
    final total =
        conn.select('SELECT COUNT(*) FROM books').first.values.first as int;
    final rows = conn.select(
      'SELECT ${selected.join(', ')} FROM books ORDER BY id',
    );

    final result = CalibreImportResult();
    var done = 0;
    for (final row in rows) {
      done++;
      try {
        if (_importRow(conn, library, paths, row, bookCols, schema)) {
          result.added++;
        } else {
          result.skipped++;
        }
      } catch (e) {
        result.failed++;
        if (result.firstError.isEmpty) {
          result.firstError = '${e.runtimeType}: $e';
        }
      }
      if (progress != null &&
          (done % _progressEveryRows == 0 || done == total)) {
        progress(done, total);
      }
      if (yieldBetweenRows) await Future<void>.delayed(Duration.zero);
    }
    return result;
  } finally {
    db.close();
  }
}

// -- calibre database access -------------------------------------------------

class _OpenedDatabase {
  _OpenedDatabase(this.db, this.tempDir);

  final Database db;
  final Directory tempDir;

  void close() {
    try {
      db.dispose();
    } finally {
      try {
        tempDir.deleteSync(recursive: true);
      } on FileSystemException {
        // Best effort cleanup.
      }
    }
  }
}

/// Open a calibre database through a writable snapshot.
///
/// Copying `metadata.db` and its WAL sidecars into a private temporary
/// directory sidesteps locking, WAL, and read-only mounts; the calibre
/// library itself is never modified.
_OpenedDatabase _openDatabase(String dbPath, String? tempRoot) {
  Directory tempDir;
  try {
    tempDir = tempRoot != null
        ? Directory(tempRoot).createTempSync('vellum-calibre-')
        : Directory.systemTemp.createTempSync('vellum-calibre-');
  } on FileSystemException {
    tempDir = Directory.systemTemp.createTempSync('vellum-calibre-');
  }
  try {
    final dest = p.join(tempDir.path, 'metadata.db');
    _copy2(dbPath, dest);
    for (final suffix in ['-wal', '-shm']) {
      if (File('$dbPath$suffix').existsSync()) {
        _copy2('$dbPath$suffix', '$dest$suffix');
      }
    }
    final conn = sqlite3.open(dest);
    conn.execute('PRAGMA query_only = ON');
    return _OpenedDatabase(conn, tempDir);
  } catch (_) {
    try {
      tempDir.deleteSync(recursive: true);
    } on FileSystemException {
      // Best effort cleanup.
    }
    rethrow;
  }
}

/// Like shutil.copy2: copy bytes plus modification/access times.
void _copy2(String src, String dst) {
  File(src).copySync(dst);
  final stat = File(src).statSync();
  File(dst)
    ..setLastModifiedSync(stat.modified)
    ..setLastAccessedSync(stat.accessed);
}

/// Prefer a disk-backed temp dir over a RAM-backed /tmp.
String? _snapshotRoot(Library library) {
  try {
    final root = p.join(library.baseDir, 'tmp', 'calibre');
    Directory(root).createSync(recursive: true);
    return root;
  } on FileSystemException {
    return null;
  }
}

bool _hasTable(Database conn, String name) => conn.select(
  "SELECT 1 FROM sqlite_master WHERE type='table' AND name=?",
  [name],
).isNotEmpty;

Set<String> _columns(Database conn, String table) => {
  for (final row in conn.select('PRAGMA table_info($table)'))
    row.values[1].toString(),
};

/// Optional calibre metadata tables and columns present in this snapshot.
///
/// Probed once per import instead of running `sqlite_master`/`PRAGMA` queries
/// for every book's authors, tags, rating, and format fields.
final class _CalibreSchema {
  const _CalibreSchema({
    required this.hasAuthors,
    required this.hasAuthorsLink,
    required this.hasTags,
    required this.hasTagsLink,
    required this.hasPublishers,
    required this.hasPublishersLink,
    required this.hasLanguages,
    required this.hasLanguagesLink,
    required this.hasComments,
    required this.hasRatings,
    required this.hasRatingsLink,
    required this.hasIdentifiers,
    required this.dataColumns,
  });

  factory _CalibreSchema.inspect(Database conn) {
    final hasData = _hasTable(conn, 'data');
    return _CalibreSchema(
      hasAuthors: _hasTable(conn, 'authors'),
      hasAuthorsLink: _hasTable(conn, 'books_authors_link'),
      hasTags: _hasTable(conn, 'tags'),
      hasTagsLink: _hasTable(conn, 'books_tags_link'),
      hasPublishers: _hasTable(conn, 'publishers'),
      hasPublishersLink: _hasTable(conn, 'books_publishers_link'),
      hasLanguages: _hasTable(conn, 'languages'),
      hasLanguagesLink: _hasTable(conn, 'books_languages_link'),
      hasComments: _hasTable(conn, 'comments'),
      hasRatings: _hasTable(conn, 'ratings'),
      hasRatingsLink: _hasTable(conn, 'books_ratings_link'),
      hasIdentifiers: _hasTable(conn, 'identifiers'),
      dataColumns: hasData ? _columns(conn, 'data') : const <String>{},
    );
  }

  final bool hasAuthors;
  final bool hasAuthorsLink;
  final bool hasTags;
  final bool hasTagsLink;
  final bool hasPublishers;
  final bool hasPublishersLink;
  final bool hasLanguages;
  final bool hasLanguagesLink;
  final bool hasComments;
  final bool hasRatings;
  final bool hasRatingsLink;
  final bool hasIdentifiers;
  final Set<String> dataColumns;

  bool get hasDataFormats =>
      dataColumns.containsAll(const {'book', 'format', 'name'});
}

List<String> _values(Database conn, String sql, int bookId) => [
  for (final row in conn.select(sql, [bookId]))
    if (row.values.first != null) row.values.first.toString(),
];

/// Run an optional calibre metadata query, falling back to [fallback].
///
/// Calibre schema details vary between versions and some libraries have
/// malformed or missing link tables. A single optional field must never
/// abort the import of an otherwise readable book.
T _optional<T>(T fallback, T Function() fn) {
  try {
    return fn();
  } catch (_) {
    return fallback;
  }
}

List<String> _authorNames(Database conn, _CalibreSchema schema, int bookId) {
  if (!(schema.hasAuthors && schema.hasAuthorsLink)) {
    return [];
  }
  return _values(
    conn,
    'SELECT a.name FROM authors a'
    ' JOIN books_authors_link l ON l.author = a.id'
    ' WHERE l.book = ? ORDER BY l.id',
    bookId,
  );
}

List<String> _tagNames(Database conn, _CalibreSchema schema, int bookId) {
  if (!(schema.hasTags && schema.hasTagsLink)) {
    return [];
  }
  return _values(
    conn,
    'SELECT t.name FROM tags t'
    ' JOIN books_tags_link l ON l.tag = t.id'
    ' WHERE l.book = ? ORDER BY t.name',
    bookId,
  );
}

String _publisher(Database conn, _CalibreSchema schema, int bookId) {
  if (!(schema.hasPublishers && schema.hasPublishersLink)) {
    return '';
  }
  final names = _values(
    conn,
    'SELECT p.name FROM publishers p'
    ' JOIN books_publishers_link l ON l.publisher = p.id'
    ' WHERE l.book = ? ORDER BY l.id',
    bookId,
  );
  return names.isNotEmpty ? names.first : '';
}

String _language(Database conn, _CalibreSchema schema, int bookId) {
  if (!(schema.hasLanguages && schema.hasLanguagesLink)) {
    return '';
  }
  final codes = _values(
    conn,
    'SELECT l.lang_code FROM languages l'
    ' JOIN books_languages_link bll ON bll.lang_code = l.id'
    ' WHERE bll.book = ? ORDER BY bll.id',
    bookId,
  );
  return codes.isNotEmpty ? codes.first : '';
}

String _description(Database conn, _CalibreSchema schema, int bookId) {
  if (!schema.hasComments) return '';
  final rows = _values(
    conn,
    'SELECT text FROM comments WHERE book = ?',
    bookId,
  );
  return rows.isNotEmpty ? htmlToText(rows.first) : '';
}

double _rating(Database conn, _CalibreSchema schema, int bookId) {
  if (!(schema.hasRatings && schema.hasRatingsLink)) {
    return 0.0;
  }
  final rows = _values(
    conn,
    'SELECT r.rating FROM ratings r'
    ' JOIN books_ratings_link l ON l.rating = r.id'
    ' WHERE l.book = ?',
    bookId,
  );
  if (rows.isEmpty) return 0.0;
  final value = double.tryParse(rows.first);
  if (value == null) return 0.0;
  return (value / 2.0).clamp(0.0, 5.0);
}

String _isbn(
  Database conn,
  _CalibreSchema schema,
  Row row,
  Set<String> bookCols,
) {
  if (schema.hasIdentifiers) {
    final rows = _values(
      conn,
      "SELECT value FROM identifiers"
      " WHERE book = ? AND lower(type) = 'isbn' ORDER BY id",
      row['id'] as int,
    );
    if (rows.isNotEmpty) return rows.first.trim();
  }
  if (!bookCols.contains('isbn')) return '';
  return (row['isbn']?.toString() ?? '').trim();
}

/// Map lowercase format name to an existing file inside the library.
Map<String, String> _formatFiles(
  Database conn,
  _CalibreSchema schema,
  _LibraryPaths paths,
  int bookId,
  String bookPath,
) {
  if (!schema.hasDataFormats) return {};
  final bookDir = paths.path([bookPath]);
  if (bookDir.isEmpty || !Directory(bookDir).existsSync()) return {};
  final List<FileSystemEntity> entries;
  try {
    // followLinks: false keeps a symlinked directory from being walked. Every
    // listed name is still resolved by paths.file, which rejects links that
    // lead outside the library and entries that are not regular files.
    entries = Directory(bookDir).listSync(followLinks: false);
  } on FileSystemException {
    return {};
  }
  final byLower = {
    for (final e in entries)
      p.basename(e.path).toLowerCase(): p.basename(e.path),
  };

  final found = <String, String>{};
  for (final row in conn.select(
    'SELECT format, name FROM data WHERE book = ?',
    [bookId],
  )) {
    final fmt = (row['format']?.toString() ?? '').trim().toLowerCase();
    final base = p.basename((row['name']?.toString() ?? '').trim());
    if (fmt.isEmpty || base.isEmpty) continue;
    final filename = byLower['$base.$fmt'.toLowerCase()];
    if (filename == null) continue;
    final file = paths.file([bookPath, filename]);
    if (file.isNotEmpty) found[fmt] = file;
  }
  return found;
}

String _coverFile(_LibraryPaths paths, String bookPath, Object? hasCover) {
  if (hasCover == null || hasCover == 0 || hasCover == false) return '';
  for (final name in ['cover.jpg', 'cover.jpeg', 'cover.png']) {
    final cover = paths.file([bookPath, name]);
    if (cover.isNotEmpty) return cover;
  }
  return '';
}

/// Reads paths from one calibre library without letting a path leave it.
///
/// Calibre stores book paths in `metadata.db`, so they are untrusted input.
/// A lexical prefix check is not enough: the library may hold a symbolic link
/// (a book directory or a format file) that points outside it. [ContainedRoot]
/// resolves both the library and the candidate, so such a link is rejected;
/// a target that does not exist yet is checked through its deepest existing
/// ancestor. Accepted paths keep their lexical spelling, so a library reached
/// through a symlinked folder keeps the names calibre recorded.
final class _LibraryPaths {
  _LibraryPaths(this.root) : _contained = ContainedRoot.resolve(root);

  /// Lexical absolute form of the library root.
  final String root;

  final ContainedRoot? _contained;

  /// Lexical absolute path named by [parts], or '' when its real path leaves
  /// the library.
  String path(List<String> parts) => _accepted(parts, false) ?? '';

  /// Like [path], but the target must also be an existing regular file.
  String file(List<String> parts) => _accepted(parts, true) ?? '';

  String? _accepted(List<String> parts, bool regularFile) {
    final contained = _contained;
    if (contained == null) return null;
    final lexical = p.normalize(p.absolute(p.joinAll([root, ...parts])));
    final real = regularFile
        ? contained.file(lexical)
        : contained.path(lexical);
    return real == null ? null : lexical;
  }
}

String _pubdate(Object? value) {
  final text = (value?.toString() ?? '').trim();
  final match = RegExp(r'^(\d{4})').firstMatch(text);
  return match != null ? match.group(1)! : text;
}

/// Import one calibre row; return false if it is already present.
bool _importRow(
  Database conn,
  Library library,
  _LibraryPaths paths,
  Row row,
  Set<String> bookCols,
  _CalibreSchema schema,
) {
  final bookId = row['id'] as int;
  final uuid = bookCols.contains('uuid')
      ? (row['uuid']?.toString() ?? '').trim()
      : '';
  final sourceId = uuid.isNotEmpty
      ? 'calibre:$uuid'
      : 'calibre:${paths.root}:$bookId';
  if (library.findBySourceId(sourceId) != null) return false;

  final bookPath = row['path']?.toString() ?? '';
  final files = _optional(
    <String, String>{},
    () => _formatFiles(conn, schema, paths, bookId, bookPath),
  );
  var preferred = '';
  for (final fmt in _preferredFormats) {
    if (files.containsKey(fmt)) {
      preferred = files[fmt]!;
      break;
    }
  }
  if (preferred.isEmpty && files.isNotEmpty) preferred = files.values.first;
  final hasCover = bookCols.contains('has_cover') ? row['has_cover'] : null;

  final title = (row['title']?.toString() ?? '').trim();
  final book = Book(
    title: title.isEmpty ? 'Untitled' : title,
    sort: bookCols.contains('sort')
        ? (row['sort']?.toString() ?? '').trim()
        : '',
    authors: _optional(<String>[], () => _authorNames(conn, schema, bookId)),
    isbn: _optional('', () => _isbn(conn, schema, row, bookCols)),
    publisher: _optional('', () => _publisher(conn, schema, bookId)),
    pubdate: _pubdate(bookCols.contains('pubdate') ? row['pubdate'] : null),
    language: _optional('', () => _language(conn, schema, bookId)),
    description: _optional('', () => _description(conn, schema, bookId)),
    tags: _optional(<String>[], () => _tagNames(conn, schema, bookId)),
    formats: files.keys.toList()..sort(),
    coverPath: _coverFile(paths, bookPath, hasCover),
    path: preferred,
    rating: _optional(0.0, () => _rating(conn, schema, bookId)),
    sourceId: sourceId,
  );
  library.addBook(book);
  return true;
}
