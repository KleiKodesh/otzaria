import 'package:bloc_test/bloc_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:otzaria/data/repository/data_repository.dart';
import 'package:otzaria/library/models/library.dart';
import 'package:otzaria/models/books.dart';
import 'package:otzaria/search/bloc/search_bloc.dart';
import 'package:otzaria/search/bloc/search_event.dart';
import 'package:otzaria/search/bloc/search_state.dart';
import 'package:otzaria/search/models/search_configuration.dart';
import 'package:otzaria/search/models/search_engine_types.dart';
import 'package:otzaria/search/models/search_result_list.dart';
import 'package:otzaria/search/search_repository.dart';
import 'package:otzaria/settings/engine/app_settings_store.dart';

import '../support/result_lists.dart';
import '../support/search_engine_test_init.dart';
import '../test_helpers/memory_cache_provider.dart';

/// לחיצה בעץ סינון התוצאות מריצה חיפוש אחד בבחירה החדשה, בלי לספור שוב את
/// ההיקף המלא שהעץ כבר נבנה ממנו.
Future<void> main() async {
  final engineReady = await tryInitSearchEngine();

  TestWidgetsFlutterBinding.ensureInitialized();

  const query = 'שיעור הילוך מיל';
  const dorFacet = '/הלכה/מחברי זמננו/id:5869';
  const beitShearimFacet = '/שו״ת/אחרונים/id:6234';
  const treeCounts = {'/': 2, dorFacet: 1, beitShearimFacet: 1};

  setUpAll(() async {
    await Settings.init(cacheProvider: MemoryCacheProvider());
  });

  setUp(() {
    DataRepository.instance.library = Future.value(
      Library(categories: const [])
        ..books.addAll([
          TextBook(
            id: 5869,
            title: 'דור המלקטים על אורח חיים',
            categoryPath: 'הלכה, מחברי זמננו',
          ),
          TextBook(
            id: 6234,
            title: 'בית שערים אורח חיים',
            categoryPath: 'שו״ת, אחרונים',
          ),
        ]),
    );
  });

  SearchState shown({
    List<String> currentFacets = const ['/'],
    List<String> scopeFacets = const ['/'],
  }) => SearchState(
    searchQuery: query,
    results: [_result],
    totalResults: 1,
    configuration: SearchConfiguration(
      currentFacets: currentFacets,
      searchScopeFacets: scopeFacets,
    ),
  );

  /// העץ נבנה על החיפוש הנוכחי (ספירות וחתימה), ואז הלחיצה.
  Future<void> Function(SearchBloc) click(SearchEvent event) => (bloc) async {
    bloc.add(
      ReplaceFacetCounts(
        treeCounts,
        requestId: 0,
        signature: bloc.facetRecountSignatureForTesting(
          UpdateSearchQuery(query),
        ),
      ),
    );
    await pumpEventQueue();
    expect(bloc.facetCountsSignatureForTesting, isNotNull);
    bloc.add(event);
    await pumpEventQueue();
  };

  SearchBloc build() => SearchBloc(repository: _RecordingRepository());

  List<SearchEngineRequest> requestsOf(SearchBloc bloc) =>
      (bloc.repositoryForTesting as _RecordingRepository).requests;

  // blocTest אינו תומך בדילוג ישיר (skip שלו סופר states) — לכן העטיפה בקבוצה.
  group('לחיצה בעץ סינון התוצאות', () {
    blocTest<SearchBloc, SearchState>(
      'ספר בעץ: חיפוש אחד בו, וספירות העץ נשארות',
      build: build,
      seed: shown,
      act: click(SetFacet(beitShearimFacet)),
      verify: (bloc) {
        expect(requestsOf(bloc).single.facets, [beitShearimFacet]);
        expect(bloc.state.currentFacets, [beitShearimFacet]);
        expect(bloc.state.searchScopeFacets, ['/']);
        expect(bloc.state.facetCounts, treeCounts);
        expect(bloc.state.facetCountsPending, isFalse);
        expect(bloc.state.results, [_result]);
        expect(bloc.state.isLoading, isFalse);
      },
    );

    blocTest<SearchBloc, SearchState>(
      'בחירת קטגוריה אחרי עצירה מריצה חיפוש',
      build: build,
      seed: () => shown().copyWith(results: [], searchStopped: true),
      act: click(SetFacet('/הלכה')),
      verify: (bloc) {
        expect(requestsOf(bloc).single.facets, ['/הלכה']);
        expect(bloc.state.searchStopped, isFalse);
        expect(bloc.state.results, [_result]);
      },
    );

    blocTest<SearchBloc, SearchState>(
      'הוספת ספר לבחירה (Ctrl+לחיצה)',
      build: build,
      seed: () => shown(currentFacets: [beitShearimFacet]),
      act: click(AddFacet(dorFacet)),
      verify: (bloc) => expect(requestsOf(bloc).single.facets, [
        beitShearimFacet,
        dorFacet,
      ]),
    );

    blocTest<SearchBloc, SearchState>(
      'הסרת ספר מבחירה מרובה',
      build: build,
      seed: () => shown(currentFacets: [dorFacet, beitShearimFacet]),
      act: click(RemoveFacet(beitShearimFacet)),
      verify: (bloc) => expect(requestsOf(bloc).single.facets, [dorFacet]),
    );

    blocTest<SearchBloc, SearchState>(
      'ביטול הסינון האחרון חוזר לכל ההיקף ולא ל"אין תוצאות"',
      // רשימת facets ריקה נקראת בחיפוש כ"אין במה לחפש", ורוקנה את התוצאות
      // בלי לפנות למנוע.
      build: build,
      seed: () => shown(currentFacets: [beitShearimFacet]),
      act: click(RemoveFacet(beitShearimFacet)),
      verify: (bloc) {
        expect(requestsOf(bloc).single.facets, ['/']);
        expect(bloc.state.results, isNotEmpty);
      },
    );

    blocTest<SearchBloc, SearchState>(
      'ביטול הסינון האחרון בחיפוש ממוקד חוזר להיקף הסריקה',
      build: build,
      seed: () => shown(
        currentFacets: [beitShearimFacet],
        scopeFacets: ['/שו״ת'],
      ),
      act: click(RemoveFacet(beitShearimFacet)),
      verify: (bloc) => expect(bloc.state.currentFacets, ['/שו״ת']),
    );
  }, skip: engineReady ? false : searchEngineSkipReason);
}

final _result = SearchResult(
  id: BigInt.one,
  title: 'בית שערים אורח חיים',
  reference: 'סימן א',
  text: 'שיעור הילוך מיל',
  segment: BigInt.one,
  isPdf: false,
  filePath: 'id:6234',
  mergedCount: 1,
  merged: const [],
  textStatus: TextStatus.ok,
  continuesToNextLine: false,
);

class _RecordingRepository extends SearchRepository {
  final requests = <SearchEngineRequest>[];

  @override
  Stream<SearchResultList> searchLists(SearchEngineRequest request) {
    requests.add(request);
    return Stream.value(
      FakeResultList([_result], bookCounts: const {'id:6234': 1}),
    );
  }
}
