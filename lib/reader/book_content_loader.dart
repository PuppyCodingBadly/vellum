/// Prepares chapter files without running archive parsing on the UI isolate.
library;

import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;

import '../formats/epub.dart';
import '../formats/mobi.dart';

/// Maximum compressed ebook size accepted by the reader.
const int maxReaderBookBytes = 512 << 20;

/// Plain chapter metadata returned by the content preparation worker.
class PreparedChapter {
  const PreparedChapter({
    required this.key,
    required this.title,
    required this.path,
    required this.baseDirectory,
  });

  final String key;
  final String title;
  final String path;
  final String baseDirectory;
}

/// Prepared content paths and image resolution roots for one book.
class PreparedBookContent {
  const PreparedBookContent({
    required this.chapters,
    required this.rootDirectory,
  });

  final List<PreparedChapter> chapters;
  final String rootDirectory;
}

/// Parses and extracts [path] on a worker isolate, returning only strings and
/// lists so the result is safe to transfer back to the reader.
Future<PreparedBookContent> prepareBookContent({
  required String path,
  required String cacheDirectory,
  required String format,
}) async {
  final result = await Isolate.run(
    () => _prepareBookContent(path, cacheDirectory, format),
    debugName: 'vellum-$format-open',
  );
  final rawChapters = result['chapters'] as List<Object?>;
  return PreparedBookContent(
    chapters: [for (final raw in rawChapters) _preparedChapter(raw)],
    rootDirectory: result['rootDirectory'] as String,
  );
}

PreparedChapter _preparedChapter(Object? raw) {
  final item = raw as Map;
  return PreparedChapter(
    key: item['key'] as String,
    title: item['title'] as String,
    path: item['path'] as String,
    baseDirectory: item['baseDirectory'] as String,
  );
}

Map<String, Object?> _prepareBookContent(
  String path,
  String cacheDirectory,
  String format,
) {
  final source = File(path);
  if (source.lengthSync() > maxReaderBookBytes) {
    throw const FormatException('Book exceeds the 512 MiB reader limit');
  }

  if (format == 'epub') {
    final epub = EpubBook(path);
    final chapters = epub.chapters();
    if (chapters.isEmpty) throw const FormatException('No chapters');
    epub.extractTo(cacheDirectory);
    final preparedChapters = <Map<String, String>>[];
    for (var i = 0; i < chapters.length; i++) {
      var chapterPath = '';
      try {
        chapterPath = epub.chapterFile(cacheDirectory, i);
      } catch (_) {
        // Keep the spine item so the reader can report a per-chapter error
        // without making an otherwise valid book impossible to open.
      }
      preparedChapters.add(<String, String>{
        'key': chapters[i].$1,
        'title': chapters[i].$2,
        'path': chapterPath,
        'baseDirectory': chapterPath.isEmpty ? '' : p.dirname(chapterPath),
      });
    }
    return <String, Object?>{
      'chapters': preparedChapters,
      'rootDirectory': cacheDirectory,
    };
  }

  if (format == 'mobi') {
    final mobi = MobiBook(path);
    final sections = mobi.sections();
    if (sections.isEmpty) throw const FormatException('No sections');
    final imageDirectory = p.join(cacheDirectory, 'mobi');
    final sectionDirectory = Directory(p.join(imageDirectory, 'sections'))
      ..createSync(recursive: true);
    mobi.extractTo(imageDirectory);
    final chapters = <Map<String, String>>[];
    for (var i = 0; i < sections.length; i++) {
      final chapterPath = p.join(
        sectionDirectory.path,
        '${i.toString().padLeft(6, '0')}.html',
      );
      File(chapterPath).writeAsStringSync(mobi.sectionHtml(i));
      chapters.add(<String, String>{
        'key': '',
        'title': sections[i].$2,
        'path': chapterPath,
        'baseDirectory': imageDirectory,
      });
    }
    return <String, Object?>{
      'chapters': chapters,
      'rootDirectory': imageDirectory,
    };
  }

  throw FormatException('Unsupported reader format: $format');
}
