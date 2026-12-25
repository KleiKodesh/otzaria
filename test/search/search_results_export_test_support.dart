import 'dart:async';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:otzaria/search/search_repository.dart';
import 'package:otzaria/search/models/search_engine_types.dart';
import 'package:otzaria/search/models/search_result_list.dart';

import '../support/result_lists.dart';

SearchResult exportResult(
  int number, {
  String? filePath,
  String? text,
  TextStatus status = TextStatus.ok,
  bool pdf = false,
}) => SearchResult(
  id: BigInt.from(number),
  title: 'ספר $number',
  reference: 'סימן $number',
  text: text ?? 'תוכן $number',
  segment: BigInt.from(number),
  isPdf: pdf,
  filePath: filePath ?? 'id:$number',
  mergedCount: 1,
  merged: const [],
  textStatus: status,
  continuesToNextLine: false,
);

/// קריאת שורות אחת של הייצוא.
typedef ExportPage = ({SearchEngineRequest request, int offset, int limit});

/// ה-repository של הייצוא. עם [shown] גם הטאב מחפש דרכו: חיפוש חדש נשאר פתוח
/// ב-[streams], ובקשה שכבר חופשה עד סופה מקבלת מיד את הרשימה השמורה שלה, שאת
/// שורותיה מספק [onPage].
class ExportTestRepository extends SearchRepository {
  ExportTestRepository(this.onPage, {this.shown = false});

  final Future<List<SearchResult>> Function(ExportPage) onPage;
  final bool shown;
  String? snapshot = 'index-one';
  Future<bool> Function()? onIsCurrent;

  /// החיפושים של הייצוא, וקריאות השורות מהם.
  final exports = <SearchEngineRequest>[];
  final pages = <ExportPage>[];
  final cancelled = <int>[];
  final initialRequests = <SearchEngineRequest>[];
  final streams = <StreamController<ScriptedUpdate>>[];

  @override
  Future<bool> isCurrent(SearchResultList list) async =>
      await onIsCurrent?.call() ?? true;

  @override
  Future<void> cancelLexicalSearch(int requestId) async {
    cancelled.add(requestId);
  }

  @override
  Stream<SearchResultList> searchLists(SearchEngineRequest request) {
    if (!shown || _held(request)) {
      exports.add(request);
      return Stream.value(_HeldList(this, request));
    }
    initialRequests.add(request);
    final stream = StreamController<ScriptedUpdate>();
    streams.add(stream);
    return listsFromUpdates(stream.stream, snapshot: snapshot);
  }

  bool _held(SearchEngineRequest request) {
    for (final (index, searched) in initialRequests.indexed) {
      if (streams[index].isClosed &&
          searched.query == request.query &&
          listEquals(searched.facets, request.facets)) {
        return true;
      }
    }
    return false;
  }
}

class _HeldList extends FakeResultList {
  _HeldList(this.repository, this.request)
    : super(const [], snapshot: repository.snapshot);

  final ExportTestRepository repository;
  final SearchEngineRequest request;

  @override
  Future<List<SearchResult>> rows(int from, int count) {
    final page = (request: request, offset: from, limit: count);
    repository.pages.add(page);
    return repository.onPage(page);
  }
}
