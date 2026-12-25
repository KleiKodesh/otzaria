import 'package:flutter_test/flutter_test.dart';
import 'package:otzaria/search/models/search_engine_types.dart';
import 'package:otzaria/search/in_book_search_settings.dart';
import 'package:otzaria/search/models/search_configuration.dart';
import 'package:otzaria/search/search_repository.dart';
import 'package:otzaria/search/models/search_result_list.dart';

import '../support/recording_search_engine.dart';
import '../support/search_engine_test_init.dart';
import '../support/result_lists.dart';

/// מוצא תמיד תוצאה אחת, ורושם את המסלול (חכם או רגיל) שממנו נקרא.
class _SmartEngine extends RecordingSearchEngine {
  final smartRequests = <SearchEngineRequest>[];
  final regularRequests = <SearchEngineRequest>[];
  int searches = 0;
  Object? failure;

  @override
  Stream<SearchResultList> search(SearchEngineRequest request) {
    searches++;
    if (failure case final error?) return Stream.error(error);
    return Stream.value(FakeResultList([_hit]));
  }

  @override
  void primeSmartHighlightPattern(SearchEngineRequest request) =>
      smartRequests.add(request);

  @override
  void primeHighlightPattern(SearchEngineRequest request) =>
      regularRequests.add(request);

  static final _hit = SearchResult(
    title: 'ספר',
    reference: 'סימן',
    text: 'טוב',
    id: BigInt.one,
    segment: BigInt.one,
    isPdf: false,
    filePath: 'id:1',
    mergedCount: 1,
    merged: const [],
    textStatus: TextStatus.ok,
    continuesToNextLine: false,
  );
}

Future<void> main() async {
  final ready = await tryInitSearchEngine();
  const smart = InBookSearchSettings(
    searchMode: SearchMode.fuzzy,
    distance: 2,
    matchPolicy: SearchMatchPolicy.smart,
  );

  group('שליפה חכמה בסדר הספר', () {
    test('ציטוט מלא, חלקי וללא ציטוט מועברים למנוע עם גבול הקטלוג', () async {
      final engine = _SmartEngine();
      final repository = SearchRepository(engineProvider: () async => engine);
      for (final query in ['יקוק טוב', '"יקוק טוב"', '"יקוק טוב" ידוד']) {
        await searchBookWithEngine(
          repository,
          query: query,
          bookPath: '/book',
          limit: 5000,
          settings: smart,
        );
        final request = engine.smartRequests.last;
        expect(request.query, query);
        expect(request.facets, ['/book']);
        expect(request.order, ResultsOrder.catalogue);
        expect(request.limit, 5000);
        expect(request.distance, 2);
      }
      expect(engine.smartRequests, hasLength(3));
      expect(engine.regularRequests, isEmpty);
    });

    test('מגבלה ריקה אינה מפעילה שליפה', () async {
      final engine = _SmartEngine();
      final repository = SearchRepository(engineProvider: () async => engine);
      for (final limit in [0, -1]) {
        expect(
          await searchBookWithEngine(
            repository,
            query: 'יקוק',
            bookPath: '/book',
            limit: limit,
            settings: smart,
          ),
          isEmpty,
        );
      }
      expect(engine.searches, 0);
    });

    test('שגיאת המנוע אינה מפעילה שליפה רגילה חלופית', () async {
      final error = StateError('smart search failure');
      final engine = _SmartEngine()..failure = error;
      final repository = SearchRepository(engineProvider: () async => engine);
      await expectLater(
        searchBookWithEngine(
          repository,
          query: '"יקוק טוב" ידוד',
          bookPath: '/book',
          limit: 2,
          settings: smart,
        ),
        throwsA(same(error)),
      );
      expect(engine.searches, 1);
    });

    test('חיפוש fuzzy רגיל ממשיך במסלול הקיים', () async {
      final engine = _SmartEngine();
      await searchBookWithEngine(
        SearchRepository(engineProvider: () async => engine),
        query: '"יקוק טוב"',
        bookPath: '/book',
        limit: 2,
        settings: const InBookSearchSettings(searchMode: SearchMode.fuzzy),
      );
      expect(engine.smartRequests, isEmpty);
      expect(engine.regularRequests.single.query, '"יקוק טוב"');
      expect(engine.regularRequests.single.order, ResultsOrder.catalogue);
    });
  }, skip: ready ? false : searchEngineSkipReason);
}
