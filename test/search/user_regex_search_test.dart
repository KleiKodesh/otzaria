import 'package:flutter_test/flutter_test.dart';
import 'package:otzaria/search/models/search_engine_types.dart';
import 'package:otzaria/search/search_engine_gateway.dart';
import 'package:otzaria/search/search_query_builder.dart';
import 'package:otzaria/search/search_repository.dart';
import 'package:otzaria/search/utils/user_regex_query.dart';
import 'package:otzaria/search/models/search_result_list.dart';
import 'package:otzaria_search/otzaria_search.dart'
    show SearchCancelledException;

import '../support/recording_search_engine.dart';
import '../support/search_engine_test_init.dart';
import '../support/result_lists.dart';

/// User regex (`/.../`): detection and the app's matcher on the native
/// library; routing, counts and cancellation through the app's gateway and
/// repository over a regex engine fake.
Future<void> main() async {
  final ready = await tryInitSearchEngine();
  const book = '/regex/book';
  const lines = [
    'ויאמר משה אל אהרן', // 0
    'וידבר מושה אל העם', // 1
    'כתב הרמב"ם בהלכות', // 2
    'שמע בני ישראל את הדברים', // 3
    'ספר הזכרונות', // 4
  ];

  /// The lines the app's regex matcher (book highlighting) finds.
  List<int> matching(String query) {
    final matcher = UserRegexQuery.matcher(query)!;
    return [
      for (var i = 0; i < lines.length; i++)
        if (matcher.findMatches(lines[i]).isNotEmpty) i,
    ];
  }

  group('זיהוי `/…/`', () {
    test('רק עטיפה שהמנוע מקבל היא רג\'קס', () {
      expect(UserRegexQuery.plan('/מש.ה/')?.kind, UserRegexKind.singleWord);
      expect(
        UserRegexQuery.plan(' /שמע .* ישראל/ ')?.kind,
        UserRegexKind.crossSpace,
      );
      // עוגן בקצה הופך גם מילה בודדת לתבנית שורה.
      expect(UserRegexQuery.plan('/^ספר/')?.kind, UserRegexKind.crossSpace);
      for (final raw in [
        '/^\$/',
        'מש.ה',
        '/(/',
        '/שמע',
        '//',
        '/   /',
        '/תורה/ /משה/',
        '/תורה /משה/',
      ]) {
        expect(UserRegexQuery.plan(raw), isNull, reason: raw);
        expect(UserRegexQuery.matcher(raw), isNull, reason: raw);
      }
    });

    test('engineQuery: רג\'קס נשאר כפי שהוקלד, רג\'קס פסול מנוקה', () {
      expect(SearchQueryBuilder.engineQuery(' /מש.ה|אהרן/ '), '/מש.ה|אהרן/');
      expect(
        SearchQueryBuilder.engineQuery('/(/'),
        SearchQueryBuilder.sanitizeQuery('/(/'),
      );
      expect(
        SearchQueryBuilder.engineQuery('/תורה/ /משה/'),
        SearchQueryBuilder.sanitizeQuery('/תורה/ /משה/'),
      );
      expect(
        SearchQueryBuilder.engineQuery('משה־רבנו'),
        SearchQueryBuilder.sanitizeQuery('משה־רבנו'),
      );
    });
  }, skip: ready ? false : searchEngineSkipReason);

  group('חיפוש `/…/` בספרייה', () {
    test('מילה: התבנית מותאמת למילים שלמות', () {
      expect(matching('/מו?שה/'), [0, 1]);
    });

    test('בלי גרשיים מוצא את הכתיב בגרשיים', () {
      expect(matching('/הרמבם/'), [2]);
    });

    test('חוצה-רווחים נסרק בשורות', () {
      expect(matching('/שמע .* ישראל/'), [3]);
    });

    test('^ ו-\$ מעגנים לתחילת השורה ולסופה', () {
      expect(matching('/^ספר/'), [4]);
      expect(matching('/ישראל\$/'), isEmpty);
      expect(matching('/בהלכות\$/'), [2]);
    });
  }, skip: ready ? false : searchEngineSkipReason);

  group('routing through the gateway', () {
    late _RegexEngine engine;
    late SearchRepository repository;

    setUp(() {
      engine = _RegexEngine();
      repository = SearchRepository(engineProvider: () async => engine);
    });

    test('a regex query reaches the engine as typed', () async {
      const request = SearchEngineRequest(
        query: '/a b/',
        facets: [book],
        limit: 20,
      );
      final results = await repository.searchTexts(request);
      expect(results.map((r) => r.text), ['a b']);
      expect(engine.requests.single, same(request));
      expect(engine.primed, isEmpty, reason: 'the book highlights it itself');
    });

    test('the complete list carries the count and per-book count', () async {
      final list = await repository
          .searchLists(
            const SearchEngineRequest(query: '/a b/', facets: [book]),
          )
          .last;
      expect(list.complete, isTrue);
      expect(list.hitCount, 1);
      expect(list.bookCounts, {'id:1': 1});
      expect(
        await const SearchEngineGateway().countByBook(
          engine,
          const SearchEngineRequest(query: '/a b/', facets: [book]),
        ),
        {'id:1': 1},
      );
    });

    test('a cancelled regex: the count fails and the stream closes', () async {
      final id = LexicalSearchRequestIds.next();
      await repository.cancelLexicalSearch(id);
      final request = SearchEngineRequest(
        query: '/a b/',
        facets: const [book],
        limit: 20,
        cancelRequestId: id,
      );
      await expectLater(
        const SearchEngineGateway().countByBook(engine, request),
        throwsA(predicate(isSearchCancelledError)),
      );
      expect(await repository.searchLists(request).toList(), isEmpty);
      // another id is not affected
      expect(
        await repository.searchTexts(
          const SearchEngineRequest(query: '/a b/', facets: [book], limit: 20),
        ),
        hasLength(1),
      );
    });
  }, skip: ready ? false : searchEngineSkipReason);
}

/// A regex engine fake: one hit; a cancelled id ends the search with no list
/// and fails counts, as the seforim engine does.
class _RegexEngine extends RecordingSearchEngine {
  final cancelled = <int>{};
  final requests = <SearchEngineRequest>[];
  final primed = <SearchEngineRequest>[];

  bool _isCancelled(SearchEngineRequest r) {
    requests.add(r);
    return r.cancelRequestId != null && cancelled.contains(r.cancelRequestId);
  }

  @override
  Future<void> cancelLexicalSearch(int requestId) async =>
      cancelled.add(requestId);

  @override
  void primeHighlightPattern(SearchEngineRequest request) =>
      primed.add(request);

  @override
  Stream<SearchResultList> search(SearchEngineRequest r) async* {
    if (_isCancelled(r)) return;
    yield FakeResultList(
      [
        SearchResult(
          title: 'book',
          reference: 'line 3',
          text: 'a b',
          id: BigInt.from(3),
          segment: BigInt.from(3),
          isPdf: false,
          filePath: 'id:1',
          mergedCount: 1,
          merged: const [],
          textStatus: TextStatus.ok,
          continuesToNextLine: false,
        ),
      ],
      bookCounts: const {'id:1': 1},
    );
  }

  @override
  Future<Map<String, int>> countByBook(SearchEngineRequest r) async {
    if (_isCancelled(r)) throw SearchCancelledException('search cancelled');
    return const {'id:1': 1};
  }
}
