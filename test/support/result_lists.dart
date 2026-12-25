import 'dart:async';

import 'package:otzaria/search/models/search_engine_types.dart';
import 'package:otzaria/search/models/search_result_list.dart';

/// רשימת תוצאות בזיכרון, הרושמת אילו שורות נקראו ממנה.
class FakeResultList implements SearchResultList {
  FakeResultList(
    this.all, {
    int? hitCount,
    this.groupCount,
    this.complete = true,
    this.truncated = false,
    Map<String, int>? bookCounts,
    this.snapshot,
    this.onRows,
  }) : hitCount = hitCount ?? all.length,
       bookCounts = complete ? bookCounts ?? const {} : null;

  final List<SearchResult> all;

  /// נקרא לפני כל קריאת שורות; שגיאה ממנו היא שגיאת הקריאה.
  final FutureOr<void> Function(int from, int count)? onRows;
  final reads = <(int, int)>[];

  @override
  int get length => all.length;
  @override
  final int hitCount;
  @override
  final int? groupCount;
  @override
  final bool complete;
  @override
  final bool truncated;
  @override
  final Map<String, int>? bookCounts;
  @override
  final String? snapshot;

  @override
  Future<List<SearchResult>> rows(int from, int count) async {
    reads.add((from, count));
    await onRows?.call(from, count);
    return all.skip(from).take(count).toList();
  }
}

/// מה שהחיפוש מצא מאז העדכון הקודם.
class ScriptedUpdate {
  const ScriptedUpdate({
    this.results = const [],
    this.totalCount,
    this.groupCount,
    this.bookCounts,
    this.truncated = false,
  });

  final List<SearchResult> results;
  final int? totalCount;
  final int? groupCount;
  final Map<String, int>? bookCounts;
  final bool truncated;
}

/// הרשימות של חיפוש שמוצא את [updates]: אחת מתארכת לכל עדכון, והשלמה בסוף
/// הזרם. הביטול עובר מיד אל [updates], כמו במנוע.
Stream<SearchResultList> listsFromUpdates(
  Stream<ScriptedUpdate> updates, {
  String? snapshot,
  FutureOr<void> Function(int from, int count)? onRows,
}) {
  final found = <SearchResult>[];
  int? total, groups;
  Map<String, int>? counts;
  var truncated = false;
  FakeResultList list({required bool complete}) => FakeResultList(
    List.of(found),
    hitCount: total,
    groupCount: groups,
    complete: complete,
    truncated: complete && truncated,
    bookCounts: counts,
    snapshot: snapshot,
    onRows: onRows,
  );
  return updates.transform(
    StreamTransformer.fromHandlers(
      handleData: (update, sink) {
        found.addAll(update.results);
        total = update.totalCount ?? total;
        groups = update.groupCount ?? groups;
        counts = update.bookCounts ?? counts;
        truncated = truncated || update.truncated;
        sink.add(list(complete: false));
      },
      handleDone: (sink) {
        sink
          ..add(list(complete: true))
          ..close();
      },
    ),
  );
}
