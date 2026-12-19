/// Import ebook files into a Library.
///
/// Ports `vellum/core/importer.py` (function `_read_epub`, `_find_cover`,
/// `import_path`). For file-backed libraries the whole import — directory
/// scan, symlink resolution, archive parsing and database writes — runs on a
/// worker isolate with its own connection, so importing a large folder never
/// blocks the UI isolate. In-memory libraries (test fixtures) import on the
/// caller, parsing each epub on a one-shot isolate.
///
/// A file's canonical path is its source id, so importing the same file twice
/// (directly or through a directory scan) updates nothing and adds one row.
library;

import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:path/path.dart' as p;
import 'package:xml/xml.dart';

import '../core/db.dart';
import '../core/models.dart';
import '../formats/epub.dart';

/// File extensions (lowercase, with dot) that [importPath] accepts.
const supportedExtensions = {'.epub', '.mobi', '.pdf'};
const int _maxImportBytes = 512 << 20;

const _dcNamespace = 'http://purl.org/dc/elements/1.1/';

/// A book was skipped because processing it would exceed the memory budget.
class BookTooLargeException implements Exception {
  const BookTooLargeException(this.path);

  final String path;

  @override
  String toString() => 'Book exceeds the 512 MiB import limit: $path';
}

/// Parses one epub on the calling isolate; plain-data result, so it can run
/// either on the import worker or inside a one-shot isolate for the
/// in-memory fallback.
typedef _ReadEpub =
    Future<(_EpubMeta, (String, List<int>)?)> Function(String path);

/// Import a file or directory (recursively) into the library.
///
/// Returns the ids of the newly added books; files whose source id is already
/// in the library are skipped.
Future<List<int>> importPath(Library library, String path) {
  if (library.path == ':memory:') {
    return _importPath(library, path, readEpub: _readEpub);
  }
  final libraryPath = library.path;
  return Isolate.run(() async {
    final worker = Library(libraryPath, ownsSchema: false);
    try {
      return await _importPath(
        worker,
        path,
        readEpub: (epubPath) async => _readEpubOnWorker(epubPath),
      );
    } finally {
      worker.close();
    }
  }, debugName: 'vellum-import');
}

Future<List<int>> _importPath(
  Library library,
  String path, {
  required _ReadEpub readEpub,
}) async {
  final type = await FileSystemEntity.type(path);
  final ext = p.extension(path).toLowerCase();
  final List<File> files;
  if (type == FileSystemEntityType.directory) {
    files = <File>[];
    await for (final entity in Directory(path).list(recursive: true)) {
      if (entity is File &&
          supportedExtensions.contains(
            p.extension(entity.path).toLowerCase(),
          )) {
        files.add(entity);
      }
    }
    files.sort((a, b) => a.path.compareTo(b.path));
  } else if (type == FileSystemEntityType.file &&
      supportedExtensions.contains(ext)) {
    files = [File(path)];
  } else {
    return [];
  }

  final ids = <int>[];
  BookTooLargeException? tooLarge;
  for (final file in files) {
    try {
      final id = await _importFile(library, file, readEpub: readEpub);
      if (id != null) ids.add(id);
    } on BookTooLargeException catch (error) {
      tooLarge ??= error;
    } catch (_) {
      // A single unreadable file must not abort the import.
      continue;
    }
  }
  if (ids.isEmpty && tooLarge != null) throw tooLarge;
  return ids;
}

/// Import [file]; null when its source id is already in [library].
Future<int?> _importFile(
  Library library,
  File file, {
  required _ReadEpub readEpub,
}) async {
  final sourceId = 'file:${_realPath(file.path)}';
  if (library.findBySourceId(sourceId) != null) return null;
  if (await file.length() > _maxImportBytes) {
    throw BookTooLargeException(file.path);
  }

  final ext = p.extension(file.path).toLowerCase();
  final stem = p.basenameWithoutExtension(file.path);
  var title = stem;
  var authors = const <String>[];
  var isbn = '';
  var language = '';
  var publisher = '';
  var pubdate = '';
  var description = '';
  (String, List<int>)? cover;
  if (ext == '.epub') {
    try {
      final (meta, foundCover) = await readEpub(file.path);
      if (meta.title.isNotEmpty) title = meta.title;
      authors = meta.authors;
      isbn = meta.isbn;
      language = meta.language;
      publisher = meta.publisher;
      pubdate = meta.pubdate;
      description = meta.description;
      cover = foundCover;
    } catch (_) {
      // Malformed epub: keep the filename title and no cover.
    }
  }

  final book = Book(
    title: title,
    authors: authors,
    isbn: isbn,
    language: language,
    publisher: publisher,
    pubdate: pubdate,
    description: description,
    formats: [ext.substring(1)],
    path: file.path,
    sourceId: sourceId,
  );
  final bookId = library.addBook(book);
  if (cover != null) {
    try {
      book.coverPath = await _storeCover(library, bookId, cover);
      library.updateBook(book);
    } catch (_) {
      // A failed cover write keeps the book without a cover.
    }
  }
  return bookId;
}

/// Canonical absolute path of [path], so the same file reached through a link
/// keeps one source id.
String _realPath(String path) {
  try {
    return File(path).resolveSymbolicLinksSync();
  } on FileSystemException {
    return p.normalize(p.absolute(path));
  }
}

Future<String> _storeCover(
  Library library,
  int bookId,
  (String, List<int>) cover,
) async {
  final (ext, data) = cover;
  final coversDir = Directory(p.join(library.baseDir, 'covers'));
  await coversDir.create(recursive: true);
  final dest = p.join(coversDir.path, '$bookId.$ext');
  await File(dest).writeAsBytes(data);
  return dest;
}

String _stripIsbnPrefix(String text) {
  final lowered = text.toLowerCase();
  for (final prefix in ['urn:isbn:', 'isbn:']) {
    if (lowered.startsWith(prefix)) {
      return text.substring(prefix.length).trim();
    }
  }
  return text.trim();
}

class _EpubMeta {
  String title = '';
  final authors = <String>[];
  String isbn = '';
  String language = '';
  String publisher = '';
  String pubdate = '';
  String description = '';
}

/// Parse an epub, returning (metadata, (cover_ext, cover_bytes)?).
///
/// One-shot isolate used only by the in-memory fallback; the file-backed
/// worker imports call [_readEpubOnWorker] directly on their own isolate.
Future<(_EpubMeta, (String, List<int>)?)> _readEpub(String path) async {
  final result = await Isolate.run(() {
    final (meta, cover) = _readEpubOnWorker(path);
    final transferableCover = cover == null
        ? null
        : TransferableTypedData.fromList([
            cover.$2 is Uint8List
                ? cover.$2 as Uint8List
                : Uint8List.fromList(cover.$2),
          ]);
    return <String, Object?>{
      'title': meta.title,
      'authors': meta.authors,
      'isbn': meta.isbn,
      'language': meta.language,
      'publisher': meta.publisher,
      'pubdate': meta.pubdate,
      'description': meta.description,
      'coverExtension': cover?.$1,
      'coverBytes': transferableCover,
    };
  }, debugName: 'vellum-epub-import');

  final meta = _EpubMeta()
    ..title = result['title'] as String
    ..authors.addAll((result['authors'] as List).cast<String>())
    ..isbn = result['isbn'] as String
    ..language = result['language'] as String
    ..publisher = result['publisher'] as String
    ..pubdate = result['pubdate'] as String
    ..description = result['description'] as String;
  final extension = result['coverExtension'];
  final bytes = result['coverBytes'];
  final cover = extension is String && bytes is TransferableTypedData
      ? (extension, bytes.materialize().asUint8List())
      : null;
  return (meta, cover);
}

(_EpubMeta, (String, List<int>)?) _readEpubOnWorker(String path) {
  final file = File(path);
  if (file.lengthSync() > 512 << 20) {
    throw const FormatException('Book exceeds the 512 MiB import limit');
  }
  final access = ArchiveAccess(
    ZipDecoder().decodeBytes(file.readAsBytesSync()),
  );

  // Locate the OPF via META-INF/container.xml.
  String? opfPath;
  final containerData = access.text('META-INF/container.xml');
  if (containerData != null) {
    XmlDocument? container;
    try {
      container = XmlDocument.parse(containerData);
    } on XmlException {
      container = null;
    }
    for (final rootfile
        in container?.findAllElements('rootfile') ?? const <XmlElement>[]) {
      final entry = access.entry('', rootfile.getAttribute('full-path') ?? '');
      if (entry != null) {
        opfPath = entry.name;
        break;
      }
    }
  }
  if (opfPath == null) {
    // Fallback: first .opf in the archive, sorted case-insensitively.
    final opfs =
        access.files
            .map((entry) => entry.name)
            .where((name) => name.toLowerCase().endsWith('.opf'))
            .toList()
          ..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
    if (opfs.isNotEmpty) opfPath = opfs.first;
  }
  if (opfPath == null) throw StateError('no OPF found');

  final opfData = access.text(opfPath);
  if (opfData == null) throw StateError('no readable OPF found');
  final opf = XmlDocument.parse(opfData);
  var opfDir = p.posix.dirname(opfPath);
  if (opfDir == '.') opfDir = '';

  final meta = _EpubMeta();
  var titleSet = false;
  var isbnSet = false;
  var languageSet = false;
  var publisherSet = false;
  var pubdateSet = false;
  var descriptionSet = false;
  for (final el in opf.descendantElements) {
    if (el.name.namespaceUri != _dcNamespace) continue;
    final text = el.innerText.trim();
    switch (el.name.local) {
      case 'title':
        if (text.isNotEmpty && !titleSet) {
          meta.title = text;
          titleSet = true;
        }
      case 'creator':
        if (text.isNotEmpty) meta.authors.add(text);
      case 'identifier':
        if (text.isNotEmpty) {
          final isIsbn =
              text.toLowerCase().contains('isbn') ||
              el.attributes.any((a) => a.value.trim().toLowerCase() == 'isbn');
          if (isIsbn && !isbnSet) {
            meta.isbn = _stripIsbnPrefix(text);
            isbnSet = true;
          }
        }
      case 'language':
        if (text.isNotEmpty && !languageSet) {
          meta.language = text;
          languageSet = true;
        }
      case 'publisher':
        if (text.isNotEmpty && !publisherSet) {
          meta.publisher = text;
          publisherSet = true;
        }
      case 'date':
        if (text.isNotEmpty && !pubdateSet) {
          meta.pubdate = text;
          pubdateSet = true;
        }
      case 'description':
        if (text.isNotEmpty && !descriptionSet) {
          meta.description = text;
          descriptionSet = true;
        }
    }
  }

  final cover = _findCover(access, opf, opfDir);
  return (meta, cover);
}

(String, List<int>)? _findCover(
  ArchiveAccess access,
  XmlDocument opf,
  String opfDir,
) {
  String? href;
  String? metaCoverId;
  // id -> (href, media-type, properties)
  final items = <String, (String, String, String)>{};
  for (final el in opf.descendantElements) {
    switch (el.name.local) {
      case 'item':
        items[el.getAttribute('id') ?? ''] = (
          el.getAttribute('href') ?? '',
          el.getAttribute('media-type') ?? '',
          el.getAttribute('properties') ?? '',
        );
      case 'meta':
        if (el.getAttribute('name') == 'cover') {
          metaCoverId = el.getAttribute('content');
        }
    }
  }

  // 1. EPUB3: manifest item with properties="cover-image".
  for (final (h, _, props) in items.values) {
    if (props.split(RegExp(r'\s+')).contains('cover-image') && h.isNotEmpty) {
      href = h;
      break;
    }
  }
  // 2. EPUB2: <meta name="cover" content="item-id">.
  if (href == null && metaCoverId != null && items.containsKey(metaCoverId)) {
    href = items[metaCoverId]!.$1;
  }
  // 3. Any manifest image whose id or href mentions "cover".
  if (href == null) {
    for (final entry in items.entries) {
      final (h, mediaType, _) = entry.value;
      if (mediaType.startsWith('image/') &&
          (entry.key.toLowerCase().contains('cover') ||
              h.toLowerCase().contains('cover'))) {
        href = h;
        break;
      }
    }
  }
  if (href == null || href.isEmpty) return null;

  // A hostile or malformed href must not abort the whole import: it simply
  // has no cover. [ArchiveAccess.entry] rejects `..`, absolutes and `%zz`.
  final entry = access.entry(opfDir, href);
  final data = entry == null ? null : access.bytes(entry.name);
  if (data == null) return null;
  final rel = ocfRelativePath(href) ?? href;
  var ext = p.posix.extension(rel);
  ext = (ext.startsWith('.') ? ext.substring(1) : ext).toLowerCase();
  if (ext.isEmpty) ext = 'jpg';
  return (ext, data);
}
