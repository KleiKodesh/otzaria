import 'package:flutter_test/flutter_test.dart';
import 'package:otzaria/data/data_providers/file_system_data_provider.dart';
import 'package:otzaria/data/repository/data_repository.dart';
import 'package:otzaria/library/models/library.dart';
import 'package:otzaria/models/books.dart';
import 'package:otzaria/search/bloc/search_bloc.dart';
import 'package:otzaria/search/bloc/search_event.dart';
import 'package:otzaria/search/models/search_configuration.dart';
import 'package:otzaria/settings/engine/app_settings_store.dart';
import 'package:otzaria/search/models/search_engine_types.dart';

import '../test_helpers/memory_cache_provider.dart';
import 'search_results_export_test_support.dart';

import '../support/result_lists.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    await Settings.init(cacheProvider: MemoryCacheProvider());
    FileSystemData.instance = _FileSystem();
  });

  late ExportTestRepository repository;
  late SearchBloc search;

  setUp(() {
    repository = ExportTestRepository(
      (page) async => page.request.facets.contains('/הלכה/id:1')
          ? [exportResult(1)]
          : List.generate(5, exportResult),
      shown: true,
    );
    DataRepository.instance.library = Future.value(
      Library(categories: [])
        ..books.addAll([
          TextBook(id: 1, title: 'ספר 1', categoryPath: 'הלכה'),
          TextBook(id: 2, title: 'ספר 2', categoryPath: 'אגדה'),
        ]),
    );
  });

  tearDown(() async {
    final closing = search.close();
    for (final stream in repository.streams) {
      await stream.close();
    }
    await closing;
    DataRepository.instance.invalidateLibraryCache();
  });

  Future<void> finish({
    int total = 5,
    int? groups,
    List<SearchResult>? results,
  }) async {
    repository.streams.last.add(
      ScriptedUpdate(
        totalCount: total,
        groupCount: groups,
        results: results ?? [exportResult(1)],
        bookCounts: const {'id:1': 1, 'id:2': 1},
      ),
    );
    await repository.streams.last.close();
    await _until(() => !search.state.isLoading);
  }

  test(
    'צילום החיפוש המוצג גובר על אפשרויות שטרם הופעלו ועל חיפוש חדש',
    () async {
      final facets = ['/original'];
      search = SearchBloc(
        repository: repository,
        initialConfiguration: SearchConfiguration(
          currentFacets: facets,
          searchScopeFacets: facets,
          distance: 4,
          resultGrouping: ResultGroupingMode.identicalText,
        ),
      );
      final alternatives = <int, List<String>>{
        0: ['אורה'],
      };
      final options = <String, Map<String, bool>>{
        'אור_0': {'קידומות': true},
      };
      final spacing = {'0-1': '2'};
      search.add(
        UpdateSearchQuery(
          'אור עולם',
          negativeQuery: 'חושך',
          alternativeWords: alternatives,
          searchOptions: options,
          customSpacing: spacing,
        ),
      );
      await _until(() => repository.streams.isNotEmpty);
      expect(search.canExportResults, isFalse);
      await finish(groups: 1);
      expect(search.canExportResults, isTrue);
      expect(search.state.displayTotal, 1);

      alternatives[0]!.add('אחר');
      options['אור_0']!['קידומות'] = false;
      spacing['0-1'] = '99';
      facets[0] = '/mutated';
      search.add(SetFacetsWithoutSearch(['/future']));
      search.add(UpdateDistanceWithoutSearch(8));
      await _until(() => search.state.distance == 8);
      final export = search.createResultsExport(
        formatResult: (r) async => r.text,
      )!;
      addTearDown(export.close);

      search.add(UpdateSearchQuery('חדש'));
      await _until(() => repository.streams.length == 2);
      expect(search.canExportResults, isFalse);
      await export.load();
      final page = repository.exports.single;
      expect(export.query, 'אור עולם');
      expect(export.total, 5, reason: 'סופרים מופעים ולא את כרטיס הקבוצה');
      expect(export.state.collected, 5);
      expect(page.query, 'אור עולם');
      expect(page.negativeQuery, 'חושך');
      expect(page.facets, ['/original']);
      expect(page.distance, 4);
      expect(page.alternativeWords, {
        0: ['אורה'],
      });
      expect(page.searchOptions, {
        'אור_0': {'קידומות': true},
      });
      expect(page.customSpacing, {'0-1': '2'});
      expect(page.grouping, isNull);
      expect(
        page.cancelRequestId,
        isNot(repository.initialRequests.first.cancelRequestId),
      );
      expect(search.state.searchQuery, 'חדש');
    },
  );

  test('לחיצה על קטגוריה מריצה חיפוש בה, והייצוא לפיו', () async {
    search = SearchBloc(repository: repository);
    search.add(UpdateSearchQuery('שלום'));
    await _until(() => repository.streams.isNotEmpty);
    await finish(total: 2, results: [exportResult(1), exportResult(2)]);
    await _until(() => search.state.facetCounts.isNotEmpty);
    search.add(SetFacet('/הלכה/id:1'));
    await _until(() => repository.streams.length == 2);
    await finish(total: 1);
    expect(repository.initialRequests.last.facets, ['/הלכה/id:1']);

    final export = search.createResultsExport(
      formatResult: (r) async => r.text,
    )!;
    addTearDown(export.close);
    expect(export.total, 1);
    await export.load();
    expect(repository.exports.single.facets, ['/הלכה/id:1']);
    expect(export.state.isPartial, isFalse);
  });

  test('מופעים שנאספו לפני ספירה סופית אינם ניתנים לייצוא', () async {
    search = SearchBloc(repository: repository);
    search.add(UpdateSearchQuery('שלום'));
    await _until(() => repository.streams.isNotEmpty);
    repository.streams.single.add(ScriptedUpdate(results: [exportResult(1)]));
    await _until(() => search.state.results.isNotEmpty);
    await pumpEventQueue();

    expect(search.state.results, hasLength(1));
    expect(search.canExportResults, isFalse);
  });

  test('אין ייצוא לפני ספירה סופית, בלי snapshot או אחרי איפוס', () async {
    search = SearchBloc(repository: repository);
    expect(search.canExportResults, isFalse);
    expect(
      search.createResultsExport(formatResult: (r) async => r.text),
      isNull,
    );
    repository.snapshot = null;
    search.add(UpdateSearchQuery('שלום'));
    await _until(() => repository.streams.isNotEmpty);
    await finish();
    expect(search.canExportResults, isFalse);
    expect(
      search.createResultsExport(formatResult: (r) async => r.text),
      isNull,
    );

    repository.snapshot = 'index-one';
    search.add(UpdateSearchQuery('שני'));
    await _until(() => repository.streams.length == 2);
    await finish();
    expect(search.canExportResults, isTrue);
    search.add(ResetSearch());
    await _until(() => search.state.results.isEmpty);
    expect(search.canExportResults, isFalse);
  });
}

Future<void> _until(bool Function() predicate) async {
  for (var i = 0; i < 100 && !predicate(); i++) {
    await pumpEventQueue();
  }
  expect(predicate(), isTrue);
}

class _FileSystem extends Fake implements FileSystemData {
  @override
  Future<Library> getLibrary({bool sharePendingReaderMetadata = false}) async =>
      Library(categories: []);
}
