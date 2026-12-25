import 'dart:collection';
import 'dart:math' as math;

import 'package:otzaria/search/models/search_engine_types.dart';

/// תוצאות של חיפוש אחד בלי הטקסטים שלהן: השורות נקראות לפי טווח ([rows]) כשהן
/// מוצגות, וקריאה אינה מריצה חיפוש. רשימה שנמסרת תוך כדי החיפוש שמישה מיד;
/// הבאה אחריה מוסיפה שורות בסופה.
abstract class SearchResultList {
  /// מספר השורות להצגה: תוצאות, או קבוצות כשהאיחוד פעיל.
  int get length;

  /// מספר ההתאמות עד כה; הסופי כש-[complete].
  int get hitCount;

  /// מספר הקבוצות עד כה; `null` בלי איחוד.
  int? get groupCount;

  /// החיפוש הגיע לסופו.
  bool get complete;

  /// נשמרו פחות תוצאות מכפי שנמצאו.
  bool get truncated;

  /// ההתאמות לפי מפתח הספר; `null` לפני [complete].
  Map<String, int>? get bookCounts;

  /// תמונת האינדקס שהחיפוש רץ עליו; `null` במימוש שאינו מזהה שינוי.
  String? get snapshot;

  /// השורות [from] .. [from] + [count] (פחות בסוף הרשימה). זורק
  /// `SearchEndedError` כשהחיפוש נעצר לפני סופו או שהספרייה נסגרה.
  Future<List<SearchResult>> rows(int from, int count);
}

/// הרשימה כפי שהמסך מחזיק אותה: אורכה המלא, והשורות שסביב המוצג בלבד
/// ([loaded], החל מ-[start]). שורה שאינה טעונה היא `null`.
final class SearchResultRows extends ListBase<SearchResult?> {
  SearchResultRows(this._length, this.start, List<SearchResult> loaded)
    : loaded = List.unmodifiable(loaded);

  final int _length;
  final int start;
  final List<SearchResult> loaded;

  int get _end => start + loaded.length;

  @override
  int get length => _length;

  @override
  SearchResult? operator [](int index) {
    RangeError.checkValidIndex(index, this, null, length);
    return index < start || index >= _end ? null : loaded[index - start];
  }

  /// האם כל השורות [from] .. [to] טעונות.
  bool holds(int from, int to) => from >= start && to <= _end;

  /// אותן שורות טעונות, ברשימה שהתארכה.
  SearchResultRows withLength(int length) =>
      SearchResultRows(length, start, loaded);

  /// השורות [from] .. [to] במקום הטעונות: מה שכבר טעון נשאר, ורק השאר נקרא.
  Future<SearchResultRows> moveTo(
    int from,
    int to,
    Future<List<SearchResult>> Function(int from, int count) read,
  ) async {
    final keptFrom = math.max(from, start);
    final keptTo = math.min(to, _end);
    if (keptFrom >= keptTo) {
      return SearchResultRows(length, from, await read(from, to - from));
    }
    return SearchResultRows(length, from, [
      if (from < keptFrom) ...await read(from, keptFrom - from),
      ...loaded.sublist(keptFrom - start, keptTo - start),
      if (keptTo < to) ...await read(keptTo, to - keptTo),
    ]);
  }

  @override
  set length(int value) => throw UnsupportedError('Immutable search results');

  @override
  void operator []=(int index, SearchResult? value) =>
      throw UnsupportedError('Immutable search results');
}
