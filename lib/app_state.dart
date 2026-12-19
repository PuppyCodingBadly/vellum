/// Central application state for the Vellum Flutter port.
///
/// Implements the shared UI contract in `docs/inventory/ui_contract.md`:
/// library view state, appearance, reader preferences, toasts and calibre
/// import. Pages access the instance with [AppState.of]; [AppStateScope]
/// publishes it through an [InheritedNotifier] so every page rebuilds when
/// state changes.
library;

import 'dart:async';
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

import 'core/catalog_query_worker.dart';
import 'core/config.dart';
import 'core/db.dart';
import 'core/models.dart';
import 'core/platform.dart';
import 'core/sorting.dart';
import 'fts/indexer.dart';
import 'import/calibre.dart';
import 'import/importer.dart';
import 'metadata/engine.dart';
import 'plugins/plugin_controller.dart';
import 'stats/reading_stats.dart';
import 'ui/theme.dart';

/// Central application state. Provided via [AppStateScope] and read with
/// [AppState.of].
class AppState extends ChangeNotifier {
  AppState({
    required this.config,
    required this.library,
    required this.engine,
    required this.plugins,
    required this.fts,
    required this.stats,
  }) {
    plugins.addListener(notifyListeners);
  }

  /// Detaches from the plugin controller and shuts the sidecar down.
  @override
  void dispose() {
    _disposed = true;
    _refreshVersion++;
    _catalogQueryWorker?.dispose();
    _appearanceNotifier.dispose();
    plugins.removeListener(notifyListeners);
    plugins.dispose();
    library.close();
    super.dispose();
  }

  final VellumConfig config;

  /// The open library database; replaced when the library directory changes.
  Library library;
  final MetadataEngine engine;
  final PluginController plugins;

  /// Full-text indexer bound to the current [library]; recreated on switch.
  FtsIndexer fts;

  /// Reading-stats tracker bound to the current [library]; recreated on
  /// switch.
  ReadingStatsTracker stats;

  /// Root scaffold messenger used by [showToast]; installed on `MaterialApp`.
  final GlobalKey<ScaffoldMessengerState> messengerKey =
      GlobalKey<ScaffoldMessengerState>();

  final ChangeNotifier _appearanceNotifier = ChangeNotifier();
  CatalogQueryWorker? _catalogQueryWorker;
  int _refreshVersion = 0;
  int _libraryRevision = 0;
  bool _disposed = false;
  bool _libraryLoading = false;

  /// Bumped whenever [refresh] publishes a new database view. Pages that cache
  /// data derived from library tables compare it to know when to re-query.
  int get libraryRevision => _libraryRevision;

  /// Notifies only when MaterialApp theme inputs change.
  Listenable get appearanceListenable => _appearanceNotifier;

  /// Whether the first catalogue result is still being read.
  bool get libraryLoading => _libraryLoading;

  /// `~/.local/share/vellum` (XDG-aware).
  String get dataDir => VellumConfig.dataDir();

  /// Directory containing the current `library.db`.
  String get libraryDir => library.baseDir;

  // --- library view state ---

  /// Current view: the search hits (or all books) in the selected sort order.
  List<Book> books = <Book>[];

  /// Full-text hits for [searchQuery], resolved to visible books (hidden books
  /// are excluded unless [showHidden]).
  ///
  /// Derived once per [refresh] so widget `build()` never queries the
  /// database; capped by the SQL `LIMIT` in [Library.searchBookContent].
  List<ContentHit> get contentHits => _contentHits;
  List<ContentHit> _contentHits = const <ContentHit>[];

  /// Raw search query typed by the user.
  String searchQuery = '';

  /// Configured sort key; see [SORT_OPTIONS].
  String get sortKey {
    final key = config.getString('sort_key');
    return SORT_KEYS.contains(key) ? key : 'title';
  }

  /// Whether hidden books are shown in the grid.
  bool get showHidden => config.getBool('show_hidden');

  /// Re-queries the database with the current query, sort and hidden filter,
  /// and caches the derived full-text hits for the page to render.
  ///
  /// Queries run on the background catalogue worker whenever it is warm, so a
  /// search or sort change never blocks the UI isolate. While the worker is
  /// still starting (or when it cannot be used) the same query runs inline,
  /// which keeps the first frame and tests deterministic.
  Future<void> refresh() async {
    if (_disposed) return;
    final version = ++_refreshVersion;
    _libraryRevision++;
    final includeHidden = showHidden;
    final query = searchQuery.trim();
    if (books.isEmpty && !_libraryLoading) {
      _libraryLoading = true;
      notifyListeners();
    }
    final worker = _catalogueWorker();
    if (worker != null && worker.isReady) {
      try {
        final result = await worker.query(
          text: query,
          includeHidden: includeHidden,
          sortKey: sortKey,
        );
        if (_disposed ||
            version != _refreshVersion ||
            !identical(worker, _catalogQueryWorker)) {
          return;
        }
        books = result.books;
        _contentHits = _contentHitsFromWorker(result);
        _libraryLoading = false;
        notifyListeners();
        return;
      } catch (_) {
        if (_disposed || version != _refreshVersion) return;
        // The worker connection broke; run this query inline and let the next
        // refresh start a fresh worker.
        _catalogQueryWorker?.dispose();
        _catalogQueryWorker = null;
      }
    }
    _refreshSynchronously(query, includeHidden);
    if (_disposed || version != _refreshVersion) return;
    _libraryLoading = false;
    notifyListeners();
  }

  /// The worker bound to the current library, warming one up on first use
  /// unless the library is in memory (which cannot be shared across isolates).
  CatalogQueryWorker? _catalogueWorker() {
    if (library.path == ':memory:') return null;
    final existing = _catalogQueryWorker;
    if (existing != null) return existing;
    final worker = CatalogQueryWorker(library.path);
    _catalogQueryWorker = worker;
    // A failed start leaves the worker not ready, so refreshes keep using the
    // inline path; the error needs no further handling.
    unawaited(worker.warmUp().then<void>((_) {}, onError: (Object _) {}));
    return worker;
  }

  void _refreshSynchronously(String query, bool includeHidden) {
    final found = query.isEmpty
        ? library.allBooks(includeHidden: includeHidden)
        : library.search(query, includeHidden: includeHidden);
    books = sortBooks(found, key: sortKey);
    if (query.isEmpty) {
      _contentHits = const <ContentHit>[];
    } else {
      // Body-text hits are not filtered by the catalogue query: a book whose
      // text matches should surface even when its title does not.
      final visible = library.allBooks(includeHidden: includeHidden);
      _contentHits = _searchBookText(query, visible);
    }
  }

  List<ContentHit> _contentHitsFromWorker(CatalogQueryResult result) {
    final byId = <int, Book>{
      for (final book in result.books)
        if (book.id != null) book.id!: book,
      for (final book in result.contentBooks)
        if (book.id != null) book.id!: book,
    };
    final hits = <ContentHit>[];
    for (final row in result.contentRows) {
      final id = row['book_id'];
      if (id is! int) continue;
      final book = byId[id];
      if (book == null) continue;
      final chapter = row['chapter'];
      hits.add(
        ContentHit(
          book: book,
          chapter: chapter is int ? chapter : int.tryParse('$chapter'),
          chapterTitle: (row['title'] ?? '').toString(),
          snippet: (row['snippet'] ?? '')
              .toString()
              .replaceAll('<b>', '')
              .replaceAll('</b>', ''),
        ),
      );
    }
    return hits;
  }

  /// Resolves FTS rows to visible books, keeping only hits whose book is in
  /// [visible] (hidden books are absent unless [showHidden]).
  List<ContentHit> _searchBookText(String query, List<Book> visible) {
    final byId = <int, Book>{
      for (final book in visible)
        if (book.id != null) book.id!: book,
    };
    final hits = <ContentHit>[];
    for (final row in fts.search(query)) {
      final id = row['book_id'];
      if (id is! int) continue;
      final book = byId[id];
      if (book == null) continue;
      final chapter = row['chapter'];
      hits.add(
        ContentHit(
          book: book,
          chapter: chapter is int ? chapter : int.tryParse('$chapter'),
          chapterTitle: (row['title'] ?? '').toString(),
          snippet: (row['snippet'] ?? '')
              .toString()
              .replaceAll('<b>', '')
              .replaceAll('</b>', ''),
        ),
      );
    }
    return hits;
  }

  /// Sets the active search query and refreshes the view.
  Future<void> setSearchQuery(String q) async {
    if (q == searchQuery) return;
    searchQuery = q;
    await refresh();
  }

  /// Persists the sort key and refreshes the view.
  Future<void> setSortKey(String key) async {
    if (!SORT_KEYS.contains(key)) return;
    config.set('sort_key', key);
    await refresh();
  }

  /// Persists the hidden-books preference and refreshes the view.
  Future<void> setShowHidden(bool v) async {
    config.set('show_hidden', v);
    await refresh();
  }

  /// Hides or unhides [book] and refreshes the view.
  Future<void> setBookHidden(Book book, bool hidden) async {
    final id = book.id;
    if (id == null) return;
    library.setHidden(id, hidden);
    await refresh();
  }

  /// Looks up a book by database id.
  Book? bookById(int id) => library.getBook(id);

  // --- library switching ---

  /// Number of open reader screens holding the current [library].
  int _openReaders = 0;

  /// Whether a reader is open; switching libraries is refused while true.
  bool get hasOpenReaders => _openReaders > 0;

  /// Registers a reader that reads and writes the current [library].
  void registerReader() {
    _openReaders++;
  }

  /// Unregisters a reader created after [registerReader].
  void unregisterReader() {
    if (_openReaders > 0) _openReaders--;
  }

  /// Switches to the library database inside [dir].
  ///
  /// Validates that [dir] exists (creating it if necessary) and is writable,
  /// opens `<dir>/library.db` and only then replaces the current library.
  /// Returns null on success or an error message on failure; on failure the
  /// previous library stays active. Refused while a reader is open, because
  /// closing the connection under a live reader would drop its position and
  /// highlight writes.
  Future<String?> switchLibraryDirectory(String dir) async {
    if (hasOpenReaders) {
      return 'Close the open book before switching libraries';
    }
    final target = dir.trim();
    if (target.isEmpty) return 'No directory selected';
    Library? opened;
    try {
      Directory(target).createSync(recursive: true);
      final probe = File(p.join(target, '.vellum-write-test'));
      probe.writeAsStringSync('');
      probe.deleteSync();
      opened = Library(p.join(target, 'library.db'));
      config.set('library_path', opened.path);
    } catch (error) {
      opened?.close();
      return 'Cannot use that directory: $error';
    }
    final previous = library;
    _refreshVersion++;
    _catalogQueryWorker?.dispose();
    _catalogQueryWorker = null;
    library = opened;
    _libraryLoading = true;
    previous.close();
    // Rebind services to the new library so searches and stats hit the new
    // database instead of the replaced one.
    fts = FtsIndexer(opened);
    stats = ReadingStatsTracker(opened);
    await refresh();
    return null;
  }

  // --- appearance ---

  /// Theme mode implied by the `color_scheme` setting.
  ThemeMode get themeMode {
    switch (config.getString('color_scheme')) {
      case 'light':
        return ThemeMode.light;
      case 'dark':
        return ThemeMode.dark;
      default:
        return ThemeMode.system;
    }
  }

  /// Resolved accent colour (palette name or `#rrggbb`).
  Color get accentColor => VellumAccents.resolve(accentName);

  /// Raw `accent_color` setting.
  String get accentName => config.getString('accent_color');

  /// Persists `color_scheme` (`system`|`light`|`dark`).
  void setColorScheme(String scheme) {
    if (!const {'system', 'light', 'dark'}.contains(scheme)) return;
    if (config.getString('color_scheme') == scheme) return;
    config.set('color_scheme', scheme);
    _appearanceNotifier.notifyListeners();
    notifyListeners();
  }

  /// Persists the accent colour (palette name or `#rrggbb`).
  void setAccentColor(String accent) {
    final value = accent.trim();
    if (value.isEmpty) return;
    if (config.getString('accent_color') == value) return;
    config.set('accent_color', value);
    _appearanceNotifier.notifyListeners();
    notifyListeners();
  }

  // --- reader prefs ---

  /// Whether reader page-turn animation is enabled.
  bool get readerAnimation => config.getBool('reader_animation');

  set readerAnimation(bool v) {
    config.set('reader_animation', v);
    notifyListeners();
  }

  /// Reader font scale, clamped to 0.8–1.6 and rounded to one decimal.
  double get readerFontScale {
    final value = config.getDouble('reader_font_scale').clamp(0.8, 1.6);
    return (value * 10).round() / 10;
  }

  set readerFontScale(double v) {
    final clamped = (v.clamp(0.8, 1.6) * 10).round() / 10;
    config.set('reader_font_scale', clamped);
    notifyListeners();
  }

  /// Whether PDF pages are reflowed as text instead of shown as page images.
  bool get pdfReflow => config.getBool('pdf_reflow');

  set pdfReflow(bool value) {
    config.set('pdf_reflow', value);
    notifyListeners();
  }

  /// Reader theme: `follow`|`light`|`sepia`|`dark`|`copper`.
  String get readerTheme {
    final value = config.getString('reader_theme');
    return _readerThemes.contains(value) ? value : 'follow';
  }

  set readerTheme(String v) {
    if (!_readerThemes.contains(v)) return;
    config.set('reader_theme', v);
    notifyListeners();
  }

  static const Set<String> _readerThemes = {
    'follow',
    'light',
    'sepia',
    'dark',
    'copper',
  };

  // --- toasts ---

  /// Shows a three-second snackbar. Safe to call from anywhere under the app.
  void showToast(String message) {
    final messenger = messengerKey.currentState;
    if (messenger == null) return;
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(content: Text(message), duration: const Duration(seconds: 3)),
      );
  }

  // --- adding books ---

  bool _addingBooks = false;

  /// True while [addBooksFromDevice] is picking or importing.
  bool get addingBooks => _addingBooks;

  /// Asks for ebook files and imports them into the current library.
  ///
  /// Android's picker hands back a copy in the app cache, which the system may
  /// evict; those files are moved into `<library>/books` first. A desktop
  /// picker returns the user's real path, which the library keeps as the
  /// book's location.
  Future<void> addBooksFromDevice() async {
    if (_addingBooks) return;
    _addingBooks = true;
    notifyListeners();
    try {
      const typeGroup = XTypeGroup(
        label: 'Ebooks',
        extensions: ['epub', 'mobi', 'pdf'],
        mimeTypes: ['application/epub+zip', 'application/pdf'],
        uniformTypeIdentifiers: ['org.idpf.epub-container', 'com.adobe.pdf'],
      );
      final chosen = await openFiles(acceptedTypeGroups: const [typeGroup]);
      if (chosen.isEmpty) return;
      var added = 0;
      for (final file in chosen) {
        final path = await _stableImportPath(file);
        added += (await importPath(library, path)).length;
      }
      await refresh();
      showToast(
        added == 0
            ? 'Those books are already in the library'
            : 'Added $added ${added == 1 ? 'book' : 'books'}',
      );
    } catch (error) {
      showToast('Could not add books: $error');
    } finally {
      _addingBooks = false;
      notifyListeners();
    }
  }

  /// Returns a path the library may keep: the chosen path on desktop, a copy
  /// inside the library on a platform whose picker only offers a cache copy.
  Future<String> _stableImportPath(XFile file) async {
    if (!VellumPlatform.pickerCopiesFiles) return file.path;
    final dir = Directory(p.join(library.baseDir, 'books'))
      ..createSync(recursive: true);
    final name = p.basename(file.path);
    var dest = p.join(dir.path, name);
    for (var n = 1; File(dest).existsSync(); n++) {
      dest = p.join(
        dir.path,
        '${p.basenameWithoutExtension(name)} ($n)${p.extension(name)}',
      );
    }
    await file.saveTo(dest);
    return dest;
  }

  // --- calibre import ---

  bool _calibreImportRunning = false;

  /// True while [importCalibreFolder] (or [chooseAndImportCalibre]) is
  /// importing.
  bool get calibreImportRunning => _calibreImportRunning;

  /// Asks for a calibre library folder and imports it into the current library.
  Future<void> chooseAndImportCalibre() async {
    if (_calibreImportRunning) {
      showToast('A calibre import is already running');
      return;
    }
    if (!VellumPlatform.supportsDirectoryPicker) {
      showToast('Calibre import needs a desktop folder picker');
      return;
    }
    // file_selector exposes no dialog title on Linux; the confirmation label
    // carries the GTK dialog's "Choose Calibre Library Folder" wording.
    String? folder;
    try {
      folder = await getDirectoryPath(
        confirmButtonText: 'Choose Calibre Library Folder',
      );
    } catch (_) {
      return; // Dialog cancelled or unavailable.
    }
    if (folder == null || folder.isEmpty) return;
    await importCalibreFolder(folder);
  }

  /// Imports the calibre library in [folder] into the current library.
  ///
  /// [calibreImportRunning] is set for the duration and notifies on both
  /// transitions, so the Preferences import button reflects the run. Returns
  /// true when an import ran (even if individual books failed).
  Future<bool> importCalibreFolder(String folder) async {
    if (_calibreImportRunning) {
      showToast('A calibre import is already running');
      return false;
    }
    if (!isCalibreLibrary(folder)) {
      showToast('Not a calibre library (no metadata.db)');
      return false;
    }
    _calibreImportRunning = true;
    notifyListeners();
    showToast('Importing calibre library…');
    // Yield once so the toast can paint before the scan starts.
    await Future<void>.delayed(Duration.zero);
    try {
      final result = await importCalibreLibrary(library, folder);
      await refresh();
      final parts = <String>[
        'Imported ${result.added} calibre '
            '${result.added == 1 ? 'book' : 'books'}',
      ];
      if (result.skipped > 0) {
        parts.add('${result.skipped} already present');
      }
      if (result.failed > 0) {
        final runes = result.firstError.runes;
        final detail = String.fromCharCodes(runes.take(140));
        parts.add(
          '${result.failed} failed'
          '${result.firstError.isEmpty ? '' : ': $detail'}'
          '${runes.length > 140 ? '…' : ''}',
        );
      }
      showToast(parts.join(' · '));
      return true;
    } catch (error) {
      showToast('Calibre import failed: $error');
      return true;
    } finally {
      _calibreImportRunning = false;
      notifyListeners();
    }
  }

  /// Finds the state published by [AppStateScope]; throws when absent.
  static AppState of(BuildContext context) {
    final scope = context.dependOnInheritedWidgetOfExactType<AppStateScope>();
    if (scope == null) {
      throw FlutterError(
        'AppState.of() called with a context that has no AppStateScope '
        'ancestor.',
      );
    }
    return scope.state;
  }
}

/// One full-text hit inside a book, already resolved to a visible [Book].
class ContentHit {
  const ContentHit({
    required this.book,
    required this.chapter,
    required this.chapterTitle,
    required this.snippet,
  });

  final Book book;
  final int? chapter;
  final String chapterTitle;

  /// Match text with the FTS5 highlight markers stripped.
  final String snippet;
}

/// Publishes an [AppState] to the widget tree and rebuilds dependents when it
/// notifies.
class AppStateScope extends InheritedNotifier<AppState> {
  const AppStateScope({
    super.key,
    required AppState state,
    required super.child,
  }) : super(notifier: state);

  /// The exposed state.
  AppState get state => notifier!;
}
