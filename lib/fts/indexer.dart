import 'dart:io';
import 'dart:isolate';

import '../core/db.dart';
import '../core/models.dart';
import '../formats/epub.dart';
import '../formats/mobi.dart';
import '../formats/text_extract.dart';

/// One book's extraction job.
///
/// Plain data only, so it and its result can cross the worker-isolate
/// boundary; the [Book] itself carries a live [Library] reference and must
/// stay on the main isolate.
typedef _ExtractJob = ({int bookId, String path, List<String> formats});

const int _batchSize = 8;

/// Builds the plain-data extraction job for [book].
_ExtractJob _jobFor(Book book) => (
  bookId: book.id ?? 0,
  path: book.path,
  formats: [for (final format in book.formats) format.toLowerCase()],
);

/// Extracts rows for [jobs] on a worker isolate so parsing never blocks the
/// UI, returning one entry per job in the same order (null = parse failure).
///
/// Only used by the in-memory fallback; file-backed libraries run the whole
/// indexing pass on one dedicated isolate via [_indexAllOnWorker].
Future<List<List<Map<String, Object>>?>> _extractRows(List<_ExtractJob> jobs) =>
    Isolate.run(() => _extractRowsHere(jobs));

/// Extracts [jobs] on the calling isolate; the worker path calls this after
/// moving the whole indexing pass off the UI isolate.
List<List<Map<String, Object>>?> _extractRowsHere(List<_ExtractJob> jobs) => [
  for (final job in jobs) _extractBookRows(job),
];

/// Reads one book's chapter text. Runs on the worker isolate.
List<Map<String, Object>>? _extractBookRows(_ExtractJob job) {
  final rows = <Map<String, Object>>[];
  try {
    if (job.formats.contains('epub')) {
      final epub = EpubBook(job.path);
      final chapters = epub.chapters();
      for (var i = 0; i < chapters.length; i++) {
        rows.add({
          'chapter': i,
          'title': chapters[i].$2,
          'content': htmlToText(epub.chapterSource(i)),
        });
      }
    } else if (job.formats.contains('mobi')) {
      final mobi = MobiBook(job.path);
      final sections = mobi.sections();
      for (var i = 0; i < sections.length; i++) {
        rows.add({
          'chapter': i,
          'title': sections[i].$2,
          'content': htmlToText(mobi.sectionSource(i)),
        });
      }
    }
  } catch (e) {
    stderr.writeln('FtsIndexer: failed to index book ${job.bookId}: $e');
    return null;
  }
  return rows;
}

/// Writes [rows] for [job] when extraction succeeded; false on parse failure.
bool _writeExtractedBook(
  Library library,
  _ExtractJob job,
  List<Map<String, Object>>? rows,
) {
  if (rows == null) return false;
  library.replaceBookFts(job.bookId, rows, source: FtsSource.of(job.path));
  return true;
}

/// Runs a whole [FtsIndexer.indexAll] pass on a worker isolate with its own
/// connection, so skip checks and SQLite commits never block the UI.
Future<int> _indexAllOnWorker(String libraryPath, bool force) =>
    Isolate.run(() async {
      final library = Library(libraryPath, ownsSchema: false);
      try {
        return await _indexAllInLibrary(
          library,
          force: force,
          extract: (jobs) async => _extractRowsHere(jobs),
        );
      } finally {
        library.close();
      }
    }, debugName: 'vellum-fts-index');

/// Builds and commits batches of extracted rows against [library].
///
/// [extract] runs parsing either in this worker isolate or on one-shot
/// extractor isolates for an in-memory library.
Future<int> _indexAllInLibrary(
  Library library, {
  required bool force,
  required Future<List<List<Map<String, Object>>?>> Function(List<_ExtractJob>)
  extract,
}) async {
  var indexed = 0;
  final pending = <({_ExtractJob job, FtsSource? source})>[];

  Future<void> flush() async {
    if (pending.isEmpty) return;
    final extracted = await extract([for (final entry in pending) entry.job]);
    final entries = <int, FtsIndexEntry>{};
    for (var i = 0; i < pending.length; i++) {
      final rows = extracted[i];
      if (rows == null) continue; // parse failure: keep previous rows
      entries[pending[i].job.bookId] = FtsIndexEntry(
        rows: rows,
        source: pending[i].source,
      );
    }
    if (entries.isNotEmpty) library.replaceBookFtsMany(entries);
    indexed += entries.length;
    pending.clear();
    // Let queued work and timers run between batches.
    await Future<void>.delayed(Duration.zero);
  }

  for (final book in library.allBooks(includeHidden: true)) {
    final id = book.id;
    if (id == null) continue;
    final source = FtsSource.of(book.path);
    if (!force && source != null) {
      final indexedFrom = library.ftsSourceFor(id);
      if (indexedFrom != null && indexedFrom.matches(source)) continue;
    }
    pending.add((job: _jobFor(book), source: source));
    if (pending.length >= _batchSize) await flush();
  }
  await flush();
  return indexed;
}

/// Full-text indexer for book content.
///
/// Extracts chapter text from EPUB and MOBI books (PDFs are image-rendered
/// and skipped) and stores rows via [Library.replaceBookFts]. The indexed
/// file signature is stored in the `fts_index_state` table beside those rows,
/// so a deleted book cannot leave behind a skip mark that would hide a later
/// re-import from search.
///
/// For file-backed libraries the whole indexing pass runs on a worker isolate
/// with its own SQLite connection, so neither archive parsing nor batch
/// commits touch the UI isolate. In-memory libraries extract on one-shot
/// isolates and write on the caller because SQLite memory databases cannot be
/// shared across isolates.
class FtsIndexer {
  FtsIndexer(this._library);

  final Library _library;

  /// Indexes a single book, replacing any previous FTS rows for it.
  ///
  /// Parse failures are logged and the book is skipped. Returns true when
  /// the book was (re-)indexed, false when it was skipped.
  Future<bool> indexBook(int bookId) async {
    final book = _library.getBook(bookId);
    if (book == null) return false;
    final job = _jobFor(book);
    if (_library.path == ':memory:') {
      final rows = (await _extractRows([job])).single;
      return _writeExtractedBook(_library, job, rows);
    }
    final path = _library.path;
    return Isolate.run(() {
      final library = Library(path, ownsSchema: false);
      try {
        return _writeExtractedBook(library, job, _extractBookRows(job));
      } finally {
        library.close();
      }
    }, debugName: 'vellum-fts-book');
  }

  /// Indexes every book in the library. Books whose source file is unchanged
  /// since the last index are skipped unless [force] is true. Returns the
  /// number of books (re-)indexed.
  Future<int> indexAll({bool force = false}) {
    if (_library.path == ':memory:') {
      return _indexAllInLibrary(_library, force: force, extract: _extractRows);
    }
    return _indexAllOnWorker(_library.path, force);
  }

  /// Removes a book's FTS rows and indexed-state entry.
  void removeBook(int bookId) {
    _library.replaceBookFts(bookId, const []);
  }

  /// Searches indexed book content; delegates to [Library.searchBookContent].
  List<Map<String, Object?>> search(String query) =>
      _library.searchBookContent(query);
}
