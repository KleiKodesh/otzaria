import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:otzaria/search/models/search_result_list.dart';
import 'package:otzaria/search/search_engine_gateway.dart';

void main() {
  const gateway = SearchEngineGateway();
  const request = SearchEngineRequest(query: 'test', facets: []);

  tearDown(() => expect(SearchEngineGateway.hasActiveOperations, isFalse));

  test('חיפושים מקבילים נספרים עד שכולם מסתיימים', () async {
    final first = _PendingEngine();
    final second = _PendingEngine();
    final a = gateway.firstRows(first, request);
    final b = gateway.firstRows(second, request);
    await pumpEventQueue();
    expect(SearchEngineGateway.hasActiveOperations, isTrue);
    await first.lists.close();
    await a;
    expect(SearchEngineGateway.hasActiveOperations, isTrue);
    await second.lists.close();
    await b;
  });

  test('כשל חיפוש משחרר את מונה הפעילות', () async {
    final engine = _PendingEngine();
    final pending = gateway.countByBook(engine, request);
    final expectation = expectLater(pending, throwsStateError);
    engine.counts.completeError(StateError('injected'));
    await expectation;
  });

  test('stream נספר רק בהאזנה ונשאר פעיל עד סיום הביטול', () async {
    final engine = _PendingEngine();
    final cancelled = Completer<void>();
    engine.lists.onCancel = () => cancelled.future;
    final stream = gateway.search(engine, request);
    expect(SearchEngineGateway.hasActiveOperations, isFalse);
    final subscription = stream.listen((_) {});
    await Future<void>.delayed(Duration.zero);
    expect(SearchEngineGateway.hasActiveOperations, isTrue);
    final cancelling = subscription.cancel();
    await Future<void>.delayed(Duration.zero);
    expect(SearchEngineGateway.hasActiveOperations, isTrue);
    cancelled.complete();
    await cancelling;
    await engine.lists.close();
  });

  test('כשל ב-stream אינו משאיר פעילות לאחר סגירתו', () async {
    final engine = _PendingEngine();
    final pending = gateway.search(engine, request).toList();
    final expectation = expectLater(pending, throwsStateError);
    engine.lists.addError(StateError('injected'));
    await engine.lists.close();
    await expectation;
  });
}

class _PendingEngine extends SearchEngineOperations {
  final counts = Completer<Map<String, int>>();
  final lists = StreamController<SearchResultList>();

  @override
  Stream<SearchResultList> search(SearchEngineRequest request) => lists.stream;

  @override
  Future<Map<String, int>> countByBook(SearchEngineRequest request) =>
      counts.future;
}
