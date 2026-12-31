/// Built-in (in-process) store wiring: controller dispatch and Get Books.
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vellum/app_state.dart';
import 'package:vellum/core/config.dart';
import 'package:vellum/core/db.dart';
import 'package:vellum/fts/indexer.dart';
import 'package:vellum/metadata/engine.dart';
import 'package:vellum/plugins/plugin_controller.dart';
import 'package:vellum/plugins/sidecar_client.dart';
import 'package:vellum/stats/reading_stats.dart';
import 'package:vellum/store/store_plugin.dart';
import 'package:vellum/ui/store_page.dart';
import '../support/test_support.dart';

class _FakeStore implements Store {
  @override
  String get name => 'Built-in Shop';

  @override
  String get version => '1.0';

  @override
  String get description => 'Built-in test store';

  final List<String> queries = [];
  int? lastMaxResults;
  double? lastTimeout;
  int searchCalls = 0;
  int fetchCalls = 0;
  bool closed = false;

  @override
  Future<List<Map<String, Object?>>> search(
    String query, {
    int maxResults = 10,
    double timeout = 60.0,
  }) async {
    searchCalls++;
    queries.add(query);
    lastMaxResults = maxResults;
    lastTimeout = timeout;
    return [
      {
        'title': 'Built-in Result',
        'author': 'Built Author',
        'formats': 'epub',
        'detail_item': 'item-1',
        'cover_url': '',
        'download_url': '',
        'store_name': name,
        'downloads': <String, String>{},
      },
    ];
  }

  @override
  Future<Map<String, Object?>?> fetchDownload(
    Map<String, Object?> result, {
    double timeout = 60.0,
  }) async {
    fetchCalls++;
    return {...result, 'download_url': 'https://built-in.example/book.epub'};
  }

  @override
  void close() => closed = true;
}

/// A sidecar that records calls and serves one sidecar store.  Built-in
/// dispatch must never touch it.
class _RecordingSidecar extends SidecarClient {
  int loadAllCalls = 0;
  int storeSearchCalls = 0;
  int storeFetchCalls = 0;

  @override
  Future<LoadedPlugins> loadAll(String pluginDir) async {
    loadAllCalls++;
    return const LoadedPlugins(
      stores: [
        PluginInfo(
          name: 'Sidecar Shop',
          version: '2.0',
          description: 'Sidecar store',
        ),
        PluginInfo(
          name: 'Built-in Shop',
          version: '9.9',
          description: 'Duplicate sidecar store',
        ),
      ],
    );
  }

  @override
  Future<LoadedPlugins> loaded(String pluginDir) async => loadAll(pluginDir);

  @override
  Future<List<Map<String, Object?>>> storeSearch(
    String store,
    String query, {
    int maxResults = 10,
    double timeout = 60.0,
  }) async {
    storeSearchCalls++;
    return [
      {
        'title': 'Sidecar Result',
        'author': 'Sidecar Author',
        'formats': 'epub',
        'store_name': store,
      },
    ];
  }

  @override
  Future<Map<String, Object?>?> storeFetchDownload(
    String store,
    Map<String, Object?> result, {
    double timeout = 60.0,
  }) async {
    storeFetchCalls++;
    return {...result, 'download_url': 'https://sidecar.example/book.epub'};
  }
}

void main() {
  test(
    'built-in stores dispatch without starting the sidecar and close on dispose',
    () async {
      final store = _FakeStore();
      final sidecar = _RecordingSidecar();
      final plugins = PluginController(
        pluginDir: '/nonexistent',
        client: sidecar,
        builtInStores: [store],
      );

      expect(plugins.storePlugins().map((s) => s.name), ['Built-in Shop']);
      expect(sidecar.loadAllCalls, 0);

      final rows = await plugins.storeSearch(
        'Built-in Shop',
        'dune',
        maxResults: 3,
        timeout: 2,
      );
      expect(rows.single['title'], 'Built-in Result');
      expect(store.queries, ['dune']);
      expect(store.lastMaxResults, 3);
      expect(store.lastTimeout, 2);
      expect(sidecar.loadAllCalls, 0);
      expect(sidecar.storeSearchCalls, 0);

      final fetched = await plugins.storeFetchDownload(
        'Built-in Shop',
        rows.single,
        timeout: 2,
      );
      expect(fetched!['download_url'], 'https://built-in.example/book.epub');
      expect(store.fetchCalls, 1);
      expect(sidecar.storeFetchCalls, 0);
      expect(sidecar.loadAllCalls, 0);

      plugins.dispose();
      expect(store.closed, isTrue);
    },
  );

  test(
    'built-in stores coexist with and take precedence over sidecar stores',
    () async {
      final builtIn = _FakeStore();
      final sidecar = _RecordingSidecar();
      final plugins = PluginController(
        pluginDir: '/nonexistent',
        client: sidecar,
        builtInStores: [builtIn],
      );

      await plugins.start();
      final stores = plugins.storePlugins();
      expect(stores.map((s) => s.name), ['Built-in Shop', 'Sidecar Shop']);
      expect(stores.first.version, '1.0');

      final builtInRows = await plugins.storeSearch('Built-in Shop', 'x');
      expect(builtInRows.single['title'], 'Built-in Result');
      expect(builtIn.searchCalls, 1);
      expect(sidecar.storeSearchCalls, 0);

      final sidecarRows = await plugins.storeSearch('Sidecar Shop', 'y');
      expect(sidecarRows.single['title'], 'Sidecar Result');
      expect(sidecar.storeSearchCalls, 1);
      final fetched = await plugins.storeFetchDownload(
        'Sidecar Shop',
        sidecarRows.single,
      );
      expect(fetched!['download_url'], 'https://sidecar.example/book.epub');
      expect(sidecar.storeFetchCalls, 1);

      plugins.dispose();
      expect(builtIn.closed, isTrue);
    },
  );

  testWidgets('Get Books searches and downloads through a built-in store', (
    tester,
  ) async {
    final tmp = Directory.systemTemp.createTempSync('vellum-builtin-store-');
    final library = Library(p.join(tmp.path, 'library.db'));
    final store = _FakeStore();
    final sidecar = _RecordingSidecar();
    final state = AppState(
      config: VellumConfig(p.join(tmp.path, 'config.json')),
      library: library,
      engine: MetadataEngine(),
      plugins: PluginController(
        pluginDir: p.join(tmp.path, 'plugins'),
        client: sidecar,
        builtInStores: [store],
      ),
      fts: FtsIndexer(library),
      stats: ReadingStatsTracker(library),
    );
    addTearDown(() {
      state.dispose();
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });

    final downloads = <String>[];
    final pending = Completer<File>();
    Future<File> download({
      required String url,
      required String title,
      required String formats,
      required String directory,
    }) {
      downloads.add('$title|$formats|$url');
      return pending.future;
    }

    await tester.pumpWidget(
      AppStateScope(
        state: state,
        child: MaterialApp(
          scaffoldMessengerKey: state.messengerKey,
          home: Scaffold(body: StorePage(download: download)),
        ),
      ),
    );
    await tester.pump();

    expect(find.text('Search for books'), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'dune');
    await tester.tap(find.text('Search'));
    await tester.pump();
    await tester.pump();

    expect(store.queries, ['dune']);
    expect(sidecar.loadAllCalls, 0);
    expect(find.text('Built-in Result'), findsOneWidget);
    expect(find.text('Built Author'), findsOneWidget);

    await tester.tap(find.text('Download'));
    await tester.pump();
    await tester.pump();

    expect(store.fetchCalls, 1);
    expect(sidecar.loadAllCalls, 0);
    expect(downloads, [
      'Built-in Result|epub|https://built-in.example/book.epub',
    ]);
    expect(find.text('Download'), findsNothing);

    pending.complete(File(p.join(tmp.path, 'missing.epub')));
    await tester.pump();
    await tester.runAsync(() async {
      await pumpUntil(
        tester,
        () => find
            .textContaining('could not add it to the library')
            .evaluate()
            .isNotEmpty,
      );
    });
    await tester.pump();
    expect(
      find.textContaining('could not add it to the library'),
      findsOneWidget,
    );
  });
}
