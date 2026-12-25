import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:otzaria/data/data_providers/file_system_data_provider.dart';
import 'package:otzaria/data/repository/data_repository.dart';
import 'package:otzaria/data/sqlite/sqlite3_api.dart' as sqlite3;
import 'package:otzaria/library/models/library.dart';
import 'package:otzaria/models/books.dart';
import 'package:otzaria/search/bloc/search_bloc.dart';
import 'package:otzaria/search/bloc/search_event.dart';
import 'package:otzaria/search/models/search_configuration.dart';
import 'package:otzaria/search/models/search_engine_types.dart';
import 'package:otzaria/search/search_repository.dart';
import 'package:otzaria/search/seforim/app_seforim_db.dart';
import 'package:otzaria/search/seforim/seforim_backend.dart';
import 'package:otzaria/settings/engine/app_settings_store.dart';
import 'package:otzaria_search/seforim_db.dart';

import '../../helpers/memory_settings_cache.dart';
import '../../support/search_engine_test_init.dart';

const _books = 3, _lines = 100;
const _userFile = '/books/personal.txt';

/// The app's search operations on a real library: a small seforim.db, its
/// index and a user index, as the backend holds them.
Future<void> main() async {
  TestWidgetsFlutterBinding.ensureInitialized();
  final ready = await tryInitSearchEngine();

  group('the held result list', () {
    late Directory dir;
    late SeforimLibrary lib;
    final backend = SeforimBackend.instance;

    setUpAll(() async {
      await Settings.init(cacheProvider: MemorySettingsCache());
      // before DataRepository captures it: no catalogue I/O here
      FileSystemData.instance = _NoFiles();
    });

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('result-list-');
      final path = '${dir.path}/seforim.db', index = '${dir.path}/library';
      _createDb(path);
      await SeforimLibrary.buildOrUpdateIndex(
        appSeforimOpener(path),
        index,
        options: SeforimBackend.indexOptions,
      ).drain<void>();
      lib = await SeforimLibrary.open(
        index,
        source: SeforimSqlDb(path, openAppSeforimConnection),
        opener: appSeforimOpener(path),
        closeSource: true,
      );
      await lib.openUserIndex('${dir.path}/user', create: true);
      final books = [
        for (var id = 1; id <= _books; id++) TextBook(id: id, title: 'b$id'),
      ];
      final library = Library(categories: [])..books.addAll(books);
      DataRepository.instance.library = Future.value(library);
      backend.openForTesting(
        lib,
        BookCatalog({
          for (final book in books)
            book.id!: CatalogBook(book, 'id:${book.id}', const ['/c']),
        }),
      );
    });
    tearDown(() async {
      await backend.close();
      DataRepository.instance.invalidateLibraryCache();
      try {
        await dir.delete(recursive: true);
      } on FileSystemException {
        // Windows may still hold the index files briefly.
      }
    });

    Future<void> putUserBook(String word, int lines) async {
      final writer = await backend.indexWriter();
      await writer.addTextBookBytes(
        title: 'personal',
        topics: '',
        filePath: _userFile,
        text: utf8.encode(
          [for (var i = 0; i < lines; i++) 'אור $word $i'].join('\n'),
        ),
        textStorage: TextStorage.inIndex,
      );
      await writer.commit();
    }

    const request = SearchEngineRequest(
      query: 'אור',
      facets: ['/'],
      order: ResultsOrder.catalogue,
    );

    test('one engine search: rows, counts, regrouping and paging', () async {
      final engine = await backend.operations();
      final list = await engine.search(request).last;
      expect(list.complete, isTrue);
      expect((list.length, list.hitCount), (_books * _lines, _books * _lines));
      expect(list.groupCount, isNull);
      expect(list.bookCounts, {
        for (var id = 1; id <= _books; id++) 'id:$id': _lines,
      });

      final rows = await list.rows(_lines, 2);
      expect([for (final r in rows) r.filePath], ['id:2', 'id:2']);
      expect([for (final r in rows) r.segment.toInt()], [0, 1]);
      expect([for (final r in rows) r.title], ['b2', 'b2']);
      expect(rows.first.text, contains('<mark>אור</mark>'));
      expect(await list.rows(_books * _lines - 1, 10), hasLength(1));

      final sections = await engine
          .search(request.copyWith(grouping: ResultGrouping.sameSection))
          .last;
      expect((sections.length, sections.groupCount), (30, 30));
      expect(sections.hitCount, _books * _lines);
      expect((await sections.rows(0, 1)).single.mergedCount, 10);
      final texts = await engine
          .search(request.copyWith(grouping: ResultGrouping.identicalText))
          .last;
      expect(texts.length, _lines);
      expect((await texts.rows(0, 1)).single.mergedCount, _books);

      expect(await engine.countByBook(request), list.bookCounts);
      expect(lib.engineSearches, 1);
    });

    test('a personal book updated under a shown list', () async {
      await putUserBook('ישן', 300);
      final repository = SearchRepository(engineProvider: backend.operations);
      final bloc = SearchBloc(
        repository: repository,
        initialConfiguration: const SearchConfiguration(
          searchMode: SearchMode.exact,
          sortBy: ResultsOrder.catalogue,
        ),
      );
      addTearDown(bloc.close);
      Future<void> settled(int length) => _until(
        () => !bloc.state.isLoading && bloc.state.results.length == length,
      );

      bloc.add(UpdateSearchQuery('אור'));
      await settled(600);
      expect(bloc.state.errorMessage, isNull);
      expect(lib.engineSearches, 1);

      await putUserBook('חדש', 200);
      bloc.add(const ShowResultRows(490, 500));
      await settled(500);
      expect(lib.engineSearches, 2);
      expect(bloc.state.totalResults, 500);
      for (final row in bloc.state.loadedResults) {
        expect(row.text, contains('<mark>'));
        expect(row.text, isNot(contains('ישן')));
      }
      expect(
        bloc.state.loadedResults.any((row) => row.text.contains('חדש')),
        isTrue,
      );

      // unchanged since: scrolling runs no search
      bloc.add(const ShowResultRows(0, 10));
      await _until(() => bloc.state.results.first != null);
      expect(lib.engineSearches, 2);
    });
  }, skip: ready ? false : searchEngineSkipReason);
}

/// Waits in real time: the engine answers from its own isolate.
Future<void> _until(bool Function() predicate) async {
  final clock = Stopwatch()..start();
  while (!predicate() && clock.elapsed < const Duration(seconds: 20)) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  expect(predicate(), isTrue);
}

/// Three books with the same 100 lines, ten lines a section. A line has the 12
/// letters below which identical lines are not merged.
void _createDb(String path) {
  final db = sqlite3.sqlite3.open(path);
  for (final table in [
    'category (id INTEGER PRIMARY KEY, parentId INTEGER, title TEXT, '
        'level INTEGER, orderIndex INTEGER)',
    'book (id INTEGER PRIMARY KEY, categoryId INTEGER, title TEXT, '
        'orderIndex INTEGER, contentHash INTEGER)',
    'line (id INTEGER PRIMARY KEY, bookId INTEGER, lineIndex INTEGER, '
        'content, heRef TEXT, tocEntryId INTEGER)',
    'line_note (lineId INTEGER NOT NULL, noteIndex INTEGER NOT NULL, '
        'charPos INTEGER, hasMarker INTEGER, body, '
        'PRIMARY KEY (lineId, noteIndex)) WITHOUT ROWID',
  ]) {
    db.execute('CREATE TABLE $table');
  }
  db.execute("INSERT INTO category VALUES (1, NULL, 'c', 0, 1)");
  db.execute('BEGIN');
  for (var book = 1; book <= _books; book++) {
    db.execute("INSERT INTO book VALUES ($book, 1, 'b$book', $book, $book)");
    for (var i = 0; i < _lines; i++) {
      db.execute(
        'INSERT INTO line VALUES (${(book - 1) * _lines + i + 1}, $book, $i, '
        "'אור גדול מאוד בכל הארץ $i', 'ref $book:$i', ${book * 100 + i ~/ 10})",
      );
    }
  }
  db.execute('COMMIT');
  db.close();
}

class _NoFiles extends Fake implements FileSystemData {
  @override
  Future<Library> getLibrary({bool sharePendingReaderMetadata = false}) async =>
      Library(categories: []);
}
