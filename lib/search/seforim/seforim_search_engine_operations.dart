// SearchEngineOperations on the KleiKodesh seforim engine (seforim-engine
// branch). One engine search per request, kept by the library
// (SeforimLibrary.search): the list, the exact totals and the per-book counts
// come from it, and so do another grouping and the same request again. Only
// the rows shown are read (SeforimLibrary.rows), with their snippets and
// marks from the engine's located window.
import 'dart:async';

import 'package:flutter/foundation.dart' show visibleForTesting;

import 'package:otzaria/search/models/search_engine_types.dart';
import 'package:otzaria/search/models/search_match_policy.dart'
    show SearchQuerySemantics;

import 'package:otzaria/library/hidden/hidden_library_store.dart';
import 'package:otzaria/models/books.dart' show PdfBook;
import 'package:otzaria/search/models/search_configuration.dart'
    show SearchMode;
import 'package:otzaria/search/models/search_result_list.dart';
import 'package:otzaria/search/search_engine_gateway.dart';
import 'package:otzaria_search/seforim_db.dart' as sdb;
import 'package:otzaria_search/otzaria_search.dart' as se;

import 'request_translation.dart' as tr;
import 'seforim_backend.dart';
import 'seforim_highlight_prime.dart';

class SeforimSearchEngineOperations extends SearchEngineOperations
    implements SearchSnapshotEngineOperations {
  SeforimSearchEngineOperations(this._lib, this._catalog, this._snapshot);

  final sdb.SeforimLibrary _lib;
  final BookCatalog _catalog;
  final String _snapshot;
  static final _cancels = <int, (se.SearchCancelToken, int)>{};
  static final _cancelled = <int>{};
  static Set<int>? _baseBooks;

  @override
  Future<String> searchSnapshot() async => _snapshot;

  // ---- request translation (dart/otzaria_demo's mapping) ----

  /// Otzaria's `{word}_{index}` option keys by word index.
  static Map<int, Set<String>> wordOptions(Map<String, Map<String, bool>> m) {
    final out = <int, Set<String>>{};
    for (final e in m.entries) {
      final i = int.tryParse(e.key.substring(e.key.lastIndexOf('_') + 1));
      if (i == null) continue;
      out[i] = {
        for (final o in e.value.entries)
          if (o.value) o.key,
      };
    }
    return out;
  }

  static Map<int, int>? _spacing(Map<String, String> m) {
    if (m.isEmpty) return null;
    final out = <int, int>{};
    for (final e in m.entries) {
      final i = int.tryParse(e.key.split('-').first);
      final v = int.tryParse(e.value.trim());
      if (i != null && v != null) out[i] = v < 0 ? 0 : v;
    }
    return out;
  }

  /// The fuzzy mode's edit distance: the request's distance clamped to
  /// 0..2 (Otzaria's `_fuzzyDistance`, kMaxFuzzyDistance = 2).
  static int fuzzyDistanceOf(int distance) => distance.clamp(0, 2).toInt();

  /// The app's in-book ranges (book key, lines `start` up to `end`, end
  /// excluded, null = to the book's end) as the engine's inclusive
  /// `(bookId, firstLineIndex, lastLineIndex)`: the library book or the
  /// user document of that key.
  @visibleForTesting
  static List<(int, int, int)>? lineRangesFor(
    BookCatalog catalog,
    List<BookLineRange>? ranges,
  ) {
    if (ranges == null) return null;
    return [
      for (final x in ranges)
        for (final id in catalog.booksOfKeys({x.filePath}))
          if (!sdb.isVirtualId(id))
            (id, x.start, x.end == null ? _lastLine : x.end! - 1),
    ];
  }

  /// "To the book's end" for an open range.
  static const _lastLine = 0x7fffffff;

  se.SearchOptions options(SearchEngineRequest r) {
    final mode = switch (r.searchMode) {
      SearchMode.exact => tr.SearchMode.exact,
      SearchMode.advanced => tr.SearchMode.advanced,
      SearchMode.fuzzy => tr.SearchMode.fuzzy,
    };
    final t = tr.OtzariaSearch(
      query: r.query,
      mode: mode,
      wordOptions: wordOptions(r.searchOptions),
      alternativeWords: r.alternativeWords,
      distance: r.distance,
      fuzzyDistance: fuzzyDistanceOf(r.distance),
      anyOrder: r.anyOrder,
      wordMatchMode: switch (r.wordMatchMode) {
        WordMatchMode.all => tr.WordMatchMode.all,
        WordMatchMode.anyWord => tr.WordMatchMode.anyWord,
        WordMatchMode.mostWords => tr.WordMatchMode.mostWords,
        WordMatchMode.atLeast => tr.WordMatchMode.atLeast,
      },
      wordMatchCount: r.wordMatchCount ?? 1,
      customSpacing: _spacing(r.customSpacing),
      negativeQuery: r.negativeQuery,
      // Otzaria's negativeDistance (the bloc passes the positive distance)
      negativeDistance: r.negativeDistance,
      negativeScope: switch (r.negativeScope) {
        SearchScope.wordDistance => tr.NegativeScope.wordDistance,
        SearchScope.sameParagraph => tr.NegativeScope.sameParagraph,
        SearchScope.sameSection => tr.NegativeScope.sameSection,
      },
      negativeWordOptions: wordOptions(r.negativeSearchOptions),
      negativeAlternativeWords: r.negativeAlternativeWords,
      negativeCustomSpacing: _spacing(r.negativeCustomSpacing),
      // the positive scope (advanced mode): a distance, the whole line, or
      // the whole section; the profile also decides cross-line matching
      scope: mode != tr.SearchMode.advanced
          ? tr.ProximityScope.wordDistance
          : switch (r.scope) {
              SearchScope.wordDistance => tr.ProximityScope.wordDistance,
              SearchScope.sameParagraph => tr.ProximityScope.sameParagraph,
              SearchScope.sameSection => tr.ProximityScope.sameSection,
            },
      // an in-book search: the engine resolves the book's lines, so the
      // limit counts only lines in range
      lineRanges: lineRangesFor(_catalog, r.lineRanges),
      // nikud / te'amim as typed: vocalized walks on the keep-marks index
      marksIndex: SeforimBackend.indexOptions.keepMarks,
      positionsIndex: SeforimBackend.indexOptions.positions,
      globalOptions: {
        if (r.matchNikud) tr.OtzariaOption.nikud: true,
        if (r.matchTaamim) tr.OtzariaOption.teamim: true,
      },
      // Otzaria's lexicons, where its engine applies them
      translations: SeforimBackend.instance.translations,
      acronymLexicon: SeforimBackend.instance.acronyms,
      magicDictionary: mode == tr.SearchMode.fuzzy
          ? SeforimBackend.instance.magicDictionary
          : null,
    );
    final o = t.toOptions();
    // hidden library books stay out of the search (Otzaria drops them from
    // its index); an in-book search has its line ranges instead
    if (r.lineRanges == null) {
      o.books = _catalog.booksFor(
        r.facets,
        hidden: const HiddenLibraryStore().load(),
      );
    }
    switch (r.order) {
      case ResultsOrder.relevance:
        o.order = se.ResultsOrder.relevance;
        o.baseBooks.addAll(
          _baseBooks ??= (_lib.source as sdb.SeforimSqlDb).baseBooks(),
        );
      case ResultsOrder.generation:
        o.order = se.ResultsOrder.generation;
        o.bookGenerations.addAll(SeforimBackend.instance.generations);
      case ResultsOrder.catalogue:
        o.order = se.ResultsOrder.catalog;
    }
    return o;
  }

  /// The opened book's index highlight pattern from the engine's matched
  /// terms (a search primes it too; a restored tab primes it alone).
  @override
  void primeHighlightPattern(SearchEngineRequest request) => unawaited(
    SeforimHighlightPrime.prime(
      request,
      SearchQuerySemantics.regular,
      options: options,
      worker: _lib.worker,
    ),
  );

  @override
  void primeSmartHighlightPattern(SearchEngineRequest request) => unawaited(
    SeforimHighlightPrime.prime(
      request,
      SearchQuerySemantics.smart,
      options: options,
      worker: _lib.worker,
    ),
  );

  se.SearchCancelToken? _token(SearchEngineRequest r) {
    final id = r.cancelRequestId;
    if (id == null) return null;
    final e = _cancels[id];
    final t = e?.$1 ?? se.SearchCancelToken();
    _cancels[id] = (t, (e?.$2 ?? 0) + 1);
    if (_cancelled.contains(id)) t.cancel();
    return t;
  }

  void _release(SearchEngineRequest r, se.SearchCancelToken? t) {
    final id = r.cancelRequestId;
    final e = id == null ? null : _cancels[id];
    if (e == null || !identical(e.$1, t)) return;
    if (e.$2 <= 1) {
      _cancels.remove(id);
    } else {
      _cancels[id!] = (e.$1, e.$2 - 1);
    }
  }

  @override
  Future<void> cancelLexicalSearch(int requestId) async {
    // a cancel before the search starts is remembered (ids are not reused)
    _cancelled.add(requestId);
    if (_cancelled.length > 256) _cancelled.remove(_cancelled.first);
    _cancels[requestId]?.$1.cancel();
  }

  // ---- results ----

  static final _tag = RegExp(r'<[^>]*>');

  static String _plain(String html) => html
      .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), ' ')
      .replaceAll(_tag, '');

  /// The snippet as the results page expects it: HTML with `<mark>` around
  /// the matched words (the engine's marks), other tags dropped, ellipses
  /// for a cut window, the plain context around a short window.
  static String snippetHtml(sdb.SearchHit h) {
    final s = h.snippet;
    if (s == null) return _plain(h.text);
    final text = h.text;
    final out = StringBuffer();
    if (h.before.isNotEmpty) out.write('${_plain(h.before)} ');
    if (s.leadingEllipsis) out.write('... ');
    var at = s.start;
    // a window that starts inside a tag: skip to its end
    final lead = text.substring(s.start, s.end);
    final gt = lead.indexOf('>'), lt = lead.indexOf('<');
    if (gt >= 0 && (lt < 0 || gt < lt)) at = s.start + gt + 1;
    final marks = [...s.marks]..sort((a, b) => a.start.compareTo(b.start));
    for (final m in marks) {
      if (m.start < at || m.start + m.length > s.end) continue;
      out.write(_plain(text.substring(at, m.start)).replaceAll('\n', ' '));
      out.write(
        '<mark>${_plain(text.substring(m.start, m.start + m.length))}</mark>',
      );
      at = m.start + m.length;
    }
    // a window that cut a tag in half: drop the half tag
    var tail = text.substring(at, s.end).replaceAll('\n', ' ');
    final open = tail.lastIndexOf('<');
    if (open > tail.lastIndexOf('>')) tail = tail.substring(0, open);
    out.write(_plain(tail));
    if (s.trailingEllipsis) out.write(' ...');
    if (h.after.isNotEmpty) out.write(' ${_plain(h.after)}');
    return out.toString();
  }

  /// Where a hit opens, as the old engine's results say it: a user PDF at
  /// its page (0-based; the viewer opens page + 1), a user text book at its
  /// line, a footnote at its source line, a library line at its line index.
  Future<(int segment, bool isPdf, String key)> _place(
    int lineId,
    int bookId,
    int lineIndex,
    sdb.UserLineSource? user,
  ) async {
    final book = _catalog.of(bookId);
    if (user != null) {
      // a document the catalogue does not know yet: its key's extension says
      final pdf = book != null
          ? book.book is PdfBook
          : user.key.toLowerCase().endsWith('.pdf');
      return (pdf ? user.locator : user.line, pdf, book?.key ?? user.key);
    }
    var segment = lineIndex;
    if (sdb.isVirtualId(lineId)) {
      // a footnote opens at its source line
      final src = sdb.noteSourceOf(lineId)!.sourceLineId;
      segment = (await _lib.source.lineLocations([src]))[src]?.lineIndex ?? 0;
    }
    return (segment, false, book?.key ?? 'id:$bookId');
  }

  /// A grouped hit's sibling opens as a hit does (a user PDF at its page).
  Future<MergedSibling> _sibling(sdb.GroupSibling x) async {
    final (segment, isPdf, key) = await _place(
      x.lineId,
      x.bookId,
      x.lineIndex,
      x.userSource,
    );
    return MergedSibling(
      title: _catalog.of(x.bookId)?.book.title ?? x.bookTitle,
      reference: x.reference,
      id: BigInt.from(x.lineId),
      segment: BigInt.from(segment),
      isPdf: isPdf,
      filePath: key,
    );
  }

  Future<SearchResult> _result(sdb.SearchHit h) async {
    final book = _catalog.of(h.bookId);
    final (segment, isPdf, key) = await _place(
      h.lineId,
      h.bookId,
      h.lineIndex,
      h.userSource,
    );
    return SearchResult(
      title: book?.book.title ?? h.bookTitle,
      reference: h.reference,
      text: snippetHtml(h),
      id: BigInt.from(h.lineId),
      segment: BigInt.from(segment),
      isPdf: isPdf,
      filePath: key,
      mergedCount: h.groupSize,
      merged: [
        for (final x in h.siblings) await _sibling(x),
      ],
      textStatus: h.snippet == null ? TextStatus.stale : TextStatus.ok,
      continuesToNextLine: h.nextLineId != null,
    );
  }

  Map<String, int> _bookCounts(se.HitCounts c) {
    final out = <String, int>{};
    for (final e in c.byBook.entries) {
      final key = _catalog.of(e.key)?.key ?? 'id:${e.key}';
      out[key] = (out[key] ?? 0) + e.value;
    }
    return out;
  }

  @override
  Stream<SearchResultList> search(SearchEngineRequest request) {
    se.SearchCancelToken? token;
    StreamSubscription<sdb.ResultList>? lists;
    late final StreamController<SearchResultList> out;
    var released = false;
    void release() {
      if (!released) _release(request, token);
      released = true;
    }

    void listen() {
      token = _token(request);
      try {
        final o = options(request);
        lists = _lib
            .search(
              o,
              cancel: token,
              maxRows: request.limit,
              // a user regex marks every occurrence
              matchMode: tr.isRegexSearch(o)
                  ? se.SnippetMatchMode.allMatches
                  : se.SnippetMatchMode.bestWindow,
              grouping: switch (request.grouping) {
                ResultGrouping.sameSection => sdb.Grouping.sameSection,
                // Otzaria 7.6.2's identical lines across books (its line hash)
                ResultGrouping.identicalText => sdb.Grouping.identicalText,
                null => null,
              },
            )
            .listen(
              (list) => out.add(_SeforimResultList(this, list)),
              onError: (Object e, StackTrace st) {
                // a cancelled search ends without a complete list
                if (e is! se.SearchCancelledException) out.addError(e, st);
              },
              onDone: () {
                release();
                unawaited(out.close());
              },
            );
      } catch (e, st) {
        release();
        out.addError(e, st);
        unawaited(out.close());
      }
    }

    // not async*: a cancel or a pause reaches the library's search at once
    out = StreamController<SearchResultList>(
      onListen: listen,
      onPause: () => lists?.pause(),
      onResume: () => lists?.resume(),
      onCancel: () async {
        await lists?.cancel();
        release();
      },
    );
    return out.stream;
  }

  /// The library keeps this search too, so the counts of the whole scope are
  /// ready when its results are asked for, and the other way around.
  @override
  Future<Map<String, int>> countByBook(SearchEngineRequest request) async {
    await for (final list in search(request)) {
      if (list.bookCounts case final counts?) return counts;
    }
    throw se.SearchCancelledException('search cancelled');
  }
}

/// The library's list as the app shows it: rows by the app's book keys and
/// places, snippets as HTML.
final class _SeforimResultList implements SearchResultList {
  _SeforimResultList(this._ops, this._list);

  final SeforimSearchEngineOperations _ops;
  final sdb.ResultList _list;

  @override
  int get length => _list.length;
  @override
  int get hitCount => _list.hitCount;
  @override
  int? get groupCount => _list.groupCount;
  @override
  bool get complete => _list.complete;
  @override
  bool get truncated => _list.truncated;
  @override
  String get snapshot => _ops._snapshot;

  @override
  late final Map<String, int>? bookCounts = switch (_list.counts) {
    final counts? => _ops._bookCounts(counts),
    null => null,
  };

  @override
  Future<List<SearchResult>> rows(int from, int count) async => [
    for (final hit in await _ops._lib.rows(_list, from, count))
      await _ops._result(hit),
  ];
}
