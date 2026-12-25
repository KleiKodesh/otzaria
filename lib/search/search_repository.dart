import 'package:flutter/foundation.dart' show Listenable, visibleForTesting;
import 'package:otzaria/search/models/search_engine_types.dart';
import 'package:otzaria/search/models/search_result_list.dart';
import 'package:otzaria/search/models/search_configuration.dart'
    show SearchMode;
import 'package:otzaria/data/data_providers/tantivy_data_provider.dart';
import 'package:otzaria/search/search_engine_gateway.dart';
import 'package:otzaria/search/seforim/seforim_backend.dart';

export 'package:otzaria/search/search_engine_gateway.dart'
    show SearchEngineRequest;

/// התוכן או הסדר של האינדקס אינם אלה שהתוצאות המוצגות נמצאו בהם.
class SearchSnapshotChanged implements Exception {
  const SearchSnapshotChanged();
}

/// Performs a search operation across indexed texts.
class SearchRepository {
  final SearchEngineGateway _gateway;
  final Future<SearchEngineOperations> Function()? _engineProvider;

  const SearchRepository({
    this._gateway = const SearchEngineGateway(),
    this._engineProvider,
  });

  Future<SearchEngineOperations> _engine() async {
    final provider = _engineProvider;
    if (provider != null) return provider();

    return engineOperations();
  }

  /// The app's search engine operations (the seforim engine).
  static Future<SearchEngineOperations> engineOperations() =>
      (debugEngine ?? SeforimBackend.instance.operations)();

  /// Replaces the seforim engine for every repository without its own
  /// provider (widget tests that search through the app's own blocs).
  @visibleForTesting
  static Future<SearchEngineOperations> Function()? debugEngine;

  /// מריץ את [request] פעם אחת ומוסר את רשימת התוצאות, ארוכה יותר ככל
  /// שנמצאות עוד ולבסוף שלמה עם הספירות; ראו [SearchEngineOperations.search].
  /// השורות המוצגות נקראות מהרשימה.
  Stream<SearchResultList> searchLists(SearchEngineRequest request) async* {
    yield* _gateway.search(await _engine(), request);
  }

  /// השורות הראשונות של [request], עד [SearchEngineRequest.limit] (0 — כולן).
  Future<List<SearchResult>> searchTexts(SearchEngineRequest request) async =>
      _gateway.firstRows(await _engine(), request);

  /// האם האינדקס שבו נמצאה [list] הוא עדיין האינדקס הנוכחי.
  Future<bool> isCurrent(SearchResultList list) async {
    final snapshot = list.snapshot;
    if (snapshot == null) return true;
    final engine = await _engine();
    return engine is SearchSnapshotEngineOperations &&
        await (engine as SearchSnapshotEngineOperations).searchSnapshot() ==
            snapshot;
  }

  /// מודיע כשהספרייה נפתחה: מה שנכשל בזמן שמסד הנתונים היה סגור ניתן לקריאה.
  Listenable get opened => SeforimBackend.instance.opened;

  /// תבנית לקורא PDF: צורת השאילתה (הדגשת מילים בעמוד).
  Future<HighlightPattern?> preparePdfWordHighlightPattern(
    SearchEngineRequest request, {
    required String indexedFilePath,
  }) async {
    if (indexedFilePath.isEmpty) return null;
    final indexed = IndexHighlightRequests.indexHighlightRequest(request);
    if (indexed == null || indexed.searchMode != SearchMode.advanced) {
      return null;
    }
    return HighlightPattern.of(
      generateHighlightPattern(
        query: indexed.query,
        distance: indexed.distance < 0 ? 0 : indexed.distance,
        customSpacing: indexed.customSpacing,
        alternativeWords: indexed.alternativeWords,
        searchOptions: indexed.searchOptions,
        anyOrder: indexed.anyOrder,
      ),
    );
  }

  /// חיפוש חכם בסדר הספר, בלי חיתוך לפי דירוג סמנטי.
  Future<List<SearchResult>> searchSmartLexical(
    SearchEngineRequest request,
  ) async => _gateway.firstSmartRows(await _engine(), request);

  /// עוצר במנוע את קריאות החיפוש שנשאו את [requestId] (זרם, ספירות, `/…/`).
  /// לא נוגע במנוע שעוד לא נפתח.
  Future<void> cancelLexicalSearch(int requestId) async {
    final provider = _engineProvider;
    if (provider == null) {
      return TantivyDataProvider.instance.cancelLexicalSearch(requestId);
    }
    await (await provider()).cancelLexicalSearch(requestId);
  }
}
