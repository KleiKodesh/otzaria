import 'dart:async';

import 'package:otzaria/search/models/search_engine_types.dart';

import 'package:otzaria/search/models/search_configuration.dart';
import 'package:otzaria/search/models/search_result_list.dart';
import 'package:otzaria/search/search_query_builder.dart';
import 'package:otzaria/search/utils/user_regex_query.dart';
import 'package:otzaria_search/otzaria_search.dart'
    show SearchCancelledException;
import 'package:otzaria/utils/text/text_manipulation.dart' as text_utils;

/// סנטינל ל-copyWith: מבדיל בין "פרמטר לא הועבר" לבין "אפס במפורש ל-null"
/// עבור שדות nullable (ראה [SearchEngineRequest.copyWith]).
const Object _unset = Object();

/// בקשת חיפוש אחידה שמגיעה משכבת האפליקציה אל מנוע החיפוש.
///
/// המחלקה מכילה את בחירות ה-UI והניווט בלבד. מנוע החיפוש אחראי לכל
/// המשמעות האלגוריתמית של סוגי החיפוש.
class SearchEngineRequest {
  final String query;
  final List<String> facets;
  final List<BookLineRange>? lineRanges;

  /// הכי הרבה שורות שהרשימה מציגה (0 — כולן).
  final int limit;
  final ResultsOrder order;
  final SearchMode searchMode;
  final int distance;
  final String negativeQuery;
  final int negativeDistance;

  /// טווח הקרבה בין מילות שאילתה מרובת-מילים במצב המתקדם: מרווח מילים
  /// (סדר + מרחק), אותה פסקה, או אותה כותרת. רלוונטי רק ל-searchMode
  /// advanced — המצבים המדויק והמקורב מתעלמים ממנו.
  final SearchScope scope;
  final SearchScope negativeScope;

  /// כמה ממילות השאילתה חייבות להופיע בתוצאה (מצב מתקדם בלבד):
  /// כולן (ברירת המחדל) / מילה אחת / רוב / לפחות [wordMatchCount].
  /// בכל מצב שאינו all המנוע מוותר על דרישת הסדר והמרחק.
  final WordMatchMode wordMatchMode;

  /// מספר המילים הנדרש כש-[wordMatchMode] הוא atLeast; המנוע חותך
  /// לטווח החוקי.
  final int? wordMatchCount;
  final Map<String, String> customSpacing;
  final Map<String, String> negativeCustomSpacing;
  final Map<int, List<String>> alternativeWords;
  final Map<int, List<String>> negativeAlternativeWords;
  final Map<String, Map<String, bool>> searchOptions;
  final Map<String, Map<String, bool>> negativeSearchOptions;

  /// חיפוש מנוקד: ניקוד שהוקלד נדרש להופיע בטקסט; חל רק על שורות מנוקדות
  /// באינדקס. ברירת מחדל כבוי — חיפוש רגיל מתעלם מניקוד לחלוטין.
  final bool matchNikud;

  /// כמו [matchNikud] עבור טעמי המקרא.
  final bool matchTaamim;

  /// איחוד תוצאות במנוע: `null` = רשימה שטוחה (ההתנהגות הרגילה);
  /// [ResultGrouping.sameSection] = כרטיס אחד לכל סעיף עם מונה "נמצאו X
  /// תוצאות בטווח"; [ResultGrouping.identicalText] = איחוד שורות זהות
  /// חוצה-ספרים. [limit] נספר בקבוצות כשהאיחוד פעיל.
  final ResultGrouping? grouping;

  /// מילות השאילתה בכל סדר בתוך חלון המרווח (גם בשאילתה השלילית). המנוע
  /// מתעלם ממנו כשיש מרווחים ידניים; הבונה מעביר את הערך האפקטיבי.
  final bool anyOrder;

  /// מזהה הבקשה שמבטל במנוע את כל קריאות החיפוש הזה
  /// ([SearchEngineOperations.cancelLexicalSearch]); null — אין ביטול.
  final int? cancelRequestId;

  const SearchEngineRequest({
    required this.query,
    required this.facets,
    this.lineRanges,
    this.limit = 0,
    this.order = ResultsOrder.relevance,
    this.searchMode = SearchMode.exact,
    this.distance = 0,
    this.negativeQuery = '',
    this.negativeDistance = 0,
    this.scope = SearchScope.wordDistance,
    this.negativeScope = SearchScope.wordDistance,
    this.customSpacing = const {},
    this.negativeCustomSpacing = const {},
    this.alternativeWords = const {},
    this.negativeAlternativeWords = const {},
    this.searchOptions = const {},
    this.negativeSearchOptions = const {},
    this.matchNikud = false,
    this.matchTaamim = false,
    this.grouping,
    this.wordMatchMode = WordMatchMode.all,
    this.wordMatchCount,
    this.anyOrder = false,
    this.cancelRequestId,
  });

  SearchEngineRequest copyWith({
    String? query,
    List<String>? facets,
    Object? lineRanges = _unset,
    int? limit,
    ResultsOrder? order,
    SearchMode? searchMode,
    int? distance,
    String? negativeQuery,
    int? negativeDistance,
    SearchScope? scope,
    SearchScope? negativeScope,
    Map<String, String>? customSpacing,
    Map<String, String>? negativeCustomSpacing,
    Map<int, List<String>>? alternativeWords,
    Map<int, List<String>>? negativeAlternativeWords,
    Map<String, Map<String, bool>>? searchOptions,
    Map<String, Map<String, bool>>? negativeSearchOptions,
    bool? matchNikud,
    bool? matchTaamim,
    Object? grouping = _unset,
    WordMatchMode? wordMatchMode,
    Object? wordMatchCount = _unset,
    bool? anyOrder,
    Object? cancelRequestId = _unset,
  }) {
    return SearchEngineRequest(
      cancelRequestId: identical(cancelRequestId, _unset)
          ? this.cancelRequestId
          : cancelRequestId as int?,
      query: query ?? this.query,
      facets: facets ?? this.facets,
      lineRanges: identical(lineRanges, _unset)
          ? this.lineRanges
          : lineRanges as List<BookLineRange>?,
      limit: limit ?? this.limit,
      order: order ?? this.order,
      searchMode: searchMode ?? this.searchMode,
      distance: distance ?? this.distance,
      negativeQuery: negativeQuery ?? this.negativeQuery,
      negativeDistance: negativeDistance ?? this.negativeDistance,
      scope: scope ?? this.scope,
      negativeScope: negativeScope ?? this.negativeScope,
      customSpacing: customSpacing ?? this.customSpacing,
      negativeCustomSpacing:
          negativeCustomSpacing ?? this.negativeCustomSpacing,
      alternativeWords: alternativeWords ?? this.alternativeWords,
      negativeAlternativeWords:
          negativeAlternativeWords ?? this.negativeAlternativeWords,
      searchOptions: searchOptions ?? this.searchOptions,
      negativeSearchOptions:
          negativeSearchOptions ?? this.negativeSearchOptions,
      matchNikud: matchNikud ?? this.matchNikud,
      matchTaamim: matchTaamim ?? this.matchTaamim,
      grouping: identical(grouping, _unset)
          ? this.grouping
          : grouping as ResultGrouping?,
      wordMatchMode: wordMatchMode ?? this.wordMatchMode,
      wordMatchCount: identical(wordMatchCount, _unset)
          ? this.wordMatchCount
          : wordMatchCount as int?,
      anyOrder: anyOrder ?? this.anyOrder,
    );
  }
}

/// מזהי בקשה לביטול חיפוש במנוע, ייחודיים בתהליך: המנוע זוכר מזהים שבוטלו,
/// ומזהה שחוזר היה מבטל מראש חיפוש חדש.
abstract final class LexicalSearchRequestIds {
  static int _last = 0;

  static int next() => _last = _last >= 0xFFFFFFFF ? 1 : _last + 1;
}

/// האם [error] הוא כשל של חיפוש שבוטל — לא תקלה להציג למשתמש.
bool isSearchCancelledError(Object error) {
  if (error is SearchCancelledException) return true;
  final message = error.toString();
  return message.contains('lexical search cancelled') ||
      message.contains('user regex search cancelled');
}

/// מזהה את תוכן האינדקס, סדרו ומקורותיו. מימושים ללא snapshots ממשיכים
/// לתמוך בחיפוש רגיל, אך אינם יכולים להבחין שהאינדקס השתנה.
abstract interface class SearchSnapshotEngineOperations {
  Future<String> searchSnapshot();
}

/// ממשק קטן וניתן לבדיקה מעל מנוע החיפוש.
abstract class SearchEngineOperations {
  /// מריץ את [request] פעם אחת עד סופו, ומוסר את הרשימה מיד כשיש מה להציג,
  /// ארוכה יותר מדי פעם, ולבסוף שלמה ([SearchResultList.complete]). חיפוש
  /// שבוטל מסתיים בלי רשימה שלמה. אותה בקשה שוב, גם באיחוד אחר, אינה מריצה
  /// חיפוש כל עוד האינדקס לא השתנה. שאילתת `/…/` עוברת כפי שהיא.
  Stream<SearchResultList> search(SearchEngineRequest request);

  /// ההתאמות של [request] לפי מפתח הספר; זורק כשהחיפוש בוטל.
  Future<Map<String, int>> countByBook(SearchEngineRequest request);

  /// עוצר במנוע את כל קריאות החיפוש שנשאו את [requestId] (ראו
  /// [SearchEngineRequest.cancelRequestId]), גם כאלה שעוד לא התחילו.
  Future<void> cancelLexicalSearch(int requestId) async {}

  /// מזין מראש את תבנית הדגשת-הספר-הפתוח מבוססת-האינדקס לפרמטרי החיפוש —
  /// כך שכשהמשתמש יפתח תוצאה, `utils.highLight` ימצא תבנית שמדגישה את
  /// הווריאנטים שהחיפוש באמת התאים (שגיאות כתיב, קידומות, חלק ממילה).
  /// Fire-and-forget; ברירת מחדל ריקה למימושי בדיקות.
  void primeHighlightPattern(SearchEngineRequest request) {}

  /// כמו [primeHighlightPattern] לתבנית החיפוש החכם (טאב משוחזר במדיניות
  /// חכמה). ברירת המחדל: התבנית הרגילה.
  void primeSmartHighlightPattern(SearchEngineRequest request) =>
      primeHighlightPattern(request);
}

/// The book view's index highlight request of a search (an exact search with
/// parameters runs as an advanced one, as the engine searched it).
abstract final class IndexHighlightRequests {
  /// חיפוש רגיל (מדויק) עם פרמטרים: ל-API המדויק של המנוע אין מרווח בין
  /// מילים ולא אפשרויות מילה, אבל המסלול המתקדם עם אותם פרמטרים בלבד
  /// מתנוון בדיוק לחיפוש הרגיל המורחב — המילים בסדרן, אכיפת מרווח לכל
  /// זוג, ואפשרויות המילה (שגיאות כתיב, קידומות/סיומות, כתיב מלא/חסר,
  /// חלק ממילה) — לכן בקשה מדויקת שנושאת אותם מנותבת אליו. הפרמטרים
  /// שהחיפוש הרגיל אינו תומך בהם (מילים חלופיות, מרווחים ידניים,
  /// שאילתה שלילית, scope) מרוקנים במפורש, כדי ששאריות ממצב מתקדם קודם
  /// לא יזלגו פנימה.
  ///
  /// "בכל סדר" בשאילתה מרובת מילים קיים רק במסלול המתקדם, ולכן גם הוא מנותב.
  /// מחזיר null כשאין מה לנתב (מרווח 0 ובלי אפשרויות — המסלול המדויק
  /// המהיר נשאר).
  static SearchEngineRequest? _exactWithParametersAsAdvanced(
    SearchEngineRequest request,
  ) {
    if (request.searchMode != SearchMode.exact) {
      return null;
    }
    final hasOptions = request.searchOptions.values.any(
      (options) => options.values.any((enabled) => enabled),
    );
    final reordersWords =
        request.anyOrder && SearchQueryBuilder.hasMultipleWords(request.query);
    if (request.distance <= 0 && !hasOptions && !reordersWords) {
      return null;
    }
    return exactAsAdvanced(request);
  }

  static SearchEngineRequest exactAsAdvanced(SearchEngineRequest request) {
    return request.copyWith(
      searchMode: SearchMode.advanced,
      negativeQuery: '',
      negativeDistance: 0,
      scope: SearchScope.wordDistance,
      negativeScope: SearchScope.wordDistance,
      customSpacing: const {},
      negativeCustomSpacing: const {},
      alternativeWords: const {},
      negativeAlternativeWords: const {},
      negativeSearchOptions: const {},
      wordMatchMode: WordMatchMode.all,
      wordMatchCount: null,
    );
  }

  /// הבקשה האפקטיבית לתבנית הדגשה מבוססת-אינדקס, או null למסלול מקומי.
  /// חיפוש מדויק עם אפשרויות מילה, מרווח או "בכל סדר" משתמש במסלול
  /// המתקדם גם להדגשה. חיפוש מדויק פשוט ו-regex מקומי אינם זקוקים לאינדקס.
  static SearchEngineRequest? indexHighlightRequest(
    SearchEngineRequest request,
  ) {
    if (request.query.trim().isEmpty || UserRegexQuery.isValid(request.query)) {
      return null;
    }
    if (request.searchMode == SearchMode.exact) {
      final expanded = _exactWithParametersAsAdvanced(request);
      if (expanded == null) return null;
      request = expanded;
    }
    return SearchEngineGateway._withHolyNames(request);
  }
}

class SearchEngineGateway {
  const SearchEngineGateway();

  static int _activeOperations = 0;

  /// פעילות חיפוש בכל החלונות; משמשת לדחיית פינוי מטמונים יזום.
  static bool get hasActiveOperations => _activeOperations != 0;

  static Future<T> _track<T>(Future<T> Function() operation) async {
    _activeOperations++;
    try {
      return await operation();
    } finally {
      _activeOperations--;
    }
  }

  static Stream<T> _trackStream<T>(Stream<T> Function() operation) async* {
    _activeOperations++;
    try {
      yield* operation();
    } finally {
      _activeOperations--;
    }
  }

  /// "יקוק" מחפש גם את שם הוי"ה ([text_utils.withHolyNameAlternatives]).
  /// מילים חלופיות קיימות רק במסלול המתקדם, ולכן חיפוש רגיל כזה מנותב אליו.
  static SearchEngineRequest _withHolyNames(SearchEngineRequest request) {
    if (request.searchMode == SearchMode.fuzzy) return request;
    final alternatives = text_utils.withHolyNameAlternatives(
      request.query,
      request.alternativeWords,
    );
    final negativeAlternatives = text_utils.withHolyNameAlternatives(
      request.negativeQuery,
      request.negativeAlternativeWords,
    );
    if (identical(alternatives, request.alternativeWords) &&
        identical(negativeAlternatives, request.negativeAlternativeWords)) {
      return request;
    }
    final advanced = request.searchMode == SearchMode.exact
        ? IndexHighlightRequests.exactAsAdvanced(request)
        : request;
    return advanced.copyWith(
      alternativeWords: alternatives,
      negativeAlternativeWords: negativeAlternatives,
    );
  }

  /// רשימת התוצאות של [request]; ראו [SearchEngineOperations.search].
  Stream<SearchResultList> search(
    SearchEngineOperations engine,
    SearchEngineRequest request,
  ) => _trackStream(() {
    if (UserRegexQuery.isValid(request.query)) return engine.search(request);
    request = _withHolyNames(request);
    return _primed(
      engine.search(request),
      () => engine.primeHighlightPattern(request),
    );
  });

  /// [SearchEngineRequest.limit] השורות הראשונות (0 — כולן); ריק כשהחיפוש
  /// בוטל. החיפוש נעצר כשהן נמצאו.
  Future<List<SearchResult>> firstRows(
    SearchEngineOperations engine,
    SearchEngineRequest request,
  ) => _firstRows(search(engine, request), request);

  /// כמו [firstRows], בכללי החיפוש החכם שבתוך ספר.
  Future<List<SearchResult>> firstSmartRows(
    SearchEngineOperations engine,
    SearchEngineRequest request,
  ) => _firstRows(
    _trackStream(
      () => _primed(
        engine.search(request),
        () => engine.primeSmartHighlightPattern(request),
      ),
    ),
    request,
  );

  static Future<List<SearchResult>> _firstRows(
    Stream<SearchResultList> lists,
    SearchEngineRequest request,
  ) async {
    final limit = request.limit;
    await for (final list in lists) {
      // קבוצה ממשיכה לגדול עד סוף החיפוש.
      final enough =
          limit > 0 && request.grouping == null && list.length >= limit;
      if (!list.complete && !enough) continue;
      final rows = await list.rows(0, limit > 0 ? limit : list.length);
      return rows;
    }
    return const [];
  }

  /// [prime] פעם אחת, כשנמצאה תוצאה ראשונה. ביטול ההאזנה עובר מיד הלאה, גם
  /// בהמתנה לרשימה הראשונה.
  static Stream<SearchResultList> _primed(
    Stream<SearchResultList> lists,
    void Function() prime,
  ) {
    var primed = false;
    return lists.map((list) {
      if (!primed && list.length > 0) {
        primed = true;
        prime();
      }
      return list;
    });
  }

  Future<Map<String, int>> countByBook(
    SearchEngineOperations engine,
    SearchEngineRequest request,
  ) => _track(
    () => engine.countByBook(
      UserRegexQuery.isValid(request.query) ? request : _withHolyNames(request),
    ),
  );
}

/// The lexical grouping that merges identical lines (for callers that do not
/// name the lexical engine's types).
const ResultGrouping identicalTextLexicalGrouping =
    ResultGrouping.identicalText;
