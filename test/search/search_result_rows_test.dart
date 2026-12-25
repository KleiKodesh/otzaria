import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:otzaria/data/repository/data_repository.dart';
import 'package:otzaria/library/models/library.dart';
import 'package:otzaria/search/bloc/search_bloc.dart';
import 'package:otzaria/search/bloc/search_event.dart';
import 'package:otzaria/search/models/search_configuration.dart';
import 'package:otzaria/search/models/search_engine_types.dart';
import 'package:otzaria/search/models/search_result_list.dart';
import 'package:otzaria/search/search_repository.dart';
import 'package:otzaria/search/seforim/seforim_backend.dart';
import 'package:otzaria/settings/engine/app_settings_store.dart';

import '../helpers/memory_settings_cache.dart';
import '../support/result_lists.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('SearchResultRows', () {
    final all = _rows(100);
    final reads = <(int, int)>[];
    Future<List<SearchResult>> read(int from, int count) async {
      reads.add((from, count));
      return all.skip(from).take(count).toList();
    }

    setUp(reads.clear);

    test('שורה שאינה טעונה היא null, והאורך מלא', () {
      final rows = SearchResultRows(100, 10, all.sublist(10, 20));
      expect(rows, hasLength(100));
      expect(rows[9], isNull);
      expect(rows[10], same(all[10]));
      expect(rows[19], same(all[19]));
      expect(rows[20], isNull);
      expect(() => rows[100], throwsRangeError);
      expect(rows.holds(10, 20), isTrue);
      expect(rows.holds(9, 20), isFalse);
      expect(rows.withLength(200), hasLength(200));
      expect(rows.withLength(200)[10], same(all[10]));
    });

    test('הזזה קוראת רק את מה שחסר ומשחררת את הרחוק', () async {
      final rows = SearchResultRows(100, 10, all.sublist(10, 20));
      final forward = await rows.moveTo(15, 30, read);
      expect(reads, [(20, 10)]);
      expect(forward.start, 15);
      expect(forward.loaded, all.sublist(15, 30));

      reads.clear();
      final back = await rows.moveTo(5, 15, read);
      expect(reads, [(5, 5)]);
      expect(back.loaded, all.sublist(5, 15));

      reads.clear();
      final around = await rows.moveTo(5, 25, read);
      expect(reads, [(5, 5), (20, 5)]);
      expect(around.loaded, all.sublist(5, 25));

      reads.clear();
      final far = await rows.moveTo(60, 70, read);
      expect(reads, [(60, 10)]);
      expect(far.loaded, all.sublist(60, 70));
    });
  });

  group('השורות שהמסך מחזיק', () {
    late _ListsRepository repository;
    late SearchBloc bloc;

    setUpAll(() => Settings.init(cacheProvider: MemorySettingsCache()));

    setUp(() {
      DataRepository.instance.library = Future.value(Library(categories: []));
      repository = _ListsRepository();
      bloc = SearchBloc(repository: repository);
    });
    tearDown(() async {
      await bloc.close();
      for (final stream in repository.streams) {
        await stream.close();
      }
      DataRepository.instance.invalidateLibraryCache();
    });

    Future<void> searchFor(FakeResultList list) async {
      bloc.add(UpdateSearchQuery('שלום'));
      await pumpEventQueue();
      repository.streams.last.add(list);
      if (list.complete) await repository.streams.last.close();
      await pumpEventQueue();
    }

    void expectShown(int from, int to) {
      for (var row = from; row < to; row++) {
        expect(bloc.state.results[row]?.text, 'שורה $row');
      }
    }

    test('גלילה לכל אורך הרשימה: חיפוש אחד, ורק השורות שסביב המוצג', () async {
      final list = FakeResultList(_rows(1000), hitCount: 1200);
      await searchFor(list);
      expect(bloc.state.results, hasLength(1000));
      expect(bloc.state.totalResults, 1200);
      expect(bloc.state.results.last, isNull);

      for (var top = 0; top < 1000; top += 7) {
        final bottom = top + 10 < 1000 ? top + 10 : 1000;
        bloc.add(ShowResultRows(top, bottom));
        await pumpEventQueue();
        expectShown(top, bottom);
        expect(bloc.state.loadedResults.length, lessThanOrEqualTo(150));
      }
      expect(bloc.state.results.first, isNull);
      expect(repository.requests, hasLength(1));
      final readRows = list.reads.fold(0, (sum, read) => sum + read.$2);
      expect(readRows, 1000, reason: 'כל שורה נקראה פעם אחת');
    });

    test('קפיצה לסוף ובחזרה', () async {
      await searchFor(FakeResultList(_rows(5000)));
      bloc.add(const ShowResultRows(4990, 5000));
      await pumpEventQueue();
      expectShown(4990, 5000);
      expect(bloc.state.results.first, isNull);
      bloc.add(const ShowResultRows(0, 10));
      await pumpEventQueue();
      expectShown(0, 10);
      expect(repository.requests, hasLength(1));
    });

    test('גלילה ברשימה שהחיפוש שלה עוד רץ', () async {
      await searchFor(FakeResultList(_rows(500), complete: false));
      expect(bloc.state.isLoading, isTrue);
      bloc.add(const ShowResultRows(300, 310));
      await pumpEventQueue();
      expectShown(300, 310);

      repository.streams.single.add(FakeResultList(_rows(900)));
      await repository.streams.single.close();
      await pumpEventQueue();
      expect(bloc.state.isLoading, isFalse);
      expect(bloc.state.results, hasLength(900));
      expectShown(300, 310);
      expect(repository.requests, hasLength(1));
    });

    test('גלילה בזמן קריאה איטית ממשיכה אל המקום האחרון בלבד', () async {
      final gate = Completer<void>();
      final list = FakeResultList(
        _rows(5000),
        onRows: (from, _) => from == 0 ? null : gate.future,
      );
      await searchFor(list);
      for (final top in [1000, 2000, 3000]) {
        bloc.add(ShowResultRows(top, top + 10));
        await pumpEventQueue();
      }
      gate.complete();
      await pumpEventQueue();
      expectShown(3000, 3010);
      expect(list.reads.map((read) => read.$1), [0, 940, 2940]);
    });

    test(
      'קריאת שורות שנכשלה: הרשימה נשארת, והן נקראות כשהספרייה נפתחת',
      () async {
        var fail = false;
        final list = FakeResultList(
          _rows(1000),
          onRows: (_, _) {
            if (fail) throw StateError('read failed');
          },
        );
        await searchFor(list);
        fail = true;
        bloc.add(const ShowResultRows(500, 510));
        await pumpEventQueue();
        expect(bloc.state.results, hasLength(1000));
        expectShown(0, 10);
        expect(bloc.state.errorMessage, isNull);

        final reads = list.reads.length;
        fail = false;
        bloc.add(const ShowResultRows(500, 510));
        await pumpEventQueue();
        expect(list.reads, hasLength(reads), reason: 'אין ניסיונות חוזרים');

        SeforimBackend.instance.opened.value++;
        await pumpEventQueue();
        expectShown(500, 510);
        expect(repository.requests, hasLength(1));
      },
    );

    test('קבוצה שגדלה עד סוף החיפוש נקראת שוב כשהרשימה שלמה', () async {
      bloc.add(UpdateResultGrouping(ResultGroupingMode.identicalText));
      await pumpEventQueue();
      final started = repository.requests.length;
      await searchFor(
        FakeResultList(_rows(5), groupCount: 5, complete: false),
      );
      expect(bloc.state.results.first!.mergedCount, 1);
      repository.streams.last.add(
        FakeResultList(_rows(5, merged: 7), hitCount: 35, groupCount: 5),
      );
      await repository.streams.last.close();
      await pumpEventQueue();
      expect(bloc.state.results.first!.mergedCount, 7);
      expect(bloc.state.displayTotal, 5);
      expect(repository.requests, hasLength(started + 1));
    });

    test('שינוי האיחוד מבקש אותו חיפוש בדיוק, שהספרייה שמרה', () async {
      await searchFor(FakeResultList(_rows(10)));
      bloc.add(UpdateResultGrouping(ResultGroupingMode.identicalText));
      await pumpEventQueue();
      final [flat, grouped] = repository.requests;
      expect(flat.grouping, isNull);
      expect(grouped.grouping, isNotNull);
      expect(grouped.limit, flat.limit);
      expect(grouped.query, flat.query);
      expect(grouped.facets, flat.facets);
      expect(grouped.order, flat.order);
      expect(grouped.searchMode, flat.searchMode);
      expect(grouped.distance, flat.distance);
    });
  });
}

class _ListsRepository extends SearchRepository {
  final requests = <SearchEngineRequest>[];
  final streams = <StreamController<SearchResultList>>[];

  @override
  Stream<SearchResultList> searchLists(SearchEngineRequest request) {
    requests.add(request);
    final stream = StreamController<SearchResultList>();
    streams.add(stream);
    return stream.stream;
  }

  @override
  Future<bool> isCurrent(SearchResultList list) async => true;

  @override
  Future<void> cancelLexicalSearch(int requestId) async {}
}

List<SearchResult> _rows(int count, {int merged = 1}) => [
  for (var i = 0; i < count; i++)
    SearchResult(
      id: BigInt.from(i),
      title: 'ספר',
      reference: 'סימן',
      text: 'שורה $i',
      segment: BigInt.from(i),
      isPdf: false,
      filePath: 'id:1',
      mergedCount: merged,
      merged: const [],
      textStatus: TextStatus.ok,
      continuesToNextLine: false,
    ),
];
