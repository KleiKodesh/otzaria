// seforim-engine branch: semantic search on the KleiKodesh engine
// (seforim_search). The engine opens Otzaria's downloaded vector set
// read-only, scans it, and fuses it with its lexical side (Otzaria's hybrid
// session, Otzaria's former search engine 7.2.0 `search_semantic`); this backend does
// the host's part of Otzaria's session, as the engine's README assigns it:
// mapping each book of the set onto seforim.db lines (with Otzaria's text
// check), loading the query model, the session per request (the window grown
// as Otzaria grows it, grouped by (book, section) or by the line text's hash,
// a group admitted only when neither its key nor its line is held), titles,
// references and text status from SQLite, and the snippet painting with the
// engine's index highlight matchers.
import 'package:otzaria/library/hidden/hidden_library_store.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:otzaria/data/constants/database_constants.dart';
import 'package:otzaria/models/books.dart' show PdfBook;
import 'package:otzaria/search/seforim/app_seforim_db.dart'
    show openAppSeforimConnection;
import 'package:otzaria/search/seforim/seforim_backend.dart'
    show BookCatalog, SeforimBackend;
import 'package:otzaria/search/utils/facet_helper.dart' show FacetHelper;
import 'package:otzaria/semantic_search/engine/seforim_vector_install.dart';
import 'package:otzaria/semantic_search/engine/semantic_engine_backend.dart';
import 'package:otzaria/semantic_search/models/semantic_engine_models.dart';
import 'package:otzaria/semantic_search/models/semantic_engine_types.dart';
import 'package:otzaria/semantic_search/models/semantic_failure.dart';
import 'package:otzaria/semantic_search/models/semantic_search_request.dart';
import 'package:path/path.dart' as p;
import 'package:seforim_search/seforim_db.dart' as sdb;
import 'package:seforim_search/seforim_search.dart' as se;

/// Otzaria's `MAX_SEMANTIC_CANDIDATE_WINDOW`.
const int kMaxSemanticCandidateWindow = 10000;

/// Otzaria's `HighlightConfig::default().max_chars`: the snippet budget.
const int kSemanticSnippetBudget = 800;

/// One book's rows for the vector text check ([se.SemanticIndex.mapVectorBookRows]).
class SemanticBookRows {
  const SemanticBookRows(this.bookId, this.lineIds, this.rows, this.notes);
  final int bookId;
  final List<int> lineIds;
  final List<Uint8List> rows;
  final List<se.VectorBookNote> notes;
}

/// Where a result line opens and what its card says.
class SemanticLinePlace {
  const SemanticLinePlace({
    required this.title,
    required this.reference,
    required this.filePath,
    required this.segment,
    this.isPdf = false,
  });
  final String title;
  final String reference;
  final String filePath;
  final int segment;
  final bool isPdf;
}

/// A line's stored text as the result card reads it: null [text] = no text
/// row ([TextStatus.stale]) or [unreadable] ([TextStatus.unavailable]).
class SemanticLineText {
  const SemanticLineText(this.text, {this.unreadable = false});
  final String? text;
  final bool unreadable;

  TextStatus get status => text != null
      ? TextStatus.ok
      : unreadable
      ? TextStatus.unavailable
      : TextStatus.stale;
}

/// Paints a result line (Otzaria's semantic snippet painter).
abstract interface class SemanticSnippetPainter {
  /// The snippet html of [lineHtml] and whether it carries a highlight;
  /// [lexical]: the lexical query matched the line.
  (String, bool) paint(String lineHtml, {required bool lexical});
}

/// One open hybrid session of the engine.
abstract interface class SemanticHybridSessionPort {
  Future<se.HybridWindow> window(int window, {se.SearchCancelToken? cancel});
  Future<void> close();
}

/// What [SeforimSemanticBackend] needs from the engine and the app's
/// databases (the real one: [SeforimLibraryPort]).
abstract interface class SeforimSemanticPort {
  /// Bumped when the library reopens: sessions over an older one end.
  int get generation;
  Future<se.VectorSetInfo> openVectors(String dir);
  Future<void> closeVectors();
  Future<se.SemanticStatus> status();
  Future<se.VectorsDirInfo> dirInfo(String dir);

  /// The book names of the open set (`id:<bookId>` for a library book).
  Future<List<String>> setBooks(String dir, se.VectorSetInfo info);

  /// The books' raw rows and notes, book by book.
  Stream<SemanticBookRows> bookRows(List<int> bookIds);
  Future<se.VectorBookVerify> mapBook(
    String name,
    SemanticBookRows rows,
    int chunkingIdentity,
  );
  Future<void> loadEmbedder(String modelDir, String ortLibrary, String graphFile);
  Future<void> unloadEmbedder();
  /// Compacts the set; [liveLibraryVersion] (Otzaria's): the library version
  /// the app holds; when it is the set's, the live library is fed so records
  /// are re-anchored on their live lines and stale ones pruned.
  Future<void> compact(String dir, se.SearchCancelToken cancel, {int? liveLibraryVersion});

  /// Otzaria's `semanticCoverage`: every live book's lines against the set.
  Future<se.VectorCoverage> coverage(String dir, se.SearchCancelToken cancel);

  /// The engine book filter of the app's facets (null = every book).
  Future<List<int>?> booksFor(List<String> facets);
  Future<SemanticHybridSessionPort> hybrid(String query, se.HybridOptions options);
  Future<Map<int, SemanticLinePlace>> places(List<(int lineId, int bookId)> lines);
  Future<Map<int, SemanticLineText>> texts(List<int> lineIds);
  SemanticSnippetPainter painter(String query, {required bool exact});

  /// The passage target of each highlight target (null: its line is gone).
  Future<List<se.PassageTarget?>> passageTargets(List<SemanticHighlightTarget> targets);

  /// The embedded window text of each target (Otzaria's
  /// `embedded_window_texts`), null where the line itself is shown.
  Future<List<String?>> windowTexts(List<se.PassageTarget?> targets, int chunkingIdentity);
  Future<List<se.PassageHighlight>> passageHighlights(
    String query,
    List<se.PassageTarget> targets,
    int chunkingIdentity,
  );
}

class _Entry {
  _Entry(this.hit, this.siblings);
  final se.FusedHit hit;
  final List<se.FusedHit> siblings;
}

class _Session {
  _Session(this.engine);
  final SemanticHybridSessionPort engine;
  final entries = <_Entry>[];
  final heldLines = <int>{};
  final heldKeys = <Object>{};
  int window = 0;
  bool exhausted = false;
  se.HybridMeta? meta;
  int? groupCount;
  int? cappedRequest;
  SemanticSnippetPainter? painter;
  DateTime lastUse = DateTime.now();
}

/// Semantic search on the seforim engine: Otzaria's hybrid session over its
/// own vector set, with the host's part done here.
class SeforimSemanticBackend implements SemanticEngineBackend {
  SeforimSemanticBackend({
    SeforimSemanticPort? port,
    this.sessionIdle = const Duration(minutes: 10),
  }) : _port = port ?? SeforimLibraryPort();

  final SeforimSemanticPort _port;

  /// Otzaria's: a session idle this long starts afresh.
  final Duration sessionIdle;

  String? _vectorsDir;
  int _chunkingIdentity = 0;
  int _epoch = 0;
  final _sessions = <String, _Session>{};

  @override
  bool get supportsLongLineWindows => true;

  @override
  Future<SemanticBackendStatus> status() async {
    if (_vectorsDir == null) return mapStatus(se.SemanticStatus.of(null, modelLoaded: false));
    return _guard(() async => mapStatus(await _port.status()));
  }

  @override
  Future<SemanticVectorsSummary> vectorsInfo(String vectorsDir) =>
      _guard(() async => mapVectorsInfo(await _port.dirInfo(vectorsDir)));

  @override
  Future<SemanticInstallSummary> installVectors(
    SemanticInstallRequest request, {
    required SemanticCancelHandle cancel,
  }) => SeforimVectorInstall.install(request, cancel: cancel);

  @override
  Future<void> verifyVectors(
    String vectorsDir, {
    required SemanticCancelHandle cancel,
  }) => SeforimVectorInstall.verify(vectorsDir, cancel: cancel);

  /// Otzaria's `semanticCoverage`: the engine rebuilds every live book's
  /// lines from its raw rows + notes and counts the keys the set holds.
  @override
  Future<SemanticCoverageSummary> coverage(
    String vectorsDir, {
    required SemanticCancelHandle cancel,
  }) => SeforimVectorInstall.withToken(cancel, (token) async {
    final c = await _port.coverage(vectorsDir, token);
    return SemanticCoverageSummary(
      liveKeyedLines: c.liveKeyedLines,
      coveredLines: c.coveredLines,
      booksLive: c.booksLive,
      booksCovered: c.booksCovered,
      vectorsLibraryVersion: c.vectorsLibraryVersion,
      ratio: c.ratio,
    );
  });

  @override
  Future<SemanticBackendStatus> open(SemanticOpenRequest request) => _guard(() async {
    await _closeSessions();
    _epoch++;
    _vectorsDir = null;
    final info = await _port.openVectors(request.vectorsDir);
    _chunkingIdentity = chunkingIdentityOf(request.modelIdentityJson);
    // every book of the set onto seforim.db's lines, with Otzaria's text check
    final names = await _port.setBooks(request.vectorsDir, info);
    final byId = <int, String>{};
    for (final name in names) {
      final id = bookIdOfVectorName(name);
      if (id != null) byId[id] = name;
    }
    await for (final rows in _port.bookRows(byId.keys.toList())) {
      if (rows.lineIds.isEmpty) continue;
      await _port.mapBook(byId[rows.bookId]!, rows, _chunkingIdentity);
    }
    await _loadModel(request);
    _vectorsDir = request.vectorsDir;
    return mapStatus(await _port.status());
  });

  Future<void> _loadModel(SemanticOpenRequest request) async {
    final model = File(request.modelPath);
    if (!model.existsSync()) {
      throw SemanticFailure(SemanticFailureKind.modelMissing, request.modelPath);
    }
    final ort = request.onnxRuntimePath ?? defaultOnnxRuntimeLibrary();
    if (request.onnxRuntimePath != null && !File(ort).existsSync()) {
      throw SemanticFailure(SemanticFailureKind.onnxRuntimeMissing, ort);
    }
    try {
      await _port.loadEmbedder(p.dirname(model.path), ort, p.basename(model.path));
    } on SemanticFailure {
      rethrow;
    } on se.SeforimEngineException catch (e) {
      throw SemanticFailure(SemanticFailureKind.modelInvalid, e.message);
    } on ArgumentError catch (e) {
      throw SemanticFailure(SemanticFailureKind.onnxRuntimeUnusable, '$e');
    } on StateError catch (e) {
      throw SemanticFailure(SemanticFailureKind.onnxRuntimeUnusable, e.message);
    }
  }

  @override
  Future<void> compactVectors(
    String vectorsDir, {
    int? liveLibraryVersion,
    required SemanticCancelHandle cancel,
  }) => SeforimVectorInstall.withToken(cancel, (token) async {
    await _port.compact(vectorsDir, token, liveLibraryVersion: liveLibraryVersion);
    // the open set reads the new generation (the line mapping stays)
    if (_vectorsDir == vectorsDir) {
      await _closeSessions();
      _epoch++;
      await _port.openVectors(vectorsDir);
    }
  });

  @override
  Future<void> disable() async {
    await _closeSessions();
    _epoch++;
    _vectorsDir = null;
    await _guard(() async {
      await _port.closeVectors();
      await _port.unloadEmbedder();
    });
  }

  // -- search: Otzaria's session (search_semantic / expand_semantic_session) --

  @override
  Future<SemanticSearchOutcome> search(
    SemanticSearchRequest request, {
    required SemanticCancelHandle cancel,
    SemanticRankingConfig? ranking,
  }) => SeforimVectorInstall.withToken(cancel, (token) async {
    final started = Stopwatch()..start();
    await _evictIdle();
    final options = se.HybridOptions(
      books: await _port.booksFor(request.facets),
      foundationalBooks: await _port.booksFor(const [FacetHelper.baseDimensionFacet]),
      ranking: ranking == null ? const {} : mapRanking(ranking),
      retrieval: switch (request.retrievalMode) {
        SemanticRetrievalMode.hybrid => se.HybridRetrieval.hybrid,
        SemanticRetrievalMode.semanticOnly => se.HybridRetrieval.semanticOnly,
        SemanticRetrievalMode.lexicalOnly => se.HybridRetrieval.lexicalOnly,
      },
      lexicalMode: switch (request.lexicalMode) {
        SemanticLexicalMode.exact => se.HybridLexicalMode.exact,
        SemanticLexicalMode.fuzzy => se.HybridLexicalMode.fuzzy,
      },
      fuzzyMaxDistance: request.effectiveFuzzyMaxDistance,
      matchNikud: request.matchNikud,
      matchTeamim: request.matchTaamim,
    );
    final key = jsonEncode([
      request.query,
      ([...{...request.facets}]..sort()),
      request.lexicalMode.name,
      request.effectiveFuzzyMaxDistance,
      request.retrievalMode.name,
      request.grouping?.name,
      request.matchNikud,
      request.matchTaamim,
      options.ranking,
      request.limit,
      _epoch,
      _port.generation,
    ]);
    // a continuation keeps its session; a first page searches again when the
    // kept session's semantic half failed (Otzaria)
    var kept = _sessions[key];
    if (kept != null && request.offset == 0 && kept.meta?.fallbackReason != null) {
      _sessions.remove(key);
      await kept.engine.close();
      kept = null;
    }
    final sessionRestarted = request.offset > 0 && kept == null;
    final offset = sessionRestarted ? 0 : request.offset;
    final limit = request.limit;
    final session = kept ?? _Session(await _port.hybrid(request.query, options));
    _sessions[key] = session;
    session.lastUse = DateTime.now();

    final wanted = offset + limit + 1;
    while (session.entries.length < wanted && !session.exhausted) {
      final requested = [2 * (offset + limit) + 1, 2 * session.window].reduce((a, b) => a > b ? a : b);
      final window = requested > kMaxSemanticCandidateWindow ? kMaxSemanticCandidateWindow : requested;
      final w = await session.engine.window(window, cancel: token);
      final hashes = request.grouping == SemanticGroupingMode.identicalText
          ? await _textHashes([for (final h in w.hits) h.lineId])
          : const <int, int>{};
      // the window's groups, single lines included (Otzaria counts its grouped window)
      session.groupCount = admitWindow(session, w.hits, request.grouping, hashes);
      session.window = window;
      session.meta = w.meta;
      if (requested > kMaxSemanticCandidateWindow) session.cappedRequest = requested;
      // Otzaria: `group_count.unwrap_or(total_count) <= window` (the
      // window's groups when grouped, else its fused lines)
      final fused = request.grouping == null ? w.fusedCount : session.groupCount!;
      session.exhausted = (w.lexicalDone && w.semanticDone && fused <= window) ||
          window >= kMaxSemanticCandidateWindow;
    }
    if (cancel.isCancelled) throw const SemanticFailure(SemanticFailureKind.cancelled);

    final hasMore = session.entries.length > offset + limit;
    final page = session.entries.skip(offset).take(limit).toList();
    final places = await _port.places([
      for (final e in page) ...[
        (e.hit.lineId, e.hit.bookId),
        for (final s in e.siblings) (s.lineId, s.bookId),
      ],
    ]);
    final texts = await _port.texts([for (final e in page) e.hit.lineId]);
    // the embedded window Otzaria shows in place of the line (a short line's
    // context, a long line's matched window past its first)
    final windows = await _port.windowTexts(
      await _port.passageTargets([
        for (final e in page)
          SemanticHighlightTarget(
            filePath: 'id:${e.hit.bookId}',
            id: BigInt.from(e.hit.lineId),
            window: e.hit.matchedWindow,
          ),
      ]),
      _chunkingIdentity,
    );
    final painter = session.painter ??= _port.painter(
      request.query,
      exact: request.lexicalMode == SemanticLexicalMode.exact,
    );
    final results = <SemanticSearchResult>[];
    for (final (at, e) in page.indexed) {
      final h = e.hit;
      final place = places[h.lineId] ?? _unknownPlace(h);
      final text = texts[h.lineId] ?? const SemanticLineText(null);
      final status = text.status;
      final (snippet, highlighted) = switch (status) {
        TextStatus.ok => paintShown(painter, text.text!, windows[at], lexical: h.lexical != null),
        _ => ('', false),
      };
      results.add(
        SemanticSearchResult(
          title: place.title,
          reference: place.reference,
          snippetHtml: snippet,
          isHighlighted: highlighted,
          id: BigInt.from(h.lineId),
          segment: BigInt.from(place.segment),
          isPdf: place.isPdf,
          filePath: place.filePath,
          mergedCount: e.siblings.length + 1,
          merged: [
            for (final s in e.siblings)
              if (places[s.lineId] case final sp?)
                MergedSibling(
                  title: sp.title,
                  reference: sp.reference,
                  id: BigInt.from(s.lineId),
                  segment: BigInt.from(sp.segment),
                  isPdf: sp.isPdf,
                  filePath: sp.filePath,
                ),
          ],
          lexicalScore: h.lexical,
          semanticScore: h.semantic,
          fusedScore: h.fused,
          source: SemanticResultSource.values.byName(h.source),
          needsHydration: false,
          textStatus: status,
          matchedWindow: h.matchedWindow,
        ),
      );
    }
    final meta = session.meta;
    var reason = meta?.fallbackReason;
    if (session.cappedRequest case final requested?) {
      final note = 'semantic candidate window capped at $kMaxSemanticCandidateWindow (requested $requested)';
      if (!(reason ?? '').contains(note)) reason = reason == null ? note : '$reason; $note';
    }
    final response = SemanticSearchResponse(
      results: results,
      totalCount: meta?.totalCount ?? 0,
      lexicalTotalCount: meta?.lexicalTotal ?? 0,
      groupCount: request.grouping == null ? null : session.groupCount,
      countsAreExact: meta?.countsAreExact ?? false,
      requestedMode: request.retrievalMode,
      executedMode: switch (meta?.executedMode) {
        se.HybridRetrieval.hybrid => SemanticExecutedMode.hybrid,
        se.HybridRetrieval.semanticOnly => SemanticExecutedMode.semanticOnly,
        se.HybridRetrieval.lexicalOnly => SemanticExecutedMode.lexicalOnly,
        null => SemanticExecutedMode.disabled,
      },
      semanticAvailable: meta?.semanticAvailable ?? false,
      fallbackReason: reason,
      fallbackKind: fallbackKindOf(meta?.fallbackKind),
      latencyMs: BigInt.from(started.elapsedMilliseconds),
      candidateWindowTruncated: (meta?.candidateWindowTruncated ?? false) || session.cappedRequest != null,
      truncated: meta?.lexicalTruncated ?? false,
      hasMore: hasMore,
      sessionRestarted: sessionRestarted,
    );
    return SemanticSearchOutcome(response: response, fallbackKind: response.fallbackKind);
  });

  /// Otzaria's `paint_display_shown`: the embedded [window] first; the line
  /// when the window carries no highlight though the lexical query matched.
  static (String, bool) paintShown(
    SemanticSnippetPainter painter,
    String line,
    String? window, {
    required bool lexical,
  }) {
    if (window != null) {
      final painted = painter.paint(window, lexical: lexical);
      if (painted.$2 || !lexical) return painted;
    }
    return painter.paint(line, lexical: lexical);
  }

  /// Groups one fused window in fused order (the first of a key is the
  /// group's card, the rest its siblings; no grouping = one line a group) and
  /// admits each group the session holds neither the key nor the line of
  /// (Otzaria's `admits` / `take`). Returns the window's group count.
  static int admitWindow(
    Object session,
    List<se.FusedHit> hits,
    SemanticGroupingMode? grouping,
    Map<int, int> textHashes,
  ) {
    final s = session as _Session;
    final groups = <Object, _Entry>{};
    for (final h in hits) {
      final Object? key = switch (grouping) {
        SemanticGroupingMode.sameSection => ('section', h.bookId, h.sectionId),
        SemanticGroupingMode.identicalText => switch (textHashes[h.lineId] ?? 0) {
          0 => null,
          final hash => ('text', hash),
        },
        null => null,
      };
      final groupKey = key ?? ('line', h.lineId);
      final g = groups[groupKey];
      if (g == null) {
        groups[groupKey] = _Entry(h, []);
      } else {
        g.siblings.add(h);
      }
    }
    for (final MapEntry(key: key, value: g) in groups.entries) {
      final grouped = key is (String, int, int) || (key is (String, int) && key.$1 == 'text');
      if (s.heldLines.contains(g.hit.lineId) || (grouped && s.heldKeys.contains(key))) continue;
      s.entries.add(g);
      s.heldLines.add(g.hit.lineId);
      for (final x in g.siblings) {
        s.heldLines.add(x.lineId);
      }
      if (grouped) s.heldKeys.add(key);
    }
    return groups.length;
  }

  /// A fresh session object for [admitWindow] in tests.
  static Object newSessionForTest() => _Session(_NoEngine());

  /// The entries a test session holds: (card line, sibling lines).
  static List<(int, List<int>)> sessionEntriesForTest(Object session) => [
    for (final e in (session as _Session).entries) (e.hit.lineId, [for (final s in e.siblings) s.lineId]),
  ];

  Future<Map<int, int>> _textHashes(List<int> lineIds) async {
    final texts = await _port.texts(lineIds);
    return {
      for (final MapEntry(key: id, value: t) in texts.entries)
        if (t.text != null) id: lineTextHash(t.text!),
    };
  }

  SemanticLinePlace _unknownPlace(se.FusedHit h) =>
      SemanticLinePlace(title: '', reference: '', filePath: 'id:${h.bookId}', segment: 0);

  Future<void> _evictIdle() async {
    final now = DateTime.now();
    final idle = [
      for (final e in _sessions.entries)
        if (now.difference(e.value.lastUse) > sessionIdle) e.key,
    ];
    for (final k in idle) {
      await _sessions.remove(k)?.engine.close();
    }
    // a bounded cache: the least recently used goes first
    while (_sessions.length >= 16) {
      final oldest = _sessions.entries.reduce((a, b) => a.value.lastUse.isBefore(b.value.lastUse) ? a : b).key;
      await _sessions.remove(oldest)?.engine.close();
    }
  }

  Future<void> _closeSessions() async {
    final all = _sessions.values.toList();
    _sessions.clear();
    for (final s in all) {
      await s.engine.close();
    }
  }

  @override
  Future<List<SemanticPassageHighlight>> passageHighlights(
    String query,
    List<SemanticHighlightTarget> targets, {
    required SemanticCancelHandle cancel,
  }) => SeforimVectorInstall.withToken(cancel, (_) async {
    final planned = await _port.passageTargets(targets);
    final present = planned.whereType<se.PassageTarget>().toList();
    final marked = present.isEmpty
        ? const <se.PassageHighlight>[]
        : await _port.passageHighlights(query, present, _chunkingIdentity);
    if (cancel.isCancelled) throw const SemanticFailure(SemanticFailureKind.cancelled);
    var next = 0;
    return [
      for (var i = 0; i < targets.length; i++)
        if (planned[i] == null)
          SemanticPassageHighlight(
            filePath: targets[i].filePath,
            id: targets[i].id,
            snippetHtml: '',
            isHighlighted: false,
          )
        else
          () {
            final h = marked[next++];
            return SemanticPassageHighlight(
              filePath: targets[i].filePath,
              id: targets[i].id,
              snippetHtml: h.snippetHtml,
              isHighlighted: h.isHighlighted,
              spanScore: h.spanScore,
            );
          }(),
    ];
  });

  // -- mappings --

  /// The engine's status as the app's.
  static SemanticBackendStatus mapStatus(se.SemanticStatus status) {
    final errorKind = status.errorKind;
    return SemanticBackendStatus(
      state: switch (status.state) {
        se.SemanticState.notInBuild => SemanticBackendState.notInBuild,
        se.SemanticState.notConfigured => SemanticBackendState.notConfigured,
        se.SemanticState.ready => SemanticBackendState.ready,
        _ => SemanticBackendState.other,
      },
      rawState: status.state.name,
      errorKind: errorKind == null ? null : SemanticFailureKind.fromEngineName(errorKind),
      lastError: status.lastError,
      vectorsLibraryVersion: status.vectorsLibraryVersion,
      vectorSegments: status.vectorSegments,
      needsCompaction: status.needsCompaction,
    );
  }

  static SemanticVectorsSummary mapVectorsInfo(se.VectorsDirInfo info) {
    if (!info.present) return SemanticVectorsSummary.absent;
    return SemanticVectorsSummary(
      present: true,
      identityDigest: info.identityDigest,
      modelFamilyId: info.modelFamilyId,
      libraryVersion: info.libraryVersion,
      libraryReleaseTag: info.libraryReleaseTag,
      segments: [
        for (final s in info.segments)
          SemanticSegmentSummary(
            id: s.id,
            kind: s.kind,
            fromLibraryVersion: s.fromLibraryVersion,
            toLibraryVersion: s.toLibraryVersion,
            sizeBytes: s.size,
          ),
      ],
      bytesOnDisk: info.bytesOnDisk,
      needsCompaction: info.needsCompaction,
      recoveredFromPrevious: info.recoveredFromPrevious,
    );
  }

  /// The app's ranking config as the engine's `RankingProfile` JSON.
  static Map<String, Object?> mapRanking(SemanticRankingConfig c) => {
    'fusion_strategy': switch (c.fusion) {
      SemanticFusion.weighted => {'strategy': 'weighted'},
      SemanticFusion.rrf => {'strategy': 'rrf', 'k': c.rrfK},
      SemanticFusion.adaptive => {'strategy': 'adaptive'},
    },
    'alpha_override': c.alphaOverride,
    'alpha_by_query_type': {
      'quoted_phrase': c.alphaQuotedPhrase,
      'exact_reference': c.alphaExactReference,
      'short': c.alphaShort,
      'mixed': c.alphaMixed,
      'conceptual': c.alphaConceptual,
      'unknown': c.alphaUnknown,
    },
    'bm25_saturation_k': c.bm25SaturationK,
    'semantic_threshold': c.semanticThreshold,
    'agreement_bonus': c.agreementBonus,
    'phrase_match_bonus': c.phraseMatchBonus,
    'rare_term_bonus': c.rareTermBonus,
    'section_coverage_bonus': c.sectionCoverageBonus,
    'duplicate_penalty': c.duplicatePenalty,
    'metadata_ranking_enabled': c.metadataRankingEnabled,
    'candidate_window_multiplier': c.candidateWindowMultiplier,
    'foundational_bonus': c.foundationalBonus,
    'foundational_candidate_share': c.foundationalCandidateShare,
    'window_penalty': c.windowPenalty,
  };

  static SemanticFailureKind? fallbackKindOf(String? engineKind) => switch (engineKind) {
    null => null,
    'not_configured' => SemanticFailureKind.notConfigured,
    'query_failed' => SemanticFailureKind.queryFailed,
    _ => SemanticFailureKind.internal,
  };

  /// `id:<bookId>` -> the book id; null for any other set book name.
  static int? bookIdOfVectorName(String name) {
    final m = RegExp(r'^id:(\d+)$').firstMatch(name);
    return m == null ? null : int.parse(m.group(1)!);
  }

  /// The model identity's `chunking_identity`; 0 (= the set's) when absent.
  static int chunkingIdentityOf(String modelIdentityJson) {
    try {
      final j = jsonDecode(modelIdentityJson);
      final v = j is Map ? j['chunking_identity'] : null;
      return v is int ? v : v is String ? int.tryParse(v) ?? 0 : 0;
    } on FormatException {
      return 0;
    }
  }

  /// The line's text hash for identical-text grouping: FNV-1a 64 of its
  /// plain text (tags as spaces, whitespace collapsed), 0 for an empty line
  /// (the engine's `line_hash`, which its duplicate penalty uses).
  static int lineTextHash(String html) {
    final out = StringBuffer();
    var inTag = false;
    for (final c in html.runes) {
      if (c == 0x3C) {
        inTag = true;
      } else if (c == 0x3E && inTag) {
        inTag = false;
        out.write(' ');
      } else if (!inTag) {
        out.writeCharCode(c);
      }
    }
    final plain = out.toString().split(RegExp(r'\s+')).where((w) => w.isNotEmpty).join(' ');
    if (plain.isEmpty) return 0;
    var h = -3750763034362895579; // 0xcbf29ce484222325
    for (final b in utf8.encode(plain)) {
      h ^= b;
      h *= 0x100000001b3;
    }
    return h == 0 ? 1 : h;
  }

  static String defaultOnnxRuntimeLibrary() => Platform.isWindows
      ? 'onnxruntime.dll'
      : Platform.isMacOS
      ? 'libonnxruntime.dylib'
      : 'libonnxruntime.so';

  static Future<T> _guard<T>(Future<T> Function() body) async {
    try {
      return await body();
    } on se.SearchCancelledException {
      throw const SemanticFailure(SemanticFailureKind.cancelled);
    } on se.SeforimEngineException catch (e) {
      throw SemanticFailure(SeforimVectorInstall.failureKindOf(e), e.message);
    }
  }
}

class _NoEngine implements SemanticHybridSessionPort {
  @override
  Future<se.HybridWindow> window(int window, {se.SearchCancelToken? cancel}) =>
      Future.error(StateError('no engine'));
  @override
  Future<void> close() async {}
}

// -- the real port: the app's open seforim library and its SQLite --

class _AsyncSession implements SemanticHybridSessionPort {
  _AsyncSession(this._s);
  final se.AsyncHybridSession _s;
  @override
  Future<se.HybridWindow> window(int window, {se.SearchCancelToken? cancel}) =>
      _s.window(window, cancel: cancel);
  @override
  Future<void> close() => _s.close();
}

/// Paints with the engine's index highlight matcher (Otzaria's smart
/// highlight of the query), cropped to [kSemanticSnippetBudget] around the
/// first match; an unmatched or purely semantic line is a bounded escaped
/// snippet (Otzaria's `bounded_display_snippet`).
class IndexMatcherPainter implements SemanticSnippetPainter {
  IndexMatcherPainter(this._matcher);
  final se.HighlightMatcher? _matcher;

  static const _prefix = '<font color=red>';
  static const _postfix = '</font>';

  @override
  (String, bool) paint(String lineHtml, {required bool lexical}) {
    final plain = plainText(lineHtml);
    final m = _matcher;
    if (m != null && lexical && plain.isNotEmpty) {
      var ranges = [
        for (final x in m.findMatches(plain))
          for (final r in x.wordRanges) (x.start + r.start, x.start + r.end),
      ];
      if (ranges.isEmpty) {
        ranges = [
          for (final x in m.findWordMatches(plain))
            for (final r in x.wordRanges) (x.start + r.start, x.start + r.end),
        ];
      }
      ranges.sort((a, b) => a.$1.compareTo(b.$1));
      if (ranges.isNotEmpty) return (_painted(plain, ranges), true);
    }
    return (bounded(plain), false);
  }

  static String _painted(String text, List<(int, int)> ranges) {
    // a budget window around the first match, at word edges
    var start = 0, end = text.length;
    if (text.length > kSemanticSnippetBudget) {
      final first = ranges.first.$1;
      start = (first - kSemanticSnippetBudget ~/ 4).clamp(0, text.length);
      end = (start + kSemanticSnippetBudget).clamp(0, text.length);
      if (start > 0) {
        final sp = text.indexOf(' ', start);
        if (sp >= 0 && sp < first) start = sp + 1;
      }
      if (end < text.length) {
        final sp = text.lastIndexOf(' ', end);
        if (sp > start) end = sp;
      }
    }
    final out = StringBuffer();
    if (start > 0) out.write('…');
    var at = start;
    for (final (a, b) in ranges) {
      if (b <= at || a >= end) continue;
      final s = a < at ? at : a;
      final e = b > end ? end : b;
      out
        ..write(escape(text.substring(at, s)))
        ..write(_prefix)
        ..write(escape(text.substring(s, e)))
        ..write(_postfix);
      at = e;
    }
    out.write(escape(text.substring(at, end)));
    if (end < text.length) out.write('…');
    return out.toString();
  }

  /// Otzaria's `bounded_plain_snippet`: escaped, cut to the budget, with an
  /// ellipsis where cut.
  static String bounded(String text) => text.length <= kSemanticSnippetBudget
      ? escape(text)
      : '${escape(text.substring(0, kSemanticSnippetBudget))}…';

  /// The line's displayed text: tags as spaces, entities decoded,
  /// whitespace collapsed.
  static String plainText(String html) {
    final noTags = html.replaceAll(RegExp(r'<[^>]*>'), ' ');
    final decoded = noTags
        .replaceAll('&nbsp;', ' ')
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&quot;', '"')
        .replaceAll('&#39;', "'")
        .replaceAll('&amp;', '&');
    return decoded.split(RegExp(r'\s+')).where((w) => w.isNotEmpty).join(' ');
  }

  static String escape(String s) =>
      s.replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;').replaceAll('"', '&quot;');
}

/// [SeforimSemanticPort] over the app's open seforim library
/// ([SeforimBackend]) and its seforim.db.
class SeforimLibraryPort implements SeforimSemanticPort {
  Future<(sdb.SeforimLibrary, BookCatalog)> get _lib => SeforimBackend.instance.library();

  // the user id range (footnote ids, from 1 << 52, are library lines)
  static const _userBase = 1 << 51;
  static bool _isUser(int id) => id >= _userBase && id < 2 * _userBase;

  /// Whether [id] is a user-document line (a footnote is a library line).
  static bool isUserLineId(int id) => _isUser(id);

  @override
  int get generation => SeforimBackend.instance.generation;

  @override
  Future<se.VectorSetInfo> openVectors(String dir) async => (await _lib).$1.openVectors(dir);

  @override
  Future<void> closeVectors() async => (await _lib).$1.closeVectors();

  @override
  Future<se.SemanticStatus> status() async {
    final lib = (await _lib).$1;
    final info = await lib.worker.vectorInfo();
    return se.SemanticStatus.of(info, modelLoaded: await lib.worker.hasEmbedder());
  }

  @override
  Future<se.VectorsDirInfo> dirInfo(String dir) async => se.readVectorsDirInfo(dir);

  @override
  Future<List<String>> setBooks(String dir, se.VectorSetInfo info) async {
    final files = <String>[];
    if (File(dir).existsSync()) {
      files.add(dir);
    } else {
      for (final s in info.segments) {
        final name = p.basename(s.file);
        final hit = [s.file, p.join(dir, s.file), p.join(dir, 'segments', name)].where((f) => File(f).existsSync());
        if (hit.isNotEmpty) files.add(hit.first);
      }
    }
    final names = <String>{};
    for (final f in files) {
      for (final b in se.readOxvInfo(f).books) {
        names.add(b.name);
      }
    }
    return names.toList();
  }

  @override
  Stream<SemanticBookRows> bookRows(List<int> bookIds) async* {
    final dbPath = DatabaseConstants.getDatabasePath();
    // read off this isolate, a batch of books at a time (the app's own
    // read-only connection on the helper isolate)
    for (var i = 0; i < bookIds.length; i += 32) {
      final batch = bookIds.sublist(i, i + 32 > bookIds.length ? bookIds.length : i + 32);
      final rows = await Isolate.run(() => readBookRows(dbPath, batch));
      for (final r in rows) {
        yield r;
      }
    }
  }

  /// The books' raw rows (`lineIndex, id` order) and their `line_note` rows
  /// with a body (`lineIndex, noteIndex` order), from seforim.db at [dbPath].
  static List<SemanticBookRows> readBookRows(String dbPath, List<int> bookIds) {
    final db = sdb.SeforimSqlDb(dbPath, openAppSeforimConnection);
    final notesConnection = db.hasNotes ? openAppSeforimConnection(dbPath) : null;
    try {
      final cols = notesConnection == null
          ? const <String>{}
          : {for (final r in notesConnection.select('PRAGMA table_info(line_note)')) r[1] as String};
      return [
        for (final bookId in bookIds)
          () {
            final ids = <int>[];
            final rows = <Uint8List>[];
            for (final (id, raw) in db.bookRawRows(bookId)) {
              ids.add(id);
              rows.add(raw);
            }
            final notes = <se.VectorBookNote>[];
            if (notesConnection != null && ids.isNotEmpty) {
              final rs = notesConnection.select(
                'SELECT l.lineIndex, ${cols.contains('charPos') ? 'n.charPos' : 'NULL'}, '
                '${cols.contains('hasMarker') ? 'n.hasMarker' : '0'}, typeof(n.body), CAST(n.body AS BLOB), n.lineId '
                'FROM line_note n JOIN line l ON l.id = n.lineId '
                'WHERE l.bookId = ? AND n.body IS NOT NULL ORDER BY l.lineIndex, l.id, n.noteIndex',
                [bookId],
              );
              for (final r in rs) {
                final body = db.rawContent(r[3] as String, r[4] as Uint8List?, r[5] as int);
                notes.add(
                  se.VectorBookNote(
                    r[0] as int,
                    keepBom(body),
                    charPos: (r[1] as int?) ?? -1,
                    hasMarker: ((r[2] as int?) ?? 0) != 0,
                  ),
                );
              }
            }
            return SemanticBookRows(bookId, ids, rows, notes);
          }(),
      ];
    } finally {
      notesConnection?.close();
      db.close();
    }
  }

  /// UTF-8 [bytes] as a String with a leading BOM kept (utf8.decode drops it).
  static String keepBom(Uint8List bytes) {
    final bom = bytes.length >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF;
    return bom
        ? '﻿${utf8.decode(bytes.sublist(3), allowMalformed: true)}'
        : utf8.decode(bytes, allowMalformed: true);
  }

  @override
  Future<se.VectorBookVerify> mapBook(String name, SemanticBookRows rows, int chunkingIdentity) async =>
      (await _lib).$1.worker.mapVectorBookRows(name, rows.bookId, rows.lineIds, rows.rows, rows.notes, chunkingIdentity);

  @override
  Future<void> loadEmbedder(String modelDir, String ortLibrary, String graphFile) async {
    await (await _lib).$1.loadEmbedder(modelDir, ortLibrary, graphFile: graphFile);
  }

  @override
  Future<void> unloadEmbedder() async => (await _lib).$1.unloadEmbedder();

  @override
  Future<void> compact(String dir, se.SearchCancelToken cancel, {int? liveLibraryVersion}) async {
    final worker = (await _lib).$1.worker;
    // Otzaria re-anchors only when the app's library is the set's version
    final setVersion = se.readVectorsDirInfo(dir).libraryVersion;
    if (liveLibraryVersion == null || liveLibraryVersion != setVersion) {
      await worker.compactVectorSet(dir, cancel: cancel);
      return;
    }
    final live = se.VectorLiveKeys.open(dir, liveLibraryVersion);
    try {
      final address = live.handle.address;
      await _feedLibrary(cancel, (dbPath, batch) {
        final keys = se.VectorLiveKeys.borrow(address);
        for (final r in readBookRows(dbPath, batch)) {
          keys.addBookRows('id:${r.bookId}', r.rows, r.notes);
        }
      });
      await worker.compactVectorSet(dir, cancel: cancel, live: live);
    } finally {
      live.dispose();
    }
  }

  @override
  Future<se.VectorCoverage> coverage(String dir, se.SearchCancelToken cancel) async {
    final counter = se.VectorCoverageCounter.open(dir, cancel: cancel);
    try {
      final address = counter.address;
      await _feedLibrary(cancel, (dbPath, batch) {
        final c = se.VectorCoverageCounter.borrow(address);
        for (final r in readBookRows(dbPath, batch)) {
          if (r.rows.isNotEmpty) c.addBookRows(r.rows, r.notes);
        }
      });
      return counter.result();
    } finally {
      counter.dispose();
    }
  }

  /// Every library book (catalog order), [feed] run off this isolate on a
  /// batch of 32 at a time; [cancel] checked between batches.
  static Future<void> _feedLibrary(
    se.SearchCancelToken cancel,
    void Function(String dbPath, List<int> batch) feed,
  ) async {
    final dbPath = DatabaseConstants.getDatabasePath();
    final ids = await Isolate.run(() {
      final db = sdb.SeforimSqlDb(dbPath, openAppSeforimConnection);
      try {
        return db.catalogBookOrder().toList();
      } finally {
        db.close();
      }
    });
    for (var i = 0; i < ids.length; i += 32) {
      if (cancel.isCancelled) throw se.SearchCancelledException('cancelled');
      final batch = ids.sublist(i, i + 32 > ids.length ? ids.length : i + 32);
      await Isolate.run(() => feed(dbPath, batch));
    }
  }

  @override
  Future<List<int>?> booksFor(List<String> facets) async => (await _lib).$2.booksFor(facets, hidden: const HiddenLibraryStore().load());

  @override
  Future<SemanticHybridSessionPort> hybrid(String query, se.HybridOptions options) async =>
      _AsyncSession(await (await _lib).$1.hybridSearch(query, options: options));

  @override
  Future<Map<int, SemanticLinePlace>> places(List<(int, int)> lines) async {
    final (lib, catalog) = await _lib;
    final user = [for (final (id, _) in lines) if (_isUser(id)) id];
    final library = [for (final (id, _) in lines) if (!_isUser(id)) id];
    final sources = user.isEmpty ? const <se.UserLineSource?>[] : await lib.lineSources(user);
    final userSource = {for (var i = 0; i < user.length; i++) user[i]: sources[i]};
    // a footnote opens at its source line
    final noteSources = {
      for (final id in library)
        if (sdb.isVirtualId(id)) id: sdb.noteSourceOf(id)!.sourceLineId,
    };
    final where = library.isEmpty
        ? const <int, sdb.LineLocation>{}
        : await lib.source.lineLocations({...library, ...noteSources.values});
    final refs = library.isEmpty ? const <int, String>{} : await lib.source.heRefs(library);
    final titles = await lib.bookTitles();
    return {
      for (final (id, bookId) in lines)
        id: () {
          final book = catalog.of(bookId);
          final title = book?.book.title ?? titles[bookId] ?? '';
          if (userSource[id] case final u?) {
            final pdf = book?.book is PdfBook;
            return SemanticLinePlace(
              title: title,
              reference: '',
              filePath: book?.key ?? u.key,
              segment: pdf ? u.locator : u.line,
              isPdf: pdf,
            );
          }
          return SemanticLinePlace(
            title: title,
            reference: refs[id] ?? '',
            filePath: book?.key ?? 'id:$bookId',
            segment: where[noteSources[id] ?? id]?.lineIndex ?? 0,
          );
        }(),
    };
  }

  @override
  Future<Map<int, SemanticLineText>> texts(List<int> lineIds) async {
    final lib = (await _lib).$1;
    final user = [for (final id in lineIds) if (_isUser(id)) id];
    final out = <int, SemanticLineText>{};
    final source = lib.source;
    for (final id in lineIds) {
      if (_isUser(id)) continue;
      if (source is sdb.SeforimSqlDb) {
        final r = source.readLine(id);
        out[id] = switch (r.status) {
          sdb.LineStatus.found => SemanticLineText(r.text),
          sdb.LineStatus.missing => const SemanticLineText(null),
          sdb.LineStatus.unreadable => const SemanticLineText(null, unreadable: true),
        };
      }
    }
    if (source is! sdb.SeforimSqlDb) {
      final t = await source.lineTexts([for (final id in lineIds) if (!_isUser(id)) id]);
      for (final id in lineIds) {
        if (!_isUser(id)) out[id] = SemanticLineText(t[id]);
      }
    }
    if (user.isNotEmpty) {
      final t = await lib.userLineTexts(user);
      for (var i = 0; i < user.length; i++) {
        out[user[i]] = SemanticLineText(t[i]);
      }
    }
    return out;
  }

  @override
  SemanticSnippetPainter painter(String query, {required bool exact}) {
    se.HighlightMatcher? matcher;
    try {
      matcher = se.generateIndexSmartHighlightPattern(query: query, exact: exact)?.matcher;
    } on se.SeforimEngineException {
      matcher = null;
    }
    return IndexMatcherPainter(matcher);
  }

  @override
  Future<List<se.PassageTarget?>> passageTargets(List<SemanticHighlightTarget> targets) async {
    final lib = (await _lib).$1;
    final ids = [for (final t in targets) t.id.toInt()];
    final texts = await this.texts(ids);
    final library = [for (final id in ids) if (!_isUser(id) && !sdb.isVirtualId(id)) id];
    final where = library.isEmpty ? const <int, sdb.LineLocation>{} : await lib.source.lineLocations(library);
    return [
      for (var i = 0; i < targets.length; i++)
        if (texts[ids[i]]?.text case final text?)
          await _withContext(ids[i], text, targets[i].window, where[ids[i]])
        else
          null,
    ];
  }

  /// A short line's context, as Otzaria's `context_window` reads it: its
  /// book's lines as the vector recipe builds them (raw rows + notes, rows
  /// split at newlines, heading-count sections: the engine's `book_lines`),
  /// up to 2 on each side. Only a line short enough to be embedded with its
  /// context needs it (a cheap superset of the recipe's 20 characters); a
  /// row that splits into several lines stands for its first.
  Future<se.PassageTarget> _withContext(
    int id,
    String text,
    int window,
    sdb.LineLocation? at,
  ) async {
    if (at == null || IndexMatcherPainter.plainText(text).trim().length >= 200) {
      return se.PassageTarget(text, window: window);
    }
    final book = await _bookLines(at.bookId);
    final row = book.lineIds.indexOf(id);
    final index = row < 0 ? -1 : book.lines.indexWhere((l) => l.row == row);
    if (index < 0) return se.PassageTarget(text, window: window);
    final from = index - 2 < 0 ? 0 : index - 2;
    final to = index + 3 > book.lines.length ? book.lines.length : index + 3;
    final around = book.lines.sublist(from, to);
    return se.PassageTarget(
      text,
      window: window,
      contextLines: [for (final l in around) l.text],
      contextSections: [for (final l in around) l.section],
      contextIndex: index - from,
    );
  }

  final _bookLinesCache = <int, ({List<int> lineIds, List<se.VectorBookLine> lines})>{};

  /// A book's lines as the recipe builds them (a few books kept).
  Future<({List<int> lineIds, List<se.VectorBookLine> lines})> _bookLines(int bookId) async {
    final kept = _bookLinesCache.remove(bookId);
    if (kept != null) return _bookLinesCache[bookId] = kept;
    final dbPath = DatabaseConstants.getDatabasePath();
    final built = await Isolate.run(() {
      final r = readBookRows(dbPath, [bookId]).single;
      return (lineIds: r.lineIds, lines: se.vectorBookLines(r.rows, r.notes));
    });
    if (_bookLinesCache.length >= 16) _bookLinesCache.remove(_bookLinesCache.keys.first);
    return _bookLinesCache[bookId] = built;
  }

  @override
  Future<List<String?>> windowTexts(List<se.PassageTarget?> targets, int chunkingIdentity) async {
    final present = targets.whereType<se.PassageTarget>().toList();
    if (present.isEmpty) return List.filled(targets.length, null);
    final texts = se.passageWindowTexts(present, chunkingIdentity: chunkingIdentity == 0 ? null : chunkingIdentity);
    var next = 0;
    return [for (final t in targets) t == null ? null : texts[next++]];
  }

  @override
  Future<List<se.PassageHighlight>> passageHighlights(
    String query,
    List<se.PassageTarget> targets,
    int chunkingIdentity,
  ) async =>
      (await _lib).$1.passageHighlights(query, targets, chunkingIdentity: chunkingIdentity == 0 ? null : chunkingIdentity);
}
