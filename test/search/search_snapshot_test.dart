import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:otzaria/data/data_providers/file_system_data_provider.dart';
import 'package:otzaria/data/data_providers/tantivy_data_provider.dart';
import 'package:otzaria/data/repository/data_repository.dart';
import 'package:otzaria/library/models/library.dart';
import 'package:otzaria/models/books.dart';
import 'package:otzaria/search/bloc/search_bloc.dart';
import 'package:otzaria/search/bloc/search_event.dart';
import 'package:otzaria/search/models/search_configuration.dart';
import 'package:otzaria/search/models/search_engine_types.dart';
import 'package:otzaria/search/models/search_result_list.dart';
import 'package:otzaria/search/search_engine_gateway.dart';
import 'package:otzaria/search/search_repository.dart';
import 'package:otzaria/search/seforim/seforim_backend.dart';
import 'package:otzaria/settings/engine/app_settings_store.dart';
import 'package:otzaria_search/seforim_db.dart' show SearchEndedError;

import '../helpers/memory_settings_cache.dart';
import '../support/recording_search_engine.dart';
import '../support/result_lists.dart';
import '../support/search_engine_test_init.dart';

/// רשימה שהאינדקס שלה השתנה או שנעצרה: החיפוש רץ שוב מעצמו, והמשתמש נשאר
/// במקומו גם כשההרצה החוזרת נכשלת.
Future<void> main() async {
  TestWidgetsFlutterBinding.ensureInitialized();
  final ready = await tryInitSearchEngine();

  group('הרצה חוזרת אוטומטית', () {
    late _SnapshotEngine engine;
    late _CountingIndex index;
    late TantivyDataProvider previousIndex;
    late SearchBloc search;

    setUpAll(() async {
      await Settings.init(cacheProvider: MemorySettingsCache());
      // Install the file-system fake before DataRepository captures its source;
      // neither production singleton should start catalogue or index I/O here.
      FileSystemData.instance = _SnapshotFileSystem();
    });

    setUp(() {
      engine = _SnapshotEngine();
      previousIndex = TantivyDataProvider.instance;
      TantivyDataProvider.instance = index = _CountingIndex();
      DataRepository.instance.library = Future.value(
        Library(categories: [])
          ..books.add(TextBook(id: 1, title: 'ספר', categoryPath: '/scope')),
      );
    });
    tearDown(() async {
      final closed = search.close();
      for (final call in engine.searches) {
        await call.controller.close();
      }
      for (final count in index.counts) {
        if (!count.isCompleted) count.complete({});
      }
      await closed;
      TantivyDataProvider.instance = previousIndex;
      DataRepository.instance.invalidateLibraryCache();
    });

    void create([
      SearchConfiguration configuration = const SearchConfiguration(),
    ]) => search = SearchBloc(
      repository: SearchRepository(engineProvider: () async => engine),
      initialConfiguration: configuration,
    );

    /// מסיים את החיפוש ה-[number] עם [count] שורות `[name]-0`, `[name]-1`...
    Future<void> finish(int number, String name, {int count = 300}) async {
      final call = engine.searches[number];
      call.controller.add(
        ScriptedUpdate(
          results: _rows(name, count),
          groupCount: call.request.grouping == null ? null : count,
          bookCounts: {'id:1': count},
        ),
      );
      await call.controller.close();
      await _until(() => !search.state.isLoading);
    }

    Future<void> searched(int count) =>
        _until(() => engine.searches.length == count);

    test('אינדקס שהשתנה: רשימה חדשה באותו מקום, והישנה מוצגת עד אז', () async {
      create();
      search.add(UpdateSearchQuery('שלום'));
      await searched(1);
      await finish(0, 'ישן');
      search.add(const ShowResultRows(100, 110));
      await _until(() => search.state.results[105] != null);
      expect(engine.searches, hasLength(1), reason: 'גלילה אינה חיפוש');

      engine.snapshot = 'two';
      search.add(const ShowResultRows(200, 210));
      await searched(2);
      expect(search.state.isLoading, isTrue);
      expect(search.state.results, hasLength(300));
      expect(search.state.results[105]?.text, 'ישן-105');
      expect(search.state.totalResults, 300);

      engine.searches.last.controller.add(
        ScriptedUpdate(results: _rows('חדש', 10)),
      );
      await pumpEventQueue();
      expect(search.state.results, hasLength(300), reason: 'עוד לא שלמה');

      engine.searches.last.controller.add(
        ScriptedUpdate(results: _rows('חדש', 390)),
      );
      await engine.searches.last.controller.close();
      await _until(() => !search.state.isLoading);
      expect(search.state.results, hasLength(400));
      for (var row = 200; row < 210; row++) {
        expect(search.state.results[row]?.text, startsWith('חדש-'));
      }
      expect(search.state.results.first, isNull);
      expect(search.state.errorMessage, isNull);
    });

    test('כל האפשרויות נשמרות, ואינדקס שממשיך להשתנות אינו לולאה', () async {
      const configuration = SearchConfiguration(
        distance: 4,
        sortBy: ResultsOrder.catalogue,
        anyOrder: true,
        wordMatchMode: WordMatchMode.atLeast,
        wordMatchCount: 2,
        resultGrouping: ResultGroupingMode.sameSection,
      );
      create(configuration);
      search.add(
        UpdateSearchQuery(
          'אור עולם',
          negativeQuery: 'חשך',
          customSpacing: {'0-1': '3'},
          alternativeWords: {
            0: ['אורה'],
          },
          searchOptions: {
            'אור_0': {'קידומות': true},
          },
          negativeCustomSpacing: {'0-1': '2'},
          negativeAlternativeWords: {
            0: ['חושך'],
          },
          negativeSearchOptions: {
            'חשך_0': {'סיומות': true},
          },
        ),
      );
      await searched(1);
      await finish(0, 'ישן');
      final original = engine.searches.first.request;

      engine.snapshot = 'two';
      search.add(const ShowResultRows(100, 110));
      await searched(2);
      final again = engine.searches.last.request;
      expect(_inputs(again), _inputs(original));
      expect(again.cancelRequestId, isNot(original.cancelRequestId));
      expect(engine.cancelled, contains(original.cancelRequestId));
      expect(search.state.configuration, configuration);

      // האינדקס השתנה גם בזמן ההרצה החוזרת: חיפוש נוסף רק בגלילה אל שורות
      // שאינן טעונות, ואחד לכל גלילה.
      engine.snapshot = 'three';
      await finish(1, 'חדש');
      search.add(const ShowResultRows(100, 110));
      await pumpEventQueue(times: 50);
      expect(engine.searches, hasLength(2));
      search.add(const ShowResultRows(200, 210));
      await searched(3);
      await finish(2, 'שלישי');
      await pumpEventQueue(times: 50);
      expect(engine.searches, hasLength(3));
      expect(search.state.results[205]?.text, 'שלישי-205');
    });

    test('רשימה שנעצרה (SearchEndedError) מוחלפת באותו מקום', () async {
      create();
      search.add(UpdateSearchQuery('שלום'));
      await searched(1);
      await finish(0, 'ישן');
      engine.searches.first.ended = true;
      search.add(const ShowResultRows(150, 160));
      await searched(2);
      expect(search.state.results.first?.text, 'ישן-0');
      await finish(1, 'חדש');
      expect(search.state.results[155]?.text, 'חדש-155');
      expect(search.state.errorMessage, isNull);
    });

    test(
      'הרצה חוזרת שנכשלה: השורות נשארות, והיא רצה כשהספרייה נפתחת',
      () async {
        create();
        search.add(UpdateSearchQuery('שלום'));
        await searched(1);
        await finish(0, 'ישן');
        await _until(() => search.state.facetCounts['/scope'] == 300);
        engine.snapshot = 'two';
        search.add(const ShowResultRows(150, 160));
        await searched(2);
        engine.searches.last.controller.addError(StateError('held'));
        await _until(() => !search.state.isLoading);

        void expectKept() {
          expect(search.state.errorMessage, isNull);
          expect(search.state.results, hasLength(300));
          expect(search.state.results.first?.text, 'ישן-0');
          expect(search.state.totalResults, 300);
          expect(search.state.facetCounts['/scope'], 300);
        }

        expectKept();
        // בנייה מחדש של אותם כרטיסים אינה ניסיון נוסף.
        search.add(const ShowResultRows(150, 160));
        await pumpEventQueue(times: 50);
        expect(engine.searches, hasLength(2));

        SeforimBackend.instance.opened.value++;
        await searched(3);
        expectKept();
        await finish(2, 'חדש');
        expect(search.state.results[155]?.text, 'חדש-155');

        SeforimBackend.instance.opened.value++;
        await pumpEventQueue(times: 50);
        expect(engine.searches, hasLength(3));
      },
    );

    test('גם ההרצה החוזרת נעצרה: השורות נשארות, בלי חיפוש שלישי', () async {
      create();
      search.add(UpdateSearchQuery('שלום'));
      await searched(1);
      await finish(0, 'ישן');
      engine.searches.first.ended = true;
      search.add(const ShowResultRows(150, 160));
      await searched(2);
      engine.searches.last.ended = true;
      await finish(1, 'חדש');
      await pumpEventQueue(times: 50);
      expect(engine.searches, hasLength(2));
      expect(search.state.errorMessage, isNull);
      expect(search.state.results.first?.text, 'ישן-0');
    });

    test('עץ הסינון נשאר עד הספירות החדשות, וספירה ישנה אינה חוזרת', () async {
      create(
        const SearchConfiguration(
          currentFacets: ['/scope/id:1'],
          searchScopeFacets: ['/scope'],
        ),
      );
      search.add(UpdateSearchQuery('שלום'));
      await _until(
        () => engine.searches.length == 1 && index.counts.length == 1,
      );
      index.counts.first.complete({'id:1': 9});
      await _until(() => search.state.facetCounts['/scope'] == 9);
      final cachedSignature = search.facetCountsSignatureForTesting;
      expect(cachedSignature, isNotNull);
      await finish(0, 'ישן');

      engine.snapshot = 'two';
      search.add(const ShowResultRows(100, 110));
      await _until(
        () => engine.searches.length == 2 && index.counts.length == 2,
      );
      expect(search.state.facetCounts['/scope'], 9);
      expect(search.facetCountsSignatureForTesting, isNull);
      search.add(
        ReplaceFacetCounts(
          {'/scope': 99},
          requestId: 1,
          signature: cachedSignature!,
        ),
      );
      await pumpEventQueue();
      expect(search.state.facetCounts['/scope'], 9);
      index.counts.last.complete({'id:1': 2});
      await finish(1, 'חדש', count: 2);
      await _until(() => search.state.facetCounts['/scope'] == 2);
    });

    test('שאילתה חדשה גוברת על בדיקת אינדקס וקריאת שורות ישנות', () async {
      create();
      search.add(UpdateSearchQuery('ישן'));
      await searched(1);
      await finish(0, 'ישן');
      final checked = engine.nextSnapshot = Completer<String>();
      search.add(const ShowResultRows(100, 110));
      await pumpEventQueue();
      search.add(UpdateSearchQuery('חדש'));
      await searched(2);
      checked.complete('two');
      engine.searches.last.controller.add(
        ScriptedUpdate(results: _rows('חדש', 1)),
      );
      await _until(() => search.state.results.length == 1);
      await pumpEventQueue(times: 50);
      expect(engine.searches, hasLength(2));
      expect(search.state.searchQuery, 'חדש');
      expect(search.state.results.single?.text, 'חדש-0');
      expect(search.state.isLoading, isTrue);
    });
  }, skip: ready ? false : searchEngineSkipReason);
}

Future<void> _until(bool Function() predicate) async {
  for (var i = 0; i < 100 && !predicate(); i++) {
    await pumpEventQueue();
  }
  expect(predicate(), isTrue);
}

List<SearchResult> _rows(String name, int count) => [
  for (var i = 0; i < count; i++)
    SearchResult(
      id: BigInt.from(i),
      title: 'ספר',
      reference: 'שורה',
      text: '$name-$i',
      segment: BigInt.from(i),
      isPdf: false,
      filePath: 'id:1',
      mergedCount: 1,
      merged: const [],
      textStatus: TextStatus.ok,
      continuesToNextLine: false,
    ),
];

List<Object?> _inputs(SearchEngineRequest r) => [
  r.query,
  r.facets,
  r.limit,
  r.order,
  r.searchMode,
  r.distance,
  r.negativeQuery,
  r.negativeDistance,
  r.scope,
  r.negativeScope,
  r.wordMatchMode,
  r.wordMatchCount,
  r.customSpacing,
  r.negativeCustomSpacing,
  r.alternativeWords,
  r.negativeAlternativeWords,
  r.searchOptions,
  r.negativeSearchOptions,
  r.matchNikud,
  r.matchTaamim,
  r.grouping,
  r.anyOrder,
];

class _SearchCall {
  _SearchCall(this.request);

  final SearchEngineRequest request;
  final controller = StreamController<ScriptedUpdate>();
  bool ended = false;
}

class _SnapshotEngine extends RecordingSearchEngine
    implements SearchSnapshotEngineOperations {
  String snapshot = 'one';
  Completer<String>? nextSnapshot;
  final searches = <_SearchCall>[];
  final cancelled = <int>[];

  @override
  Future<String> searchSnapshot() {
    final pending = nextSnapshot;
    nextSnapshot = null;
    return pending?.future ?? Future.value(snapshot);
  }

  @override
  Stream<SearchResultList> search(SearchEngineRequest request) {
    final call = _SearchCall(request);
    searches.add(call);
    return listsFromUpdates(
      call.controller.stream,
      snapshot: snapshot,
      onRows: (_, _) {
        if (call.ended) throw SearchEndedError('the search ended');
      },
    );
  }

  @override
  Future<void> cancelLexicalSearch(int requestId) async =>
      cancelled.add(requestId);
}

class _SnapshotFileSystem extends Fake implements FileSystemData {
  @override
  Future<Library> getLibrary({bool sharePendingReaderMetadata = false}) async =>
      Library(categories: []);
}

class _CountingIndex extends Fake implements TantivyDataProvider {
  final counts = <Completer<Map<String, int>>>[];

  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName == #countByBook) {
      final count = Completer<Map<String, int>>();
      counts.add(count);
      return count.future;
    }
    return super.noSuchMethod(invocation);
  }
}
