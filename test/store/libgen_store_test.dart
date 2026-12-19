/// Tests for the in-process Library Genesis store.
///
/// Every test runs against a local HTTP fixture, so the suite never contacts
/// a public mirror.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:vellum/store/libgen_store.dart';

Map<String, Object?> _book({
  String id = '123',
  String title = 'Dune',
  Object? author = const ['Herbert, Frank'],
  Object? extension = 'epub',
  Object? year = 1965,
  Object? language = 'eng',
}) => {
  'id': id,
  'title': title,
  'author': author,
  'year': year,
  'language': language,
  'fileExtension': extension,
};

class _TestServer {
  _TestServer._(this._server, this._handler);

  final HttpServer _server;
  final FutureOr<void> Function(HttpRequest request, _TestServer server)
  _handler;
  final List<String> requests = [];

  String get baseUrl => 'http://127.0.0.1:${_server.port}';

  static Future<_TestServer> start(
    FutureOr<void> Function(HttpRequest request, _TestServer server) handler,
  ) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final fixture = _TestServer._(server, handler);
    unawaited(fixture._serve());
    return fixture;
  }

  Future<void> _serve() async {
    await for (final request in _server) {
      requests.add(request.uri.toString());
      try {
        await _handler(request, this);
      } catch (_) {
        try {
          request.response.statusCode = 500;
          await request.response.close();
        } catch (_) {}
      }
    }
  }

  Future<void> close() => _server.close(force: true);
}

Future<void> _json(HttpRequest request, Object body, {int status = 200}) async {
  request.response.statusCode = status;
  request.response.headers.contentType = ContentType.json;
  request.response.write(jsonEncode(body));
  await request.response.close();
}

Future<void> _redirect(HttpRequest request, String location) async {
  request.response.statusCode = 302;
  request.response.headers.set('location', location);
  await request.response.close();
}

void main() {
  test(
    'searches a mirror and resolves a download through links + decrypt',
    () async {
      final decryptBodies = <String>[];
      final server = await _TestServer.start((request, server) async {
        final path = request.uri.path;
        if (path == '/api/search/by-params') {
          expect(request.uri.queryParameters['query'], 'dune messiah');
          expect(request.uri.queryParameters['collection'], 'libgen');
          expect(request.uri.queryParameters['from'], '0');
          await _json(request, {
            'isError': false,
            'result': {
              'books': [_book()],
              'total': 1,
            },
          });
        } else if (path == '/api/download/links-by-id') {
          expect(request.uri.queryParameters['id'], '123');
          await _json(request, {
            'isError': false,
            'result': {
              'links': ['${server.baseUrl}?l=token%2B1'],
            },
          });
        } else if (path == '/api/decrypt') {
          expect(request.method, 'POST');
          expect(request.uri.queryParameters['l'], 'token+1');
          decryptBodies.add(await utf8.decoder.bind(request).join());
          await _json(request, {
            'id': '123',
            'downloadLink': './api/download?id=123',
            'imageLink': '/cover.jpg',
          });
        } else {
          await _json(request, {'error': 'not found'}, status: 404);
        }
      });
      final store = LibgenStore(mirrors: [server.baseUrl]);
      addTearDown(() async {
        store.close();
        await server.close();
      });

      expect(store.name, 'Library Genesis');
      expect(store.version, libgenVersion);

      final results = await store.search(
        '  dune   messiah ',
        maxResults: 5,
        timeout: 5,
      );
      expect(results, hasLength(1));
      final result = results.single;
      expect(result['title'], 'Dune');
      expect(result['author'], 'Herbert, Frank');
      expect(result['formats'], 'EPUB');
      expect(result['detail_item'], '${server.baseUrl}/book/123');
      expect(result['cover_url'], '');
      expect(result['download_url'], '');
      expect(result['store_name'], 'Library Genesis');
      expect(result['downloads'], isEmpty);
      expect(result['_libgen_origin'], server.baseUrl);

      final fetched = await store.fetchDownload(result, timeout: 5);
      expect(fetched, isNotNull);
      expect(fetched!['title'], 'Dune');
      expect(fetched['formats'], 'EPUB');
      expect(fetched['download_url'], '${server.baseUrl}/api/download?id=123');
      expect(fetched['cover_url'], '${server.baseUrl}/cover.jpg');
      expect(fetched['downloads'], {
        'EPUB': '${server.baseUrl}/api/download?id=123',
      });
      expect(fetched['_libgen_origin'], server.baseUrl);
      expect(decryptBodies, ['']);
      // The search result map passed in must not be mutated.
      expect(result['download_url'], '');
    },
  );

  test('empty and overlong queries do not contact the network', () async {
    final server = await _TestServer.start((request, server) async {
      await _json(request, {
        'result': {
          'books': [_book()],
          'total': 1,
        },
      });
    });
    final store = LibgenStore(mirrors: [server.baseUrl]);
    addTearDown(() async {
      store.close();
      await server.close();
    });

    expect(await store.search('   ', timeout: 1), isEmpty);
    expect(await store.search('x', maxResults: 0), isEmpty);
    expect(await store.search('x' * (libgenMaxQueryLength + 1)), isEmpty);
    expect(await store.search('x', timeout: 0), isEmpty);
    expect(server.requests, isEmpty);
  });

  test('malformed search responses yield no results', () async {
    final server = await _TestServer.start((request, server) async {
      final query = request.uri.queryParameters['query'];
      if (query == 'error') {
        await _json(request, {'isError': true, 'error': 'boom'});
      } else if (query == 'shape') {
        await _json(request, {
          'isError': false,
          'result': {'books': 'not a list'},
        });
      } else if (query == 'json') {
        request.response.write('{');
        await request.response.close();
      } else if (query == 'http') {
        await _json(request, {'error': 'down'}, status: 500);
      } else {
        request.response.write('not json');
        await request.response.close();
      }
    });
    final store = LibgenStore(mirrors: [server.baseUrl]);
    addTearDown(() async {
      store.close();
      await server.close();
    });

    for (final query in ['error', 'shape', 'json', 'http']) {
      expect(await store.search(query, timeout: 2), isEmpty, reason: query);
    }
  });

  test(
    'pages through results, deduplicates ids, and skips invalid rows',
    () async {
      final offsets = <int>[];
      final server = await _TestServer.start((request, server) async {
        final offset = int.parse(request.uri.queryParameters['from']!);
        offsets.add(offset);
        final books = offset == 0
            ? [
                _book(id: '1', title: 'One'),
                _book(id: 'bad', title: 'Bad id'),
                _book(id: '2', title: 'Two'),
              ]
            : [
                _book(id: '2', title: 'Two duplicate'),
                _book(id: '3', title: 'Three'),
                _book(id: '4', title: 'Four'),
              ];
        await _json(request, {
          'result': {'books': books, 'total': 4},
        });
      });
      final store = LibgenStore(mirrors: [server.baseUrl]);
      addTearDown(() async {
        store.close();
        await server.close();
      });

      final results = await store.search('paged', maxResults: 10, timeout: 5);
      expect(results.map((r) => r['title']), ['One', 'Two', 'Three', 'Four']);
      expect(offsets, [0, 3]);
    },
  );

  test('stops paging when a page adds no new valid books', () async {
    final offsets = <int>[];
    final server = await _TestServer.start((request, server) async {
      final offset = int.parse(request.uri.queryParameters['from']!);
      offsets.add(offset);
      final books = offset == 0
          ? [_book(id: '1', title: 'One'), _book(id: '2', title: 'Two')]
          : [_book(id: '1', title: 'One'), _book(id: '2', title: 'Two')];
      await _json(request, {
        'result': {'books': books, 'total': 100},
      });
    });
    final store = LibgenStore(mirrors: [server.baseUrl]);
    addTearDown(() async {
      store.close();
      await server.close();
    });

    final results = await store.search('repeat', maxResults: 10, timeout: 5);
    expect(results.map((r) => r['title']), ['One', 'Two']);
    expect(offsets, [0, 2]);
  });

  test(
    'falls back across mirrors, caches the working one, and skips failed ones',
    () async {
      var badHits = 0;
      var goodHits = 0;
      final bad = await _TestServer.start((request, server) async {
        badHits++;
        await _json(request, {'error': 'down'}, status: 500);
      });
      final good = await _TestServer.start((request, server) async {
        goodHits++;
        await _json(request, {
          'result': {
            'books': [_book()],
            'total': 1,
          },
        });
      });
      final store = LibgenStore(mirrors: [bad.baseUrl, good.baseUrl]);
      addTearDown(() async {
        store.close();
        await bad.close();
        await good.close();
      });

      expect(await store.search('dune', timeout: 5), hasLength(1));
      expect(badHits, 1);
      expect(goodHits, 1);

      // The working mirror is cached and the failed one is cooling down.
      expect(await store.search('dune', timeout: 5), hasLength(1));
      expect(badHits, 1);
      expect(goodHits, 2);
    },
  );

  test('retries every mirror when all of them are cooling down', () async {
    var firstHits = 0;
    var secondHits = 0;
    final first = await _TestServer.start((request, server) async {
      firstHits++;
      await _json(request, {'error': 'down'}, status: 500);
    });
    final second = await _TestServer.start((request, server) async {
      secondHits++;
      await _json(request, {'error': 'down'}, status: 500);
    });
    final store = LibgenStore(mirrors: [first.baseUrl, second.baseUrl]);
    addTearDown(() async {
      store.close();
      await first.close();
      await second.close();
    });

    expect(await store.search('dune', timeout: 5), isEmpty);
    expect(firstHits, 1);
    expect(secondHits, 1);

    expect(await store.search('dune', timeout: 5), isEmpty);
    expect(firstHits, 2);
    expect(secondHits, 2);
  });

  test('follows same-origin redirects and refuses cross-origin ones', () async {
    var otherHits = 0;
    final other = await _TestServer.start((request, server) async {
      otherHits++;
      await _json(request, {
        'result': {
          'books': [_book()],
          'total': 1,
        },
      });
    });
    final primary = await _TestServer.start((request, server) async {
      if (request.uri.path == '/api/search/by-params') {
        if (request.uri.queryParameters['query'] == 'cross') {
          await _redirect(request, '${other.baseUrl}/api/search/by-params');
        } else {
          await _redirect(request, '${server.baseUrl}/redirected-search');
        }
      } else if (request.uri.path == '/redirected-search') {
        await _json(request, {
          'result': {
            'books': [_book()],
            'total': 1,
          },
        });
      } else {
        await _json(request, {'error': 'not found'}, status: 404);
      }
    });
    final store = LibgenStore(mirrors: [primary.baseUrl]);
    addTearDown(() async {
      store.close();
      await primary.close();
      await other.close();
    });

    expect(await store.search('same', timeout: 3), hasLength(1));
    expect(await store.search('cross', timeout: 3), isEmpty);
    expect(otherHits, 0);
  });

  test('aborts an unresponsive mirror at the timeout budget', () async {
    final release = Completer<void>();
    final server = await _TestServer.start((request, server) async {
      await release.future;
      try {
        await _json(request, {
          'result': {
            'books': [_book()],
            'total': 1,
          },
        });
      } catch (_) {}
    });
    final store = LibgenStore(mirrors: [server.baseUrl]);
    addTearDown(() async {
      if (!release.isCompleted) release.complete();
      store.close();
      await server.close();
    });

    final clock = Stopwatch()..start();
    final results = await store.search('slow', timeout: 0.1);
    expect(results, isEmpty);
    expect(clock.elapsed, lessThan(const Duration(seconds: 1)));
    release.complete();
  });

  test('rejects a response larger than the size cap', () async {
    final server = await _TestServer.start((request, server) async {
      request.response.headers.contentType = ContentType.json;
      request.response.write('{"pad":"');
      final chunk = 'x' * (1024 * 1024);
      for (var i = 0; i <= libgenMaxResponseBytes ~/ chunk.length; i++) {
        request.response.write(chunk);
      }
      request.response.write('"}');
      await request.response.close();
    });
    final store = LibgenStore(mirrors: [server.baseUrl]);
    addTearDown(() async {
      store.close();
      await server.close();
    });

    expect(await store.search('huge', timeout: 10), isEmpty);
  });

  test('retries transient link lookup failures but not 404s', () async {
    var linkFailures = 1;
    var linkHits = 0;
    final server = await _TestServer.start((request, server) async {
      final path = request.uri.path;
      if (path == '/api/download/links-by-id') {
        linkHits++;
        if (linkFailures-- > 0) {
          await _json(request, {'error': 'busy'}, status: 500);
        } else {
          await _json(request, {
            'result': {
              'links': ['${server.baseUrl}/?l=token'],
            },
          });
        }
      } else if (path == '/api/decrypt') {
        await _json(request, {
          'id': '123',
          'downloadLink': '/file.epub?id=123',
          'imageLink': '',
        });
      } else {
        await _json(request, {'error': 'not found'}, status: 404);
      }
    });
    final store = LibgenStore(mirrors: [server.baseUrl]);
    addTearDown(() async {
      store.close();
      await server.close();
    });

    final fetched = await store.fetchDownload({
      'title': 'Dune',
      'formats': 'EPUB',
      'detail_item': '${server.baseUrl}/book/123',
    }, timeout: 5);
    expect(fetched, isNotNull);
    expect(fetched!['download_url'], '${server.baseUrl}/file.epub?id=123');
    expect(linkHits, 2);

    linkHits = 0;
    final missing = await _TestServer.start((request, server) async {
      linkHits++;
      await _json(request, {'error': 'missing'}, status: 404);
    });
    final missingStore = LibgenStore(mirrors: [missing.baseUrl]);
    addTearDown(() async {
      missingStore.close();
      await missing.close();
    });
    expect(
      await missingStore.fetchDownload({
        'title': 'Dune',
        'formats': 'EPUB',
        'detail_item': '${missing.baseUrl}/book/123',
      }, timeout: 5),
      isNull,
    );
    expect(linkHits, 1);
  });

  test('rejects untrusted or malformed download origins and tokens', () async {
    late List<Object?> links;
    late Map<String, Object?> decryptBook;
    var linksHits = 0;
    var decryptHits = 0;
    final server = await _TestServer.start((request, server) async {
      final path = request.uri.path;
      if (path == '/api/download/links-by-id') {
        linksHits++;
        await _json(request, {
          'result': {'links': links},
        });
      } else if (path == '/api/decrypt') {
        decryptHits++;
        await _json(request, decryptBook);
      } else {
        await _json(request, {'error': 'not found'}, status: 404);
      }
    });
    final store = LibgenStore(mirrors: [server.baseUrl]);
    addTearDown(() async {
      store.close();
      await server.close();
    });

    Map<String, Object?> result({String? detail, String? origin}) => {
      'title': 'Dune',
      'formats': 'EPUB',
      'detail_item': detail ?? '${server.baseUrl}/book/123',
      '_libgen_origin': origin ?? server.baseUrl,
      'cover_url': '',
      'downloads': <String, String>{},
    };

    links = ['${server.baseUrl}/?l=token'];
    decryptBook = {
      'id': '123',
      'downloadLink': './api/download?id=123',
      'imageLink': 'https://evil.example/cover.jpg',
    };

    // Detail item must be a trusted book URL without a query.
    expect(
      await store.fetchDownload(
        result(detail: 'https://evil.example/book/123'),
      ),
      isNull,
    );
    expect(
      await store.fetchDownload(
        result(detail: '${server.baseUrl}/book/123?x=1'),
      ),
      isNull,
    );
    expect(
      await store.fetchDownload(result(detail: '${server.baseUrl}/book/abc')),
      isNull,
    );
    expect(linksHits, 0);

    // Overlong token, missing token, and untrusted landing links.
    links = [
      '${server.baseUrl}/?l=${'a' * 8193}',
      '${server.baseUrl}/landing?x=1',
      'https://evil.example/?l=token',
    ];
    expect(await store.fetchDownload(result()), isNull);
    expect(decryptHits, 0);

    // Wrong book id in decrypt response.
    links = ['${server.baseUrl}/?l=token'];
    decryptBook = {'id': '999', 'downloadLink': '/file.epub'};
    expect(await store.fetchDownload(result()), isNull);

    // Download link to an untrusted origin.
    decryptBook = {
      'id': '123',
      'downloadLink': 'https://evil.example/file.epub',
    };
    expect(await store.fetchDownload(result()), isNull);

    // Download link id mismatch.
    decryptBook = {'id': '123', 'downloadLink': '/file.epub?id=999'};
    expect(await store.fetchDownload(result()), isNull);

    // Valid link: untrusted cover is ignored, and the earlier bad links are
    // skipped instead of failing the whole resolution.
    links = ['https://evil.example/?l=token', '${server.baseUrl}/?l=good'];
    decryptBook = {
      'id': '123',
      'downloadLink': './api/download?id=123',
      'imageLink': 'https://evil.example/cover.jpg',
    };
    final fetched = await store.fetchDownload(result());
    expect(fetched, isNotNull);
    expect(fetched!['download_url'], '${server.baseUrl}/api/download?id=123');
    expect(fetched['cover_url'], '');
  });
}
