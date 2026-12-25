import 'package:flutter_test/flutter_test.dart';
import 'package:otzaria/search/models/search_configuration.dart';
import 'package:otzaria/search/models/search_engine_types.dart';
import 'package:otzaria/search/search_engine_gateway.dart';
import 'package:otzaria/search/search_repository.dart';
import 'package:otzaria/search/models/search_result_list.dart';
import 'package:otzaria_search/otzaria_search.dart'
    show SearchCancelledException;

import '../support/recording_search_engine.dart';
import '../support/result_lists.dart';

/// Lexical cancellation through the app's repository and gateway, over an
/// engine fake that behaves like the seforim engine: a cancelled id is
/// remembered (also before its search starts), a cancelled search ends with no
/// list and a cancelled count throws [SearchCancelledException].
void main() {
  const book = '/cancellation/book';
  late _CancellingEngine engine;
  late SearchRepository repository;

  setUp(() {
    engine = _CancellingEngine();
    repository = SearchRepository(engineProvider: () async => engine);
  });

  group('cancellation through the repository', () {
    for (final mode in SearchMode.values) {
      test('rows and lists carry the id in ${mode.name}', () async {
        final id = LexicalSearchRequestIds.next();
        await repository.cancelLexicalSearch(id);
        expect(engine.cancelled, contains(id));
        final request = SearchEngineRequest(
          query: 'moshe',
          facets: const [book],
          limit: 1,
          searchMode: mode,
          cancelRequestId: id,
        );
        expect(await repository.searchTexts(request), isEmpty);
        expect(engine.lastRequest!.cancelRequestId, id);
        expect(await repository.searchLists(request).toList(), isEmpty);
        expect(engine.lastRequest!.cancelRequestId, id);
        final fresh = SearchEngineRequest(
          query: 'moshe',
          facets: const [book],
          limit: 20,
          searchMode: mode,
          cancelRequestId: LexicalSearchRequestIds.next(),
        );
        expect(await repository.searchTexts(fresh), isNotEmpty);
        expect(
          (await repository.searchLists(fresh).single).length,
          1,
        );
      });
    }

    test('a cancelled lexical count fails with a cancellation error', () async {
      final id = LexicalSearchRequestIds.next();
      await repository.cancelLexicalSearch(id);
      const gateway = SearchEngineGateway();
      final request = SearchEngineRequest(
        query: 'moshe',
        facets: const [book],
        cancelRequestId: id,
      );
      await expectLater(
        gateway.countByBook(engine, request),
        throwsA(predicate(isSearchCancelledError)),
      );
      // another id is not affected
      expect(
        await gateway.countByBook(
          engine,
          request.copyWith(cancelRequestId: LexicalSearchRequestIds.next()),
        ),
        {'id:1': 1},
      );
    });

    test('request ids are not reused', () {
      final ids = {
        for (var i = 0; i < 1000; i++) LexicalSearchRequestIds.next(),
      };
      expect(ids, hasLength(1000));
      expect(ids.every((id) => id > 0 && id <= 0xFFFFFFFF), isTrue);
    });
  });

  test('the old message form still counts as cancelled', () {
    expect(
      isSearchCancelledError(StateError('lexical search cancelled')),
      isTrue,
    );
    expect(
      isSearchCancelledError(SearchCancelledException('search cancelled')),
      isTrue,
    );
    expect(isSearchCancelledError(StateError('other failure')), isFalse);
  });
}

class _CancellingEngine extends RecordingSearchEngine {
  final cancelled = <int>{};

  bool _isCancelled(SearchEngineRequest r) =>
      r.cancelRequestId != null && cancelled.contains(r.cancelRequestId);

  static final _hit = SearchResult(
    title: 'book',
    reference: 'line 0',
    text: 'moshe',
    id: BigInt.zero,
    segment: BigInt.zero,
    isPdf: false,
    filePath: 'id:1',
    mergedCount: 1,
    merged: [],
    textStatus: TextStatus.ok,
    continuesToNextLine: false,
  );

  @override
  Future<void> cancelLexicalSearch(int requestId) async =>
      cancelled.add(requestId);

  @override
  Stream<SearchResultList> search(SearchEngineRequest r) async* {
    lastRequest = r;
    if (_isCancelled(r)) return;
    yield FakeResultList([_hit]);
  }

  @override
  Future<Map<String, int>> countByBook(SearchEngineRequest r) async {
    lastRequest = r;
    if (_isCancelled(r)) throw SearchCancelledException('search cancelled');
    return const {'id:1': 1};
  }
}
