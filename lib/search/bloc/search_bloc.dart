import 'package:otzaria/data/book_identity.dart';
import 'package:otzaria/search/models/search_engine_types.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:otzaria/search/active_lexical_searches.dart';
import 'package:otzaria/core/diagnostics/developer_diagnostics.dart';
import 'package:otzaria/search/search_paint_trace.dart';
import 'package:otzaria/search/bloc/search_event.dart';
import 'package:otzaria/search/bloc/search_state.dart';
import 'package:otzaria/search/bloc/search_results_export_cubit.dart';
import 'package:otzaria/search/models/search_completion.dart';
import 'package:otzaria/search/models/search_configuration.dart';
import 'package:otzaria/search/models/search_query_snapshot.dart';
import 'package:otzaria/search/models/search_result_list.dart';
import 'package:otzaria/core/error_log_file.dart';
import 'package:otzaria/core/ui_snack.dart';
import 'package:otzaria/core/messages/library_messages.dart';
import 'package:otzaria/search/seforim/seforim_backend.dart'
    show SeforimIndexNotBuilt;
import 'package:otzaria/data/data_providers/tantivy_data_provider.dart';
import 'package:otzaria/data/repository/data_repository.dart';
import 'package:otzaria/library/models/library.dart';
import 'package:otzaria/models/books.dart';
import 'package:otzaria/search/search_defaults.dart';
import 'package:otzaria/search/search_engine_gateway.dart'
    show LexicalSearchRequestIds, isSearchCancelledError;
import 'package:otzaria/search/search_repository.dart';
import 'package:otzaria/search/search_query_builder.dart';
import 'package:otzaria/search/utils/facet_helper.dart';
import 'package:otzaria/search/utils/user_regex_query.dart';
import 'package:flutter/foundation.dart';
import 'package:otzaria_search/otzaria_search.dart'
    show SearchCancelledException;
import 'package:otzaria_search/seforim_db.dart' show SearchEndedError;

/// צילום קלטי ספירת ה-facets ברגע בניית החתימה. אירועי *WithoutSearch יכולים
/// לשנות את ה-state בזמן שהספירה רצה ברקע — הספירה חייבת לרוץ בדיוק עם
/// הערכים שנחתמו, אחרת ספירה של state חדש נשמרת תחת חתימה ישנה.
typedef _FacetRecountInputs = ({
  List<String> scopeFacets,
  bool fuzzy,
  int distance,
  SearchMode searchMode,
  String negativeQuery,
  SearchScope proximityScope,
  WordMatchMode wordMatchMode,
  int wordMatchCount,
  bool anyOrder,

  /// אינו משנה את הספירות (ואינו בחתימה): באותו סדר הספרייה משתפת את החיפוש
  /// של ההיקף המלא עם הספירה שלו.
  ResultsOrder order,
});

typedef IndexedBookResolution = ({Book? book, bool isStale});

class SearchBloc extends Bloc<SearchEvent, SearchState> {
  final SearchRepository _repository;
  final Future<void> Function()? _waitForFirstResultFrame;
  int _facetAggregationVersion = 0;
  int _searchRequestId = 0;

  /// מזהה הביטול במנוע של החיפוש הנוכחי; חיפוש חדש או סגירה מבטלים אותו.
  int? _engineRequestId;
  StreamIterator<SearchResultList>? _searchStream;

  /// חיפושים שהוחלפו בקיבוץ אחר ומבוטלים רק כשהחדש קיבל רשימה: עד אז הוא
  /// מצטרף במנוע לחיפוש הרץ, שנעצר כשאחרון המאזינים שלו עוזב.
  final List<({int? id, StreamIterator<SearchResultList>? stream})> _replaced =
      [];

  /// כמה זמן חיפוש יכול לרוץ בלי תוצאה ראשונה לפני שמציעים למשתמש לעצור אותו.
  static const Duration defaultSlowSearchAfter = Duration(seconds: 10);
  final Duration _slowSearchAfter;
  Timer? _slowSearchTimer;

  final _submitted = Expando<({Stopwatch elapsed, int session})>();
  SearchPaintTrace? _paintTrace;
  SearchPaintTrace? get paintTrace => _paintTrace;

  @override
  void onEvent(SearchEvent event) {
    if (event is UpdateSearchQuery) {
      final session = DeveloperDiagnostics.instance.collectionSession;
      if (session != null) {
        _submitted[event] = (elapsed: Stopwatch()..start(), session: session);
      }
    }
    super.onEvent(event);
  }

  TrackedLexicalSearch? _tracked;

  /// רשימת התוצאות המוצגת; השורות סביב המוצג בלבד נקראות ממנה ל-state.
  SearchResultList? _list;

  /// הבקשה של החיפוש המוצג, כשהסתיים.
  SearchEngineRequest? _appliedRequest;

  /// השורות שעל המסך, לפי ההודעה האחרונה שלו ([ShowResultRows]).
  ({int from, int to}) _wantedRows = (from: 0, to: 0);

  /// כמה שורות נטענות מכל צד של המוצג, ומאיזה מרחק מהקצה קוראים שוב.
  static const _rowsAround = 60;
  static const _rowsMargin = 20;

  /// החיפוש שקריאת שורות שלו רצה כעת; קריאה אחת בכל פעם.
  int? _rowsReadFor;

  /// השורות הטעונות השתנו (קבוצות גדלו עד סוף החיפוש) ויש לקרוא אותן שוב.
  bool _reloadRows = false;

  /// השורות שעל המסך כשקריאתן, או הרצה חוזרת בשבילן, נכשלה. הן נקראות שוב
  /// כשהספרייה נפתחת ([SearchRepository.opened]) או כשהמשתמש גולל למקום אחר.
  ({int from, int to})? _failedRows;

  bool get canExportResults =>
      !isClosed &&
      _appliedRequest != null &&
      _list?.snapshot != null &&
      !state.isLoading &&
      !state.isCounting &&
      state.errorMessage == null &&
      state.results.isNotEmpty;

  SearchResultsExportCubit? createResultsExport({
    required Future<String?> Function(SearchResult) formatResult,
  }) {
    final request = _appliedRequest;
    if (request == null || !canExportResults) return null;
    return SearchResultsExportCubit(
      query: state.searchQuery,
      total: state.totalResults,
      request: request,
      snapshot: _list?.snapshot,
      repository: _repository,
      formatResult: formatResult,
      truncated: state.resultsTruncated,
    );
  }

  SearchResultsExportCubit? createPreparedResultsExport({
    required Future<PreparedSearchResultExport?> Function(SearchResult)
    prepareResult,
    required int maxResults,
    required int maxCharacters,
    int reservedCharacters = 0,
  }) {
    final request = _appliedRequest;
    if (request == null || !canExportResults) return null;
    return SearchResultsExportCubit.prepared(
      query: state.searchQuery,
      total: state.totalResults,
      request: request,
      snapshot: _list?.snapshot,
      repository: _repository,
      prepareResult: prepareResult,
      truncated: state.resultsTruncated,
      maxResults: maxResults,
      maxCharacters: maxCharacters,
      reservedCharacters: reservedCharacters,
    );
  }

  /// חתימת החיפוש שעבורו חושבו ספירות ה-facets שב-state כרגע.
  /// מאפשרת לדלג על ספירת כל-האינדקס (countByBook) כשלחיצה על קטגוריה
  /// מפעילה חיפוש חוזר עם אותה שאילתה ואותן אפשרויות — התוצאה זהה ממילא.
  String? _facetCountsSignature;

  /// מקור הפרמטרים המתקדמים בחיפוש-מחדש פנימי — הם חיים באירוע בלבד.
  UpdateSearchQuery? _lastUserSearch;

  final StreamController<SearchCompletion> _completions =
      StreamController<SearchCompletion>.broadcast();

  /// חיפושים שהסתיימו בהצלחה, פעם אחת לכל חיפוש: אחרי שהתוצאות והמונה
  /// הסופיים נכנסו ל-state. חיפוש שבוטל, הוחלף או נכשל אינו נפלט, וגם לא
  /// גלילה — היא אינה חיפוש. שינוי הגדרה שמריץ חיפוש מחדש
  /// (מיון, איחוד, מרווח) הוא חיפוש חדש ונפלט שוב.
  Stream<SearchCompletion> get completions => _completions.stream;

  /// מאפשר לחלון להירשם גם כשהחיפוש הסתיים לפני שהטאב נוסף לרשימה.
  SearchCompletion? get lastCompletion => _lastCompletion;
  SearchCompletion? _lastCompletion;

  @visibleForTesting
  SearchRepository get repositoryForTesting => _repository;

  @visibleForTesting
  String facetRecountSignatureForTesting(UpdateSearchQuery event) =>
      _facetRecountSignature(event.query, event, _currentFacetRecountInputs());

  @visibleForTesting
  String? get facetCountsSignatureForTesting => _facetCountsSignature;

  static int _defaultDistanceForMode(SearchMode mode) {
    return mode == SearchMode.fuzzy ? kMaxFuzzyDistance : 0;
  }

  static SearchConfiguration _normalizeInitialConfiguration(
    SearchConfiguration configuration,
  ) {
    if (configuration.searchMode != SearchMode.fuzzy) return configuration;

    final distance = configuration.distance.clamp(0, kMaxFuzzyDistance).toInt();
    return distance == configuration.distance
        ? configuration
        : configuration.copyWith(distance: distance);
  }

  static int _resolveDistanceForModeChange(
    SearchMode currentMode,
    SearchMode newMode,
    int currentDistance,
  ) {
    final currentDefault = _defaultDistanceForMode(currentMode);
    final distance = currentDistance != currentDefault
        ? currentDistance
        : _defaultDistanceForMode(newMode);
    // מרווח מילים שנשמר ממצב אחר עלול לחרוג ממה שהמנוע המקורב מכבד.
    return newMode == SearchMode.fuzzy
        ? distance.clamp(0, kMaxFuzzyDistance).toInt()
        : distance;
  }

  SearchBloc({
    SearchConfiguration? initialConfiguration,
    this._repository = const SearchRepository(),
    this._waitForFirstResultFrame,
    this._slowSearchAfter = defaultSlowSearchAfter,
  }) : super(
         SearchState(
           configuration: _normalizeInitialConfiguration(
             initialConfiguration ?? const SearchConfiguration(),
           ),
         ),
       ) {
    on<UpdateSearchQuery>(_onUpdateSearchQuery);
    on<RerunSearch>((_, _) => _reSearch());
    on<StopSearch>(_onStopSearch);
    on<UpdateDistance>(_onUpdateDistance);
    on<UpdateDistanceWithoutSearch>(_onUpdateDistanceWithoutSearch);
    on<UpdateProximityScopeWithoutSearch>(_onUpdateProximityScopeWithoutSearch);
    on<UpdateWordMatchMode>(_onUpdateWordMatchMode);
    on<UpdateWordMatchModeWithoutSearch>(_onUpdateWordMatchModeWithoutSearch);
    on<UpdateWordOrder>(_onUpdateWordOrder);
    on<UpdateWordOrderWithoutSearch>(_onUpdateWordOrderWithoutSearch);
    on<ToggleSearchMode>(_onToggleSearchMode);
    on<SetSearchMode>(_onSetSearchMode);
    on<SetSearchModeWithoutSearch>(_onSetSearchModeWithoutSearch);
    on<UpdatePluginSearchSelectionsWithoutSearch>(
      _onUpdatePluginSearchSelectionsWithoutSearch,
    );
    on<AddFacet>(_onAddFacet);
    on<RemoveFacet>(_onRemoveFacet);
    on<SetFacet>(_onSetFacet);
    on<SetFacetsWithoutSearch>(_onSetFacetsWithoutSearch);
    on<UpdateSortOrder>(_onUpdateSortOrder);
    on<UpdateResultGrouping>(_onUpdateResultGrouping);
    on<ResetSearch>(_onResetSearch);
    on<UpdateFilterQuery>(_onUpdateFilterQuery);
    on<ClearFilter>(_onClearFilter);
    on<UpdateFacetCounts>(_onUpdateFacetCounts);
    on<ReplaceFacetCounts>(_onReplaceFacetCounts);
    on<ShowResultRows>(_onShowResultRows);
  }

  SearchQuerySnapshot? _snapshotFor(
    UpdateSearchQuery event,
    SearchConfiguration configuration,
  ) => event.query.trim().isEmpty
      ? null
      : SearchQuerySnapshot(
          query: event.query,
          negativeQuery: event.negativeQuery ?? state.negativeQuery,
          configuration: configuration,
          customSpacing: event.customSpacing ?? const {},
          alternativeWords: event.alternativeWords ?? const {},
          searchOptions: event.searchOptions ?? const {},
          negativeCustomSpacing: event.negativeCustomSpacing ?? const {},
          negativeAlternativeWords: event.negativeAlternativeWords ?? const {},
          negativeSearchOptions: event.negativeSearchOptions ?? const {},
        );

  Future<void> _onUpdateSearchQuery(
    UpdateSearchQuery event,
    Emitter<SearchState> emit,
  ) {
    _clearReadFailure();
    return _search(event, emit);
  }

  /// החיפוש המוצג נעצר או שהאינדקס שלו השתנה: מריץ אותו שוב, והשורות
  /// המוצגות נשארות עד שהרשימה החדשה שלמה, באותו מקום בה. הרצה שנכשלה
  /// משאירה אותן, ורצה שוב כשהספרייה נפתחת ([_readFailed]).
  Future<void> _searchAgain(Emitter<SearchState> emit) {
    _facetCountsSignature = null;
    return _search(_rerunEvent(), emit, again: true);
  }

  Future<void> _search(
    UpdateSearchQuery event,
    Emitter<SearchState> emit, {
    bool again = false,
  }) async {
    if (isClosed) return;
    final requestId = ++_searchRequestId;
    final keepShown = again && state.results.isNotEmpty;
    final previous = (list: _list, request: _appliedRequest);
    _lastCompletion = null;
    if (event.regroup) {
      _replaceSearch();
    } else {
      _cancelEngineSearch();
    }
    _clearList();
    if (!keepShown) _wantedRows = (from: 0, to: 0);
    final query = event.query;
    final negativeQuery = event.negativeQuery ?? state.negativeQuery;
    final executedQuery = _snapshotFor(event, state.configuration);
    // גם חיפוש שנעצר כאן מייצג את כוונת המשתמש העדכנית — שמירתו מונעת
    // הרצה חוזרת עם אפשרויות של שאילתה קודמת.
    _lastUserSearch = event.query.isEmpty ? null : event;
    if (event.query.isEmpty || state.currentFacets.isEmpty) {
      _cancelReplaced();
      emit(
        state.copyWith(
          searchQuery: event.query,
          negativeQuery: negativeQuery,
          executedQuery: executedQuery,
          results: [],
          totalResults: 0,
          totalGroups: null,
          isLoading: false,
          isCounting: false,
          facetCounts: const {},
          facetCountsPending: false,
          isSlowSearch: false,
          searchStopped: false,
        ),
      );
      return;
    }

    final engineRequestId = _engineRequestId = LexicalSearchRequestIds.next();
    final submitted = _submitted[event];
    final trace = _paintTrace =
        submitted == null ||
            submitted.session != DeveloperDiagnostics.instance.collectionSession
        ? null
        : SearchPaintTrace(
            engineRequestId,
            submitted.elapsed,
            submitted.session,
          );
    final requestedFacets = List<String>.from(state.currentFacets);
    final configuration = state.configuration;
    // הצילום והחתימה נבנים באותו בלוק סינכרוני — בלי await ביניהם — כדי
    // שהספירה שתרוץ ברקע תתאים תמיד לחתימה שתישמר איתה.
    final recountInputs = _currentFacetRecountInputs();
    final recountSignature = _facetRecountSignature(
      query,
      event,
      recountInputs,
    );
    final shouldSkipFacetRecount =
        state.facetCounts.isNotEmpty &&
        recountSignature == _facetCountsSignature;

    // עץ ה-facets נבנה על טווח הסריקה המקורי: כשהחיפוש רץ על אותו טווח, ספירות
    // ה-stream המשולב משרתות גם את העץ — ריצה אחת של השאילתה במקום שלוש.
    final scopeEqualsSearch = setEquals(
      requestedFacets.toSet(),
      state.searchScopeFacets.toSet(),
    );

    emit(
      state.copyWith(
        searchQuery: query,
        negativeQuery: negativeQuery,
        executedQuery: executedQuery,
        results: keepShown ? null : const [],
        totalResults: keepShown ? null : 0,
        totalGroups: keepShown ? state.totalGroups : null,
        isLoading: true,
        isCounting: true,
        facetCounts: shouldSkipFacetRecount || keepShown ? null : const {},
        facetCountsPending: !scopeEqualsSearch && !shouldSkipFacetRecount,
        // איפוס שגיאה קודמת בתחילת חיפוש חדש, אחרת הודעת שגיאה ישנה הייתה
        // נשארת ב-state ומבלבלת את המשתמש במהלך החיפוש החדש.
        errorMessage: null,
        // איפוס דגל התוצאות-החלקיות; ייקבע מחדש מאירוע הספירות אם השאילתה
        // חורגת מתקציב האיסוף במנוע.
        resultsTruncated: keepShown ? null : false,
        isSlowSearch: false,
        searchStopped: false,
      ),
    );
    final slowSearchTimer = _slowSearchTimer = Timer(_slowSearchAfter, () {
      if (isClosed || emit.isDone || requestId != _searchRequestId) return;
      if (state.isLoading && state.results.isEmpty) {
        emit(state.copyWith(isSlowSearch: true));
      }
    });

    final tracked = _tracked = ActiveLexicalSearches.instance.start(
      _describeQuery(
        query,
        negativeQuery,
        requestedFacets.length,
        searchOptions: event.searchOptions,
        alternativeWords: event.alternativeWords,
        customSpacing: event.customSpacing,
      ),
    );
    // לטאב גלוי נותנים תחילה לצייר את התוצאות. גם ספירת תת-בחירה
    // שרצה במקביל ממתינה כאן לפני מיפוי הקטלוג על ה-UI isolate.
    final firstResultFrame = Completer<void>();
    // Standalone consumers do not render a results frame. Their independent
    // count stream can publish even when the hit stream is idle.
    if (_waitForFirstResultFrame == null) firstResultFrame.complete();

    // ספירת-ספרים נפרדת נדרשת רק כשהחיפוש רץ על תת-בחירה מהעץ (אחרת
    // ה-stream המשולב מספק את הספירות), וגם אז רק אם החתימה השתנתה.
    void refreshFacetCounts() => unawaited(
      _refreshFacetCountsForAllBooks(
        event,
        requestId,
        engineRequestId,
        recountSignature,
        recountInputs,
        firstResultFrame.future,
      ),
    );
    final recountFacets = !scopeEqualsSearch && !shouldSkipFacetRecount;
    // רג'קס חוצה-רווחים קורא שורות: ספירת הטווח המלא רצה אחרי הזרם, ולא
    // כסריקה שנייה במקביל לו.
    final recountAfterStream =
        recountFacets &&
        UserRegexQuery.plan(query)?.kind == UserRegexKind.crossSpace;

    var shown = false;
    try {
      if (recountFacets && !recountAfterStream) refreshFacetCounts();

      final request = SearchEngineRequest(
        query: SearchQueryBuilder.engineQuery(query),
        facets: List.unmodifiable(requestedFacets),
        distance: state.distance,
        negativeQuery: SearchQueryBuilder.sanitizeQuery(negativeQuery),
        negativeDistance: state.distance,
        scope: state.proximityScope,
        negativeScope: state.proximityScope,
        searchMode: state.configuration.searchMode,
        order: state.sortBy,
        customSpacing: Map.unmodifiable(event.customSpacing ?? const {}),
        alternativeWords: _snapshotAlternatives(event.alternativeWords),
        searchOptions: _snapshotOptions(event.searchOptions),
        negativeCustomSpacing: Map.unmodifiable(
          event.negativeCustomSpacing ?? const {},
        ),
        negativeAlternativeWords: _snapshotAlternatives(
          event.negativeAlternativeWords,
        ),
        negativeSearchOptions: _snapshotOptions(event.negativeSearchOptions),
        grouping: state.configuration.resultGrouping.engineGrouping,
        wordMatchMode: state.wordMatchMode,
        wordMatchCount: state.wordMatchCount,
        anyOrder: state.configuration.appliesAnyOrder(
          customSpacing: event.customSpacing ?? const {},
          query: state.searchQuery,
        ),
        cancelRequestId: engineRequestId,
      );
      final lists = _searchStream = StreamIterator(
        _repository.searchLists(request),
      );

      // חיפוש אחד עד סופו: הרשימה מתארכת, והאחרונה שלמה עם הספירות.
      while (await lists.moveNext()) {
        if (requestId != _searchRequestId) {
          return; // החיפוש בוטל
        }
        _cancelReplaced();
        final list = lists.current;
        trace?.countsReceived();
        if (keepShown && !list.complete) continue;

        final SearchResultRows rows;
        if (shown) {
          rows = (state.results as SearchResultRows).withLength(list.length);
          _reloadRows = list.complete && request.grouping != null;
        } else if (list.length > 0) {
          final (from, to) = _window(list.length);
          rows = SearchResultRows(
            list.length,
            from,
            await list.rows(from, to - from),
          );
          if (requestId != _searchRequestId) return;
          shown = true;
          trace?.chunkReceived();
          slowSearchTimer.cancel();
        } else {
          rows = SearchResultRows(0, 0, const []);
        }
        _list = list;
        tracked.onEvent(
          phase: shown ? LexicalSearchPhase.streamingResults : null,
          total: list.hitCount,
          received: list.length,
        );
        final countsForTree = scopeEqualsSearch ? list.bookCounts : null;
        if (countsForTree != null) {
          unawaited(
            _publishBookCounts(
              countsForTree,
              requestId,
              recountSignature,
              firstResultFrame.future,
            ),
          );
        }
        emit(
          state.copyWith(
            results: rows,
            totalResults: list.hitCount,
            // מספר הקבוצות כשהאיחוד פעיל; null בחיפוש שטוח.
            totalGroups: list.groupCount,
            isLoading: true, // עדיין טוען
            isCounting: !list.complete,
            facetCountsPending: countsForTree != null ? true : null,
            isSlowSearch: shown ? false : null,
            resultsTruncated: list.truncated,
          ),
        );
        if (shown && !firstResultFrame.isCompleted) {
          firstResultFrame.complete(_waitForFirstResultFrame?.call());
        }
        await _loadRows(emit);
      }

      if (requestId != _searchRequestId) {
        return;
      }
      final list = _list;
      if (list == null || !list.complete) {
        throw SearchCancelledException('search cancelled');
      }
      if (!firstResultFrame.isCompleted) firstResultFrame.complete();
      if (recountAfterStream) refreshFacetCounts();
      _appliedRequest = request;

      emit(
        state.copyWith(
          isLoading: false,
          isCounting: false,
          isSlowSearch: false,
        ),
      );
      tracked.finish('completed');
      _clearReadFailure();
      _announceCompletion(
        requestId,
        query,
        negativeQuery,
        configuration,
        request,
        list.length,
      );
    } catch (e, stackTrace) {
      if (requestId != _searchRequestId) return;
      _facetAggregationVersion++;
      tracked.finish(isSearchCancelledError(e) ? 'cancelled' : 'failed');
      if (e is SearchEndedError && !again) {
        await _searchAgain(emit);
        return;
      }
      if (keepShown) {
        // לפני שהוצגה שורה חדשה חוזרים לרשימה הקודמת, שהשורות המוצגות שלה.
        if (!shown) {
          _list = previous.list;
          _appliedRequest = previous.request;
        }
        emit(
          state.copyWith(
            isLoading: false,
            isCounting: false,
            facetCountsPending: false,
            isSlowSearch: false,
            // החיפוש הקודם נעצר באמצעו: מוצג רק מה שמצא.
            resultsTruncated: (_list?.complete ?? false) ? null : true,
          ),
        );
        _readFailed(e, stackTrace);
        return;
      }
      _clearList();
      if (isSearchCancelledError(e)) {
        emit(
          state.copyWith(
            isLoading: false,
            isCounting: false,
            facetCountsPending: false,
            isSlowSearch: false,
          ),
        );
        return;
      }
      // עדכון אוטומטי של האינדקס כבוי והאינדקס לא נבנה: לא תקלה, הסבר למשתמש
      if (e is SeforimIndexNotBuilt) {
        UiSnack.showError(LibraryMessages.searchIndexNotBuilt);
        emit(
          state.copyWith(
            results: [],
            totalResults: 0,
            totalGroups: null,
            isLoading: false,
            isCounting: false,
          ),
        );
        return;
      }
      // שגיאת החיפוש מוצגת בהודעה וב-state כדי שלא תיראה כ"0 תוצאות".
      debugPrint('❌ Search failed: $e\n$stackTrace');
      // בלי רישום ליומן, כשל חיפוש (כמו אחרי יציאה משינה, issue #1012)
      // אינו משאיר עקבות לאבחון — errors.txt נשאר ריק.
      try {
        ErrorLogFile.appendInBackground(
          title: 'כשל חיפוש',
          error: e,
          stackTrace: stackTrace,
          details: {'query': state.searchQuery},
        );
      } catch (_) {}
      UiSnack.showError(LibraryMessages.searchError);
      emit(
        state.copyWith(
          results: [],
          totalResults: 0,
          totalGroups: null,
          isLoading: false,
          isCounting: false,
          errorMessage: 'אירעה שגיאה בעת החיפוש',
          facetCountsPending: false,
          isSlowSearch: false,
        ),
      );
    } finally {
      slowSearchTimer.cancel();
      if (requestId == _searchRequestId) {
        _slowSearchTimer = null;
        _cancelReplaced();
        _cancelSearchStream();
      }
      if (!firstResultFrame.isCompleted) firstResultFrame.complete();
    }
  }

  /// מודיע למאזינים שהחיפוש [requestId] הסתיים. נקרא רק מהמסלול המוצלח של
  /// [_search], אחרי בדיקת מזהה הבקשה: ביטול, החלפה, שגיאה
  /// ושאילתה ריקה אינם מגיעים לכאן.
  void _announceCompletion(
    int requestId,
    String query,
    String negativeQuery,
    SearchConfiguration configuration,
    SearchEngineRequest request,
    int returned,
  ) {
    if (_completions.isClosed || requestId != _searchRequestId) return;
    final current = state;
    final completion = SearchCompletion(
      requestId: requestId,
      query: query,
      negativeQuery: negativeQuery,
      facets: request.facets,
      configuration: configuration,
      request: request,
      total: current.displayTotal,
      countsGroups: current.totalGroups != null,
      truncated: current.resultsTruncated,
      returned: returned,
    );
    _lastCompletion = completion;
    _completions.add(completion);
  }

  static Map<int, List<String>> _snapshotAlternatives(
    Map<int, List<String>>? values,
  ) => Map.unmodifiable({
    for (final entry in (values ?? const <int, List<String>>{}).entries)
      entry.key: List<String>.unmodifiable(entry.value),
  });

  static Map<String, Map<String, bool>> _snapshotOptions(
    Map<String, Map<String, bool>>? values,
  ) => Map.unmodifiable({
    for (final entry in (values ?? const <String, Map<String, bool>>{}).entries)
      entry.key: Map<String, bool>.unmodifiable(entry.value),
  });

  void _clearList() {
    _list = null;
    _appliedRequest = null;
    _reloadRows = false;
  }

  /// השורות לטעינה ברשימה של [length]: אלה שעל המסך ו-[_rowsAround] מכל צד.
  (int, int) _window(int length) {
    // המקום נשמר גם כשהרשימה התקצרה.
    final to = math.min(_wantedRows.to, length);
    final from = math.min(_wantedRows.from, to);
    return (
      math.max(0, from - _rowsAround),
      math.min(length, to + _rowsAround),
    );
  }

  Future<void> _onShowResultRows(
    ShowResultRows event,
    Emitter<SearchState> emit,
  ) async {
    _wantedRows = (from: event.from, to: event.to);
    final requestId = _searchRequestId;
    final list = _list;
    // בנייה מחדש של אותן שורות אינה ניסיון נוסף.
    if (list == null || _wantedRows == _failedRows) return;
    // חיפוש שנעצר באמצעו, וגם ההרצה החוזרת שלו נכשלה.
    final stopped = !list.complete && !state.isLoading;
    if (!stopped && _shownRowsLoaded) return;
    try {
      if (stopped || list.complete && !await _repository.isCurrent(list)) {
        if (requestId == _searchRequestId) await _searchAgain(emit);
        return;
      }
      if (requestId != _searchRequestId) return;
      await _loadRows(emit);
      if (requestId == _searchRequestId && _shownRowsLoaded) {
        _clearReadFailure();
      }
    } catch (e, stackTrace) {
      if (isClosed || requestId != _searchRequestId) return;
      if (e is SearchEndedError) {
        // חיפוש שעוד רץ מקבל את השגיאה בעצמו.
        if (!state.isLoading) await _searchAgain(emit);
        return;
      }
      _readFailed(e, stackTrace);
    }
  }

  /// השורות החסרות לא נקראו: המוצגות נשארות, והחסרות ייקראו כשהספרייה
  /// תיפתח. ההודעה מוצגת פעם אחת עד שהקריאה מצליחה.
  void _readFailed(Object error, StackTrace stackTrace) {
    debugPrint('❌ Reading result rows failed: $error\n$stackTrace');
    final first = _failedRows == null;
    _failedRows = _wantedRows;
    if (!first) return;
    _repository.opened.addListener(_onLibraryOpened);
    UiSnack.showError(LibraryMessages.loadMoreResultsError);
  }

  void _clearReadFailure() {
    if (_failedRows == null) return;
    _failedRows = null;
    _repository.opened.removeListener(_onLibraryOpened);
  }

  void _onLibraryOpened() {
    _clearReadFailure();
    if (!isClosed) add(ShowResultRows(_wantedRows.from, _wantedRows.to));
  }

  bool get _shownRowsLoaded {
    final rows = state.results;
    if (rows is! SearchResultRows) return true;
    final to = math.min(_wantedRows.to, rows.length);
    return !_reloadRows &&
        rows.holds(
          math.max(0, math.min(_wantedRows.from, to) - _rowsMargin),
          math.min(rows.length, to + _rowsMargin),
        );
  }

  /// קורא מהרשימה את השורות שסביב המוצג שאינן טעונות, ומשחרר את הרחוקות; אינו
  /// מריץ חיפוש. גלילה בזמן הקריאה ממשיכה אל המקום האחרון בלבד.
  Future<void> _loadRows(Emitter<SearchState> emit) async {
    final requestId = _searchRequestId;
    if (_rowsReadFor == requestId) return;
    _rowsReadFor = requestId;
    try {
      while (!_shownRowsLoaded) {
        final list = _list;
        if (list == null) return;
        final shown = state.results as SearchResultRows;
        final (from, to) = _window(shown.length);
        final kept = _reloadRows
            ? SearchResultRows(shown.length, 0, const [])
            : shown;
        _reloadRows = false;
        final rows = await kept.moveTo(from, to, list.rows);
        if (isClosed || emit.isDone || requestId != _searchRequestId) return;
        emit(
          state.copyWith(
            results: rows.withLength(state.results.length),
            filterQuery: state.filterQuery,
          ),
        );
        // רשימה שהחזירה פחות מכפי שהבטיחה אינה נקראת שוב ושוב.
        if (!rows.holds(from, to)) return;
      }
    } finally {
      if (_rowsReadFor == requestId) _rowsReadFor = null;
    }
  }

  Map<String, Object?> _describeQuery(
    String query,
    String negativeQuery,
    int facets, {
    Map<String, Map<String, bool>>? searchOptions,
    Map<int, List<String>>? alternativeWords,
    Map<String, String>? customSpacing,
  }) => ActiveLexicalSearches.describeQuery(
    query: query,
    negativeQuery: negativeQuery,
    mode: state.configuration.searchMode.name,
    searchOptions: searchOptions ?? const {},
    alternativeWords: alternativeWords ?? const {},
    customSpacing: customSpacing ?? const {},
    facets: facets,
    isRegex: UserRegexQuery.isValid(query),
  );

  void _onStopSearch(StopSearch event, Emitter<SearchState> emit) {
    if (isClosed || !state.isSlowSearch) return;
    _searchRequestId++;
    _cancelEngineSearch();
    _clearList();
    emit(
      state.copyWith(
        totalResults: 0,
        totalGroups: null,
        isLoading: false,
        isCounting: false,
        facetCountsPending: false,
        resultsTruncated: false,
        isSlowSearch: false,
        searchStopped: true,
      ),
    );
  }

  void _cancelSearchStream() {
    _cancelStream(_searchStream);
    _searchStream = null;
  }

  void _cancelStream(StreamIterator<SearchResultList>? stream) {
    if (stream == null) return;
    unawaited(
      stream.cancel().catchError((Object error) {
        debugPrint('Search stream cancellation failed: $error');
      }),
    );
  }

  void _cancelEngineSearch() {
    _replaceSearch();
    _cancelReplaced();
  }

  /// מפסיק לעקוב אחר החיפוש הרץ; במנוע הוא מבוטל ב-[_cancelReplaced].
  void _replaceSearch() {
    _slowSearchTimer?.cancel();
    _slowSearchTimer = null;
    _paintTrace?.cancel();
    _paintTrace = null;
    _tracked?.finish('cancelled');
    _tracked = null;
    if (_engineRequestId != null || _searchStream != null) {
      _replaced.add((id: _engineRequestId, stream: _searchStream));
    }
    _engineRequestId = null;
    _searchStream = null;
  }

  void _cancelReplaced() {
    for (final (:id, :stream) in _replaced) {
      if (id != null) {
        unawaited(
          _repository.cancelLexicalSearch(id).catchError((Object error) {
            debugPrint('Search cancel failed: $error');
          }),
        );
      }
      _cancelStream(stream);
    }
    _replaced.clear();
  }

  @override
  Future<void> close() {
    _searchRequestId++;
    _lastCompletion = null;
    _clearReadFailure();
    _cancelEngineSearch();
    unawaited(_completions.close());
    return super.close();
  }

  /// החיפוש האחרון של המשתמש עם אפשרויותיו, מול ההגדרות הנוכחיות.
  UpdateSearchQuery _rerunEvent({bool regroup = false}) {
    final last = _lastUserSearch;
    return UpdateSearchQuery(
      state.searchQuery,
      customSpacing: last?.customSpacing,
      alternativeWords: last?.alternativeWords,
      searchOptions: last?.searchOptions,
      negativeCustomSpacing: last?.negativeCustomSpacing,
      negativeAlternativeWords: last?.negativeAlternativeWords,
      negativeSearchOptions: last?.negativeSearchOptions,
      regroup: regroup,
    );
  }

  void _reSearch() => add(_rerunEvent());

  /// צילום סינכרוני של קלטי הספירה מתוך ה-state הנוכחי.
  _FacetRecountInputs _currentFacetRecountInputs() {
    return (
      scopeFacets: List<String>.from(state.searchScopeFacets),
      fuzzy: state.fuzzy,
      distance: state.distance,
      searchMode: state.configuration.searchMode,
      negativeQuery: state.negativeQuery,
      proximityScope: state.proximityScope,
      wordMatchMode: state.wordMatchMode,
      wordMatchCount: state.wordMatchCount,
      anyOrder: state.anyOrder,
      order: state.sortBy,
    );
  }

  /// חתימה של כל הקלטים שמשפיעים על תוצאת countByBook. חוסר-התאמה גורר
  /// לכל היותר ספירה מיותרת (הכיוון הבטוח), לכן הצפנת ה-JSON אינה ממוינת.
  String _facetRecountSignature(
    String query,
    UpdateSearchQuery event,
    _FacetRecountInputs inputs,
  ) {
    return [
      query,
      inputs.searchMode.name,
      inputs.fuzzy,
      inputs.distance,
      inputs.scopeFacets.join(','),
      event.negativeQuery ?? inputs.negativeQuery,
      inputs.proximityScope.name,
      inputs.wordMatchMode.name,
      inputs.wordMatchCount,
      inputs.anyOrder,
      jsonEncode(event.customSpacing ?? const <String, String>{}),
      jsonEncode(
        (event.alternativeWords ?? const <int, List<String>>{}).map(
          (k, v) => MapEntry(k.toString(), v),
        ),
      ),
      jsonEncode(event.searchOptions ?? const <String, Map<String, bool>>{}),
      jsonEncode(event.negativeCustomSpacing ?? const <String, String>{}),
      jsonEncode(
        (event.negativeAlternativeWords ?? const <int, List<String>>{}).map(
          (k, v) => MapEntry(k.toString(), v),
        ),
      ),
      jsonEncode(
        event.negativeSearchOptions ?? const <String, Map<String, bool>>{},
      ),
    ].join('|');
  }

  Future<void> _refreshFacetCountsForAllBooks(
    UpdateSearchQuery event,
    int requestId,
    int engineRequestId,
    String signature,
    _FacetRecountInputs inputs,
    Future<void> firstResultFrame,
  ) async {
    final query = event.query;
    final negativeQuery = event.negativeQuery ?? inputs.negativeQuery;
    if (query.isEmpty) return;
    if (requestId != _searchRequestId) return;

    // סופר ברמת ספר במנוע עצמו, בלי למשוך עשרות אלפי snippets לדארט.
    // הקלטים מגיעים מהצילום שנלקח עם החתימה — לא מ-state שאולי השתנה מאז.
    final Map<String, int> bookCounts;
    try {
      bookCounts = await TantivyDataProvider.instance.countByBook(
        SearchQueryBuilder.engineQuery(query),
        inputs.scopeFacets,
        fuzzy: inputs.fuzzy,
        distance: inputs.distance,
        negativeQuery: SearchQueryBuilder.sanitizeQuery(negativeQuery),
        negativeDistance: inputs.distance,
        scope: inputs.proximityScope,
        negativeScope: inputs.proximityScope,
        searchMode: inputs.searchMode,
        wordMatchMode: inputs.wordMatchMode,
        wordMatchCount: inputs.wordMatchCount,
        anyOrder:
            SearchConfiguration(
              searchMode: inputs.searchMode,
              proximityScope: inputs.proximityScope,
              wordMatchMode: inputs.wordMatchMode,
              anyOrder: inputs.anyOrder,
            ).appliesAnyOrder(
              customSpacing: event.customSpacing ?? const {},
              query: query,
            ),
        customSpacing: event.customSpacing,
        alternativeWords: event.alternativeWords,
        searchOptions: event.searchOptions,
        negativeCustomSpacing: event.negativeCustomSpacing,
        negativeAlternativeWords: event.negativeAlternativeWords,
        negativeSearchOptions: event.negativeSearchOptions,
        order: inputs.order,
        cancelRequestId: engineRequestId,
      );
    } catch (e, stackTrace) {
      // העדכון רץ ב-unawaited: בלי ה-catch שגיאת max expansions של המנוע בורחת
      // כחריגה אסינכרונית. החיפוש הראשי כבר מציג עליה toast, ולכן כאן רק לוג.
      debugPrint('❌ Facet count refresh failed: $e\n$stackTrace');
      if (!isClosed && requestId == _searchRequestId) {
        // בהרצה חוזרת נשארות הספירות הקודמות; בחיפוש חדש הן כבר ריקות.
        add(ReplaceFacetCounts(state.facetCounts, requestId: requestId));
      }
      return;
    }

    await _publishBookCounts(
      bookCounts,
      requestId,
      signature,
      firstResultFrame,
    );
  }

  Future<void> _publishBookCounts(
    Map<String, int> bookCounts,
    int requestId,
    String signature,
    Future<void> firstResultFrame,
  ) async {
    if (requestId != _searchRequestId) return;
    final version = ++_facetAggregationVersion;
    bool stale() =>
        isClosed ||
        requestId != _searchRequestId ||
        version != _facetAggregationVersion ||
        state.errorMessage != null;
    try {
      await firstResultFrame;
      if (stale()) return;
      final library = await DataRepository.instance.library;
      if (stale()) return;
      final aggregated = FacetHelper.buildFacetCountsFromBookCounts(
        bookCounts,
        _booksByIndexedFilePathFor(library),
      );
      add(
        ReplaceFacetCounts(
          aggregated,
          requestId: requestId,
          signature: signature,
        ),
      );
    } catch (error, stack) {
      // כשל בטעינת הקטלוג צריך להשאיר את תוצאות החיפוש עצמן זמינות.
      debugPrint('Facet aggregation failed: $error\n$stack');
      if (!stale()) {
        add(ReplaceFacetCounts(state.facetCounts, requestId: requestId));
      }
    }
  }

  /// שדה "איתור ספר" בחלונית סינון התוצאות. הסינון עצמו מתבצע ב-
  /// [SearchNavigationTree] מול הספרים שיש להם תוצאות, ישירות מטקסט השדה —
  /// ולכן כאן רק מפרסמים את השאילתה כדי שהעץ ייבנה מחדש. סינכרוני בכוונה:
  /// חיפוש ספרייה כאן היה שורף שנייה של CPU בכל תו ומעכב את רענון העץ עד
  /// שהסתיים.
  void _onUpdateFilterQuery(
    UpdateFilterQuery event,
    Emitter<SearchState> emit,
  ) {
    emit(state.copyWith(filterQuery: event.query));
  }

  void _onClearFilter(
    ClearFilter event,
    Emitter<SearchState> emit,
  ) {
    emit(
      state.copyWith(
        filterQuery: null,
      ),
    );
  }

  void _onUpdateDistance(
    UpdateDistance event,
    Emitter<SearchState> emit,
  ) {
    if (!_updateDistanceConfiguration(event.distance, emit)) {
      return;
    }
    _reSearch();
  }

  void _onUpdateDistanceWithoutSearch(
    UpdateDistanceWithoutSearch event,
    Emitter<SearchState> emit,
  ) {
    _updateDistanceConfiguration(event.distance, emit);
  }

  void _onUpdateProximityScopeWithoutSearch(
    UpdateProximityScopeWithoutSearch event,
    Emitter<SearchState> emit,
  ) {
    _updateProximityScopeConfiguration(event.scope, emit);
  }

  bool _updateProximityScopeConfiguration(
    SearchScope scope,
    Emitter<SearchState> emit,
  ) {
    final newConfig = state.configuration.copyWith(proximityScope: scope);
    if (newConfig == state.configuration) {
      return false;
    }

    emit(state.copyWith(configuration: newConfig));
    return true;
  }

  void _onUpdateWordMatchMode(
    UpdateWordMatchMode event,
    Emitter<SearchState> emit,
  ) {
    if (!_updateWordMatchConfiguration(event.mode, event.count, emit)) {
      return;
    }
    _reSearch();
  }

  void _onUpdateWordMatchModeWithoutSearch(
    UpdateWordMatchModeWithoutSearch event,
    Emitter<SearchState> emit,
  ) {
    _updateWordMatchConfiguration(event.mode, event.count, emit);
  }

  bool _updateWordMatchConfiguration(
    WordMatchMode mode,
    int? count,
    Emitter<SearchState> emit,
  ) {
    final newConfig = state.configuration.copyWith(
      wordMatchMode: mode,
      wordMatchCount: count,
    );
    if (newConfig == state.configuration) {
      return false;
    }

    emit(state.copyWith(configuration: newConfig));
    return true;
  }

  void _onUpdateWordOrder(UpdateWordOrder event, Emitter<SearchState> emit) {
    if (!_updateWordOrderConfiguration(event.anyOrder, emit)) return;
    _reSearch();
  }

  void _onUpdateWordOrderWithoutSearch(
    UpdateWordOrderWithoutSearch event,
    Emitter<SearchState> emit,
  ) {
    _updateWordOrderConfiguration(event.anyOrder, emit);
  }

  bool _updateWordOrderConfiguration(bool anyOrder, Emitter<SearchState> emit) {
    if (anyOrder == state.anyOrder) return false;
    emit(
      state.copyWith(
        configuration: state.configuration.copyWith(anyOrder: anyOrder),
      ),
    );
    return true;
  }

  void _onToggleSearchMode(
    ToggleSearchMode event,
    Emitter<SearchState> emit,
  ) {
    // מעבר בין שלושת המצבים: מתקדם -> מדוייק -> מקורב -> מתקדם
    SearchMode newMode;
    switch (state.configuration.searchMode) {
      case SearchMode.advanced:
        newMode = SearchMode.exact;
        break;
      case SearchMode.exact:
        newMode = SearchMode.fuzzy;
        break;
      case SearchMode.fuzzy:
        newMode = SearchMode.advanced;
        break;
    }

    final newConfig = state.configuration.copyWith(
      searchMode: newMode,
      distance: _resolveDistanceForModeChange(
        state.configuration.searchMode,
        newMode,
        state.configuration.distance,
      ),
    );
    emit(state.copyWith(configuration: newConfig));
    _reSearch();
  }

  void _onSetSearchMode(
    SetSearchMode event,
    Emitter<SearchState> emit,
  ) {
    if (!_updateSearchModeConfiguration(event.searchMode, emit)) {
      return;
    }

    _reSearch();
  }

  void _onSetSearchModeWithoutSearch(
    SetSearchModeWithoutSearch event,
    Emitter<SearchState> emit,
  ) {
    _updateSearchModeConfiguration(event.searchMode, emit);
  }

  void _onUpdatePluginSearchSelectionsWithoutSearch(
    UpdatePluginSearchSelectionsWithoutSearch event,
    Emitter<SearchState> emit,
  ) {
    final selections = Map<String, bool>.unmodifiable(event.selections);
    final newConfig = state.configuration.copyWith(
      pluginSearchSelections: selections,
    );
    if (newConfig == state.configuration) return;
    emit(state.copyWith(configuration: newConfig));
  }

  bool _updateDistanceConfiguration(int distance, Emitter<SearchState> emit) {
    final effectiveDistance = state.configuration.searchMode == SearchMode.fuzzy
        ? distance.clamp(0, kMaxFuzzyDistance).toInt()
        : distance;
    final newConfig = state.configuration.copyWith(distance: effectiveDistance);
    if (newConfig == state.configuration) {
      return false;
    }

    emit(state.copyWith(configuration: newConfig));
    return true;
  }

  bool _updateSearchModeConfiguration(
    SearchMode searchMode,
    Emitter<SearchState> emit,
  ) {
    final newConfig = state.configuration.copyWith(
      searchMode: searchMode,
      distance: _resolveDistanceForModeChange(
        state.configuration.searchMode,
        searchMode,
        state.configuration.distance,
      ),
    );

    if (newConfig == state.configuration) {
      return false;
    }

    emit(state.copyWith(configuration: newConfig));
    return true;
  }

  void _onAddFacet(
    AddFacet event,
    Emitter<SearchState> emit,
  ) {
    final newFacets = List<String>.from(state.currentFacets);
    if (!newFacets.contains(event.facet)) {
      debugPrint('➕ AddFacet: ${event.facet} (before=$newFacets)');
      newFacets.add(event.facet);
      final newConfig = state.configuration.copyWith(currentFacets: newFacets);
      emit(state.copyWith(configuration: newConfig));
      _reSearch();
    }
  }

  void _onRemoveFacet(
    RemoveFacet event,
    Emitter<SearchState> emit,
  ) {
    final newFacets = List<String>.from(state.currentFacets);
    if (newFacets.contains(event.facet)) {
      debugPrint('➖ RemoveFacet: ${event.facet} (before=$newFacets)');
      newFacets.remove(event.facet);
      // ביטול הסינון האחרון חוזר לכל ההיקף; רשימה ריקה הייתה נקראת בחיפוש
      // כ"אין במה לחפש" ומציגה "אין תוצאות" בלי לפנות למנוע.
      if (newFacets.isEmpty) {
        newFacets.addAll(
          state.hasScopedFacetFilter ? state.searchScopeFacets : const ['/'],
        );
      }
      final newConfig = state.configuration.copyWith(currentFacets: newFacets);
      emit(state.copyWith(configuration: newConfig));
      _reSearch();
    }
  }

  void _onSetFacet(
    SetFacet event,
    Emitter<SearchState> emit,
  ) {
    // בחיפוש בהיקף מוגבל הלחיצה נחתכת עם ההיקף — החלפה גורפת הייתה בורחת
    // ממנו ומחזירה תוצאות שהעץ (שסופר בתוך ההיקף) מעולם לא הראה.
    final effectiveFacets = state.hasScopedFacetFilter
        ? intersectFacetWithScope(event.facet, state.searchScopeFacets)
        : [event.facet];
    final newConfig = state.configuration.copyWith(
      currentFacets: effectiveFacets,
    );
    // SetFacet נושא רק את הפרמטרים החיוביים; השליליים נשמרים מהחיפוש האחרון
    // כדי שלחיצה על קטגוריה לא תאבד אותם.
    final last = _lastUserSearch;
    final searchEvent = UpdateSearchQuery(
      state.searchQuery,
      customSpacing: event.customSpacing,
      alternativeWords: event.alternativeWords,
      searchOptions: event.searchOptions,
      negativeCustomSpacing: last?.negativeCustomSpacing,
      negativeAlternativeWords: last?.negativeAlternativeWords,
      negativeSearchOptions: last?.negativeSearchOptions,
    );
    emit(state.copyWith(configuration: newConfig));
    add(searchEvent);
  }

  /// האם [child] נמצא בתוך היקף ה-facet של [parent] (או שווה לו).
  static bool facetContains(String parent, String child) =>
      parent == '/' || child == parent || child.startsWith('$parent/');

  /// חיתוך [facet] עם [scopeFacets] שומר את הצד הצר בכל ענף.
  /// ענף זר שהעץ הציג נשמר כפי שהוא כדי לא לרוקן את הבחירה.
  static List<String> intersectFacetWithScope(
    String facet,
    List<String> scopeFacets,
  ) {
    final intersection = <String>{
      for (final scopeFacet in scopeFacets)
        if (facetContains(facet, scopeFacet))
          scopeFacet
        else if (facetContains(scopeFacet, facet))
          facet,
    };
    return intersection.isEmpty ? [facet] : intersection.toList();
  }

  void _onSetFacetsWithoutSearch(
    SetFacetsWithoutSearch event,
    Emitter<SearchState> emit,
  ) {
    final newConfig = state.configuration.copyWith(
      currentFacets: event.facets,
      searchScopeFacets: event.keepScope
          ? null
          : FacetHelper.withoutPersonalNotesFacet(
              event.facets,
              state.searchScopeFacets,
            ),
    );
    emit(state.copyWith(configuration: newConfig));
  }

  void _onUpdateSortOrder(
    UpdateSortOrder event,
    Emitter<SearchState> emit,
  ) {
    final newConfig = state.configuration.copyWith(sortBy: event.order);
    SearchDefaults.saveSortOrderDefault(event.order);
    emit(state.copyWith(configuration: newConfig));
    _reSearch();
  }

  void _onUpdateResultGrouping(
    UpdateResultGrouping event,
    Emitter<SearchState> emit,
  ) {
    // השמירה קודמת ל-early return: בטאב משוחזר ה-state עשוי כבר להיות במצב
    // שנבחר, ובחירת המשתמש עדיין צריכה להיות זו שתיזכר לחיפוש הבא.
    SearchDefaults.saveResultGroupingDefault(event.grouping);
    if (event.grouping == state.configuration.resultGrouping) return;
    final newConfig = state.configuration.copyWith(
      resultGrouping: event.grouping,
    );
    emit(state.copyWith(configuration: newConfig, totalGroups: null));
    add(_rerunEvent(regroup: true));
  }

  void _onResetSearch(
    ResetSearch event,
    Emitter<SearchState> emit,
  ) {
    _searchRequestId++;
    _lastCompletion = null;
    _cancelEngineSearch();
    _facetCountsSignature = null;
    _clearList();
    _lastUserSearch = null;
    emit(const SearchState());
  }

  void _onUpdateFacetCounts(
    UpdateFacetCounts event,
    Emitter<SearchState> emit,
  ) {
    debugPrint(
      '📝 Updating facet counts: ${event.facetCounts.entries.where((e) => e.value > 0).map((e) => '${e.key}: ${e.value}').join(', ')}',
    );
    final newFacetCounts = event.facetCounts.isEmpty
        ? <String, int>{} // אם מעבירים מפה ריקה, מנקים הכל
        : {...state.facetCounts, ...event.facetCounts};
    emit(
      state.copyWith(
        facetCounts: newFacetCounts,
      ),
    );
    debugPrint('📊 Total facets in state: ${newFacetCounts.length}');
    if (newFacetCounts.isNotEmpty) {
      debugPrint(
        '📋 All cached facets: ${newFacetCounts.keys.take(10).join(', ')}...',
      );
    } else {
      debugPrint('🧹 Facet counts cleared');
    }
  }

  void _onReplaceFacetCounts(
    ReplaceFacetCounts event,
    Emitter<SearchState> emit,
  ) {
    // התעלמות מספירות של חיפוש שכבר הוחלף בזמן שה-event המתין בתור.
    if (event.requestId != _searchRequestId) return;
    // החתימה נשמרת רק כשהספירות באמת נכנסות ל-state, כדי שהדילוג על ספירה
    // חוזרת לעולם לא יסתמך על ספירות שנזרקו בגלל requestId ישן.
    _facetCountsSignature = event.signature;
    emit(
      state.copyWith(facetCounts: event.facetCounts, facetCountsPending: false),
    );
  }

  /// הספר האמיתי של תוצאת חיפוש לפי שדה ה-filePath של המסמך — מפתח יציב
  /// שאינו תלוי בסדר הקטלוג בזמן האינדוקס ('uid:5'/'id:5' או נתיב PDF).
  ///
  /// פתיחה לפי כותרת בלבד מאבדת את זהות הספר (isUserBook/categoryId),
  /// וספר אישי שכותרתו זהה לספר רשמי היה נפתח כרשמי. [indexedTitle] היא
  /// הכותרת מאותו מסמך, לאימות מול הקטלוג. [IndexedBookResolution.isStale]
  /// מונע נפילה לפי כותרת כשמסמך האינדקס כבר אינו שייך לספר שבקטלוג —
  /// כולל מפתח יציב שנעלם (סריקה מחדש של ספרים אישיים מקצה מזהים חדשים).
  /// רק מפתח legacy בפורמט נתיב ממשיך ליפול לפתיחה לפי כותרת.
  ///
  /// אימות זהות בלבד — בלי השוואת טביעת אצבע: החתימה הקנונית כוללת את
  /// הסדר הקטלוגי, שמשתנה בכל הוספת/הסרת ספר וחסם פתיחת תוצאות תקינות.
  Future<IndexedBookResolution> resolveBookForIndexedPath(
    String indexedFilePath, {
    required String indexedTitle,
  }) async {
    final isStableKey =
        indexedFilePath.startsWith('id:') ||
        indexedFilePath.startsWith('uid:') ||
        indexedFilePath.startsWith('ext:');
    final library = await DataRepository.instance.library;
    final book = _booksByIndexedFilePathFor(library)[indexedFilePath];
    if (book == null) return (book: null, isStale: isStableKey);
    if (book.title != indexedTitle) return (book: null, isStale: true);
    return (book: book, isStale: false);
  }

  /// מפת המפתח היציב של האינדקס → ספר, במטמון לכל עוד הספרייה לא הוחלפה.
  Map<String, Book> booksByIndexedFilePath(Library library) =>
      _booksByIndexedFilePathFor(library);

  Map<String, Book> _booksByIndexedFilePathFor(Library library) {
    final cached = _booksByIndexedFilePathCache;
    if (cached != null && identical(library, _resolveCacheLibrary)) {
      return cached;
    }
    final books = _buildBooksByIndexedFilePath(library);
    _resolveCacheLibrary = library;
    _booksByIndexedFilePathCache = books;
    return books;
  }

  Library? _resolveCacheLibrary;
  Map<String, Book>? _booksByIndexedFilePathCache;

  @visibleForTesting
  static Map<String, Book> bookForIndexedFilePathMap(Library library) =>
      _buildBooksByIndexedFilePath(library);

  static Map<String, Book> _buildBooksByIndexedFilePath(Library library) {
    final booksByIndexedFilePath = <String, Book>{};

    for (final book in library.getIndexableBooks()) {
      booksByIndexedFilePath.putIfAbsent(
        BookIdentity.indexedFilePath(book),
        () => book,
      );
    }

    return booksByIndexedFilePath;
  }
}
