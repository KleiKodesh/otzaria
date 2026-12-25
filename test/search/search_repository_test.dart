import 'package:flutter_test/flutter_test.dart';
import 'package:otzaria/search/models/search_configuration.dart';
import 'package:otzaria/search/models/search_engine_types.dart';
import 'package:otzaria/search/models/search_result_list.dart';
import 'package:otzaria/search/search_engine_gateway.dart';
import 'package:otzaria/search/search_repository.dart';

import '../support/recording_search_engine.dart';
import '../support/result_lists.dart';

void main() {
  late _ListsEngine engine;
  late SearchRepository repository;

  setUp(() {
    engine = _ListsEngine();
    repository = SearchRepository(engineProvider: () async => engine);
  });

  test('searchTexts מעביר בקשת חיפוש מתקדם עם כל הפרמטרים', () async {
    engine.lists = [FakeResultList(_rows(1))];
    final results = await repository.searchTexts(
      const SearchEngineRequest(
        query: 'שלום עולם',
        facets: ['/תורה'],
        limit: 25,
        order: ResultsOrder.catalogue,
        searchMode: SearchMode.advanced,
        distance: 4,
        customSpacing: {'0-1': '3'},
        alternativeWords: {
          1: ['בריאה'],
        },
        searchOptions: {
          'שלום_0': {'קידומות': true},
        },
        wordMatchMode: WordMatchMode.atLeast,
        wordMatchCount: 3,
      ),
    );

    expect(results.single.text, 'שורה 0');
    final request = engine.lastRequest!;
    expect(request.query, 'שלום עולם');
    expect(request.facets, ['/תורה']);
    expect(request.limit, 25);
    expect(request.order, ResultsOrder.catalogue);
    expect(request.searchMode, SearchMode.advanced);
    expect(request.distance, 4);
    expect(request.customSpacing, {'0-1': '3'});
    expect(request.alternativeWords, {
      1: ['בריאה'],
    });
    expect(request.searchOptions, {
      'שלום_0': {'קידומות': true},
    });
    expect(request.wordMatchMode, WordMatchMode.atLeast);
    expect(request.wordMatchCount, 3);
  });

  test('searchLists מוסר את רשימות המנוע, עם הספירות באחרונה', () async {
    engine.lists = [
      FakeResultList(_rows(2), complete: false),
      FakeResultList(_rows(5), hitCount: 42, bookCounts: const {'id:1': 42}),
    ];
    final lists = await repository.searchLists(_request()).toList();
    expect(lists, engine.lists);
    expect(lists.last.hitCount, 42);
    expect(lists.last.bookCounts, {'id:1': 42});
    expect(engine.searches, 1);
  });

  test('השורות הראשונות נקראות ברגע שנמצאו, והחיפוש נעצר', () async {
    engine.lists = [
      FakeResultList(_rows(2), complete: false),
      FakeResultList(_rows(6), complete: false),
      FakeResultList(_rows(9)),
    ];
    final rows = await repository.searchTexts(_request(limit: 5));
    expect(rows, hasLength(5));
    expect(engine.lists[0].reads, isEmpty);
    expect(engine.lists[1].reads, [(0, 5)]);
    expect(engine.lists[2].reads, isEmpty);
  });

  test('קבוצות נקראות רק בסוף החיפוש, ובלי מגבלה נקראות כולן', () async {
    engine.lists = [
      FakeResultList(_rows(6), complete: false),
      FakeResultList(_rows(9), groupCount: 9),
    ];
    final groups = await repository.searchTexts(
      _request(limit: 5, grouping: ResultGrouping.identicalText),
    );
    expect(groups, hasLength(5));
    expect(engine.lists[0].reads, isEmpty);
    expect(await repository.searchTexts(_request()), hasLength(9));
  });

  test('חיפוש שהסתיים בלי רשימה שלמה מחזיר רשימה ריקה', () async {
    engine.lists = [FakeResultList(_rows(2), complete: false)];
    expect(await repository.searchTexts(_request(limit: 5)), isEmpty);
  });

  test('isCurrent משווה את תמונת האינדקס של הרשימה לנוכחית', () async {
    expect(
      await repository.isCurrent(FakeResultList(const [], snapshot: 'one')),
      isTrue,
    );
    engine.snapshot = 'two';
    expect(
      await repository.isCurrent(FakeResultList(const [], snapshot: 'one')),
      isFalse,
    );
    expect(await repository.isCurrent(FakeResultList(const [])), isTrue);
  });
}

SearchEngineRequest _request({int limit = 0, ResultGrouping? grouping}) =>
    SearchEngineRequest(
      query: 'שלום',
      facets: const ['/'],
      limit: limit,
      grouping: grouping,
    );

class _ListsEngine extends RecordingSearchEngine
    implements SearchSnapshotEngineOperations {
  List<FakeResultList> lists = const [];
  String snapshot = 'one';
  int searches = 0;

  @override
  Future<String> searchSnapshot() async => snapshot;

  @override
  Stream<SearchResultList> search(SearchEngineRequest request) async* {
    lastRequest = request;
    searches++;
    for (final list in lists) {
      yield list;
    }
  }
}

List<SearchResult> _rows(int count) => [
  for (var i = 0; i < count; i++)
    SearchResult(
      id: BigInt.from(i),
      title: 'ספר',
      reference: 'סימן',
      text: 'שורה $i',
      segment: BigInt.from(i),
      isPdf: false,
      filePath: 'id:1',
      mergedCount: 1,
      merged: const [],
      textStatus: TextStatus.ok,
      continuesToNextLine: false,
    ),
];
