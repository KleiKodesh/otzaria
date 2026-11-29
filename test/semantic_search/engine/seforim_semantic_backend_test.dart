// seforim-engine branch: the semantic backend over the KleiKodesh engine
// (ported from the old adapter's tests). The engine and SQLite sit behind a
// fake port; the session logic (window growth, grouping, admits, restart),
// the mappings, the failures and the cancellation are the backend's own.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:otzaria/semantic_search/engine/seforim_semantic_backend.dart';
import 'package:otzaria/semantic_search/engine/semantic_engine_backend.dart';
import 'package:otzaria/semantic_search/models/semantic_engine_models.dart';
import 'package:otzaria/semantic_search/models/semantic_engine_types.dart';
import 'package:otzaria/semantic_search/models/semantic_failure.dart';
import 'package:otzaria/semantic_search/models/semantic_search_request.dart';
import 'package:otzaria/semantic_search/repository/semantic_platform_support.dart';
import 'package:seforim_search/seforim_search.dart' as se;

se.HybridMeta meta({
  int lexicalTotal = 0,
  String? fallbackReason,
  String? fallbackKind,
  se.HybridRetrieval executed = se.HybridRetrieval.hybrid,
}) => se.HybridMeta(
  lexicalTotal,
  false,
  lexicalTotal,
  false,
  se.HybridRetrieval.hybrid,
  executed,
  fallbackKind == null,
  fallbackReason,
  fallbackKind,
  false,
  0,
);

se.FusedHit hit(int line, {int book = 1, int section = 0, double fused = 1, double? lexical = 1}) =>
    se.FusedHit(line, book, line, fused, lexical, null, lexical == null ? 'semantic' : 'lexical', 0, section);

/// An engine session over a fixed fused list: window(n) = its first n.
class FakeSession implements SemanticHybridSessionPort {
  FakeSession(this.hits, this.meta);
  final List<se.FusedHit> hits;
  final se.HybridMeta meta;
  final windows = <int>[];
  se.SearchCancelToken? lastCancel;
  Completer<void>? pause;
  bool closed = false;

  @override
  Future<se.HybridWindow> window(int window, {se.SearchCancelToken? cancel}) async {
    windows.add(window);
    lastCancel = cancel;
    await pause?.future;
    final cut = hits.take(window).toList();
    return se.HybridWindow(cut, window, true, true, hits.length, meta);
  }

  @override
  Future<void> close() async => closed = true;
}

class FakePainter implements SemanticSnippetPainter {
  @override
  (String, bool) paint(String lineHtml, {required bool lexical}) => (lexical ? '<b>$lineHtml</b>' : lineHtml, lexical);
}

class _NoMark implements SemanticSnippetPainter {
  @override
  (String, bool) paint(String lineHtml, {required bool lexical}) => (lineHtml, false);
}

class FakePort implements SeforimSemanticPort {
  List<se.FusedHit> hits = [];
  se.HybridMeta sessionMeta = meta();
  final sessions = <FakeSession>[];
  final hybridOptions = <se.HybridOptions>[];
  Map<int, String> texts_ = {};
  List<int>? Function(List<String> facets) books = (_) => null;
  Object? failure;
  final mapped = <(String, int, int)>[];
  final loaded = <(String, String, String)>[];
  List<String> setBookNames = const ['id:1', 'id:2', 'x:3'];
  bool vectorsClosed = false, embedderUnloaded = false;
  Completer<void>? pause;
  se.SemanticStatus statusValue = se.SemanticStatus.of(null, modelLoaded: false);

  @override
  int generation = 1;

  @override
  Future<se.VectorSetInfo> openVectors(String dir) async {
    if (failure case final f?) throw f;
    return const se.VectorSetInfo(
      path: 'v',
      generation: 1,
      recoveredFromPrevious: false,
      dims: 8,
      codec: 'i8',
      libraryVersion: 30,
      libraryReleaseTag: 'v30',
      segments: [],
      slotsLive: 1,
      slotsDead: 0,
      books: 2,
      booksMapped: 0,
      booksUnmapped: 2,
      bytesOnDisk: 1,
    );
  }

  @override
  Future<void> closeVectors() async => vectorsClosed = true;

  @override
  Future<se.SemanticStatus> status() async => statusValue;

  @override
  Future<se.VectorsDirInfo> dirInfo(String dir) async {
    if (failure case final f?) throw f;
    return const se.VectorsDirInfo({
      'present': true,
      'identity_digest': 'd',
      'model_family_id': 'anchor',
      'library_version': 30,
      'library_release_tag': 'v30',
      'generation': 2,
      'segments': [
        {
          'id': 's1',
          'kind': 'base',
          'from_library_version': 0,
          'to_library_version': 30,
          'slots': 10,
          'slots_dead': 0,
          'foreign_unresolved': 0,
          'size': 1234,
        },
      ],
      'slots_live': 10,
      'slots_dead': 0,
      'bytes_on_disk': 1234,
      'needs_compaction': true,
      'recovered_from_previous': false,
      'chunking_identity': 0,
    });
  }

  @override
  Future<List<String>> setBooks(String dir, se.VectorSetInfo info) async => setBookNames;

  @override
  Stream<SemanticBookRows> bookRows(List<int> bookIds) => Stream.fromIterable([
    for (final b in bookIds)
      SemanticBookRows(b, b == 2 ? const [] : [10 * b], b == 2 ? const [] : [Uint8List(1)], const []),
  ]);

  @override
  Future<se.VectorBookVerify> mapBook(String name, SemanticBookRows rows, int chunkingIdentity) async {
    mapped.add((name, rows.bookId, chunkingIdentity));
    return const se.VectorBookVerify(1, 1, 1, 0, 0);
  }

  @override
  Future<void> loadEmbedder(String modelDir, String ortLibrary, String graphFile) async =>
      loaded.add((modelDir, ortLibrary, graphFile));

  @override
  Future<void> unloadEmbedder() async => embedderUnloaded = true;

  final compacted = <(String, int?)>[];

  @override
  Future<void> compact(String dir, se.SearchCancelToken cancel, {int? liveLibraryVersion}) async =>
      compacted.add((dir, liveLibraryVersion));

  @override
  Future<se.VectorCoverage> coverage(String dir, se.SearchCancelToken cancel) async {
    if (failure case final f?) throw f;
    return const se.VectorCoverage(10, 4, 3, 2, 7, 0.4);
  }

  /// The window text of a line id (null: the line itself is shown).
  Map<int, String> windows = {};

  @override
  Future<List<String?>> windowTexts(List<se.PassageTarget?> targets, int chunkingIdentity) async => [
    for (final t in targets) t == null ? null : windows[int.parse(t.text.split(' ').last)],
  ];

  @override
  Future<List<int>?> booksFor(List<String> facets) async => books(facets);

  @override
  Future<SemanticHybridSessionPort> hybrid(String query, se.HybridOptions options) async {
    hybridOptions.add(options);
    final allowed = options.books;
    final s = FakeSession([
      for (final h in hits)
        if (allowed == null || allowed.contains(h.bookId)) h,
    ], sessionMeta)..pause = pause;
    sessions.add(s);
    return s;
  }

  @override
  Future<Map<int, SemanticLinePlace>> places(List<(int, int)> lines) async => {
    for (final (id, book) in lines)
      id: SemanticLinePlace(title: 'book $book', reference: 'ref $id', filePath: 'id:$book', segment: id),
  };

  @override
  Future<Map<int, SemanticLineText>> texts(List<int> lineIds) async => {
    for (final id in lineIds) id: SemanticLineText(texts_[id] ?? 'line $id'),
  };

  @override
  SemanticSnippetPainter painter(String query, {required bool exact}) => FakePainter();

  @override
  Future<List<se.PassageTarget?>> passageTargets(List<SemanticHighlightTarget> targets) async => [
    for (final t in targets) t.id == BigInt.zero ? null : se.PassageTarget('line ${t.id}', window: t.window),
  ];

  String? highlightQuery;

  @override
  Future<List<se.PassageHighlight>> passageHighlights(
    String query,
    List<se.PassageTarget> targets,
    int chunkingIdentity,
  ) async {
    highlightQuery = query;
    if (failure case final f?) throw f;
    return [for (final t in targets) se.PassageHighlight('<mark>${t.text}</mark>', true, 0.5)];
  }
}

Future<void> waitUntil(bool Function() condition) async {
  for (var i = 0; i < 200 && !condition(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

SemanticSearchRequest request({
  int limit = 2,
  int offset = 0,
  List<String> facets = const ['/'],
  SemanticGroupingMode? grouping,
}) => SemanticSearchRequest(
  query: 'q',
  facets: facets,
  limit: limit,
  offset: offset,
  lexicalMode: kSmartSearchLexicalMode,
  fuzzyMaxDistance: kSmartSearchFuzzyMaxDistance,
  grouping: grouping,
);

List<String> entries(Object session) => [
  for (final (card, siblings) in SeforimSemanticBackend.sessionEntriesForTest(session)) '$card:${siblings.join(',')}',
];

void main() {
  late FakePort port;
  late SeforimSemanticBackend backend;

  setUp(() {
    port = FakePort();
    backend = SeforimSemanticBackend(port: port);
  });

  test('the factory gives the seforim engine where semantic search is supported', () {
    expect(
      createSemanticEngineBackend(),
      isSemanticSearchPlatformSupported() ? isA<SeforimSemanticBackend>() : isA<UnavailableSemanticEngineBackend>(),
    );
  });

  test('the vector set info maps every field', () async {
    final s = await backend.vectorsInfo('v');
    expect(s.present, isTrue);
    expect(s.modelFamilyId, 'anchor');
    expect(s.libraryVersion, 30);
    expect(s.segments.single.sizeBytes, 1234);
    expect(s.segments.single.kind, 'base');
    expect(s.needsCompaction, isTrue);
    expect(SeforimSemanticBackend.mapVectorsInfo(const se.VectorsDirInfo({'present': false})), SemanticVectorsSummary.absent);
  });

  test('engine errors become the app failure kinds', () async {
    port.failure = se.SeforimEngineException('vector install [busy]: held');
    await expectLater(
      backend.vectorsInfo('v'),
      throwsA(isA<SemanticFailure>().having((f) => f.kind, 'kind', SemanticFailureKind.vectorsBusy)),
    );
    port.failure = se.SeforimEngineException('vector install [corrupt]: x');
    await expectLater(
      backend.passageHighlights('q', [SemanticHighlightTarget(filePath: 'id:1', id: BigInt.one)], cancel: SemanticCancelHandle()),
      throwsA(isA<SemanticFailure>().having((f) => f.kind, 'kind', SemanticFailureKind.artifactCorrupt)),
    );
  });

  test('a cancelled install does nothing', () async {
    await expectLater(
      backend.installVectors(
        const SemanticInstallRequest(
          vectorsDir: 'v',
          segmentPath: 's',
          manifestJson: '{}',
          publishedManifestSha256: null,
          modelIdentityJson: '{}',
        ),
        cancel: SemanticCancelHandle()..cancel(),
      ),
      throwsA(isA<SemanticFailure>().having((f) => f.kind, 'kind', SemanticFailureKind.cancelled)),
    );
  });

  group('open', () {
    late Directory dir;
    setUp(() async => dir = await Directory.systemTemp.createTemp('seforim-semantic-'));
    tearDown(() async => dir.delete(recursive: true));

    test('maps every id:N book of the set with its rows and loads the query model', () async {
      final model = File('${dir.path}/query.int8.onnx')..writeAsStringSync('x');
      final ort = File('${dir.path}/ort.dll')..writeAsStringSync('x');
      await backend.open(
        SemanticOpenRequest(
          vectorsDir: 'v',
          modelPath: model.path,
          modelIdentityJson: '{"chunking_identity": 7}',
          onnxRuntimePath: ort.path,
        ),
      );
      // book 2 has no rows, x:3 is not a library book
      expect(port.mapped, [('id:1', 1, 7)]);
      expect(port.loaded.single.$2, ort.path);
      expect(port.loaded.single.$3, 'query.int8.onnx');
    });

    test('a missing model or ONNX Runtime is named', () async {
      await expectLater(
        backend.open(SemanticOpenRequest(vectorsDir: 'v', modelPath: '${dir.path}/none.onnx', modelIdentityJson: '{}')),
        throwsA(isA<SemanticFailure>().having((f) => f.kind, 'kind', SemanticFailureKind.modelMissing)),
      );
      final model = File('${dir.path}/m.onnx')..writeAsStringSync('x');
      await expectLater(
        backend.open(
          SemanticOpenRequest(
            vectorsDir: 'v',
            modelPath: model.path,
            modelIdentityJson: '{}',
            onnxRuntimePath: '${dir.path}/none.dll',
          ),
        ),
        throwsA(isA<SemanticFailure>().having((f) => f.kind, 'kind', SemanticFailureKind.onnxRuntimeMissing)),
      );
    });
  });

  test('status: no set open = not configured; disable closes the set and the model', () async {
    final s = await backend.status();
    expect(s.state, SemanticBackendState.notConfigured);
    expect(s.errorKind, SemanticFailureKind.notConfigured);
    await backend.disable();
    expect(port.vectorsClosed && port.embedderUnloaded, isTrue);
    expect(SeforimSemanticBackend.mapStatus(se.SemanticStatus.of(null, modelLoaded: false)).rawState, 'notConfigured');
  });

  test('ranking maps onto the engine profile; none = the engine defaults', () async {
    const config = SemanticRankingConfig(fusion: SemanticFusion.rrf, rrfK: 42, semanticThreshold: 0.3);
    final m = SeforimSemanticBackend.mapRanking(config);
    expect(m['fusion_strategy'], {'strategy': 'rrf', 'k': 42});
    expect(m['semantic_threshold'], 0.3);
    expect((m['alpha_by_query_type'] as Map)['quoted_phrase'], config.alphaQuotedPhrase);
    port.hits = [hit(1)];
    await backend.search(request(), cancel: SemanticCancelHandle());
    expect(port.hybridOptions.single.ranking, isEmpty);
    expect(port.hybridOptions.single.lexicalMode, se.HybridLexicalMode.fuzzy);
    expect(port.hybridOptions.single.fuzzyMaxDistance, 0);
  });

  test('pages: the window grows as Otzaria grows it, the session continues and reports', () async {
    port.hits = [for (var i = 1; i <= 7; i++) hit(i, fused: 10.0 - i)];
    port.sessionMeta = meta(lexicalTotal: 7);
    final p0 = (await backend.search(request(limit: 2), cancel: SemanticCancelHandle())).response;
    expect(p0.results.map((r) => r.id.toInt()), [1, 2]);
    expect(p0.hasMore, isTrue);
    expect(p0.sessionRestarted, isFalse);
    expect(p0.lexicalTotalCount, 7);
    expect(p0.results.first.title, 'book 1');
    expect(p0.results.first.snippetHtml, '<b>line 1</b>');
    expect(p0.results.first.isHighlighted, isTrue);
    expect(p0.results.first.source, SemanticResultSource.lexical);
    final s = port.sessions.single;
    expect(s.windows, [5]); // 2 * (0 + 2) + 1
    final p1 = (await backend.search(request(limit: 2, offset: 2), cancel: SemanticCancelHandle())).response;
    expect(p1.results.map((r) => r.id.toInt()), [3, 4]);
    expect(port.sessions, hasLength(1), reason: 'the same session continues');
    expect(s.windows, [5], reason: 'the first window holds offset + limit + 1');
    final p3 = (await backend.search(request(limit: 2, offset: 6), cancel: SemanticCancelHandle())).response;
    expect(p3.results.map((r) => r.id.toInt()), [7]);
    expect(p3.hasMore, isFalse);
    expect(s.windows, [5, 17]); // max(2 * (6 + 2) + 1, 2 * 5)
  });

  test('a continuation whose session is gone restarts at the first page', () async {
    port.hits = [hit(1), hit(2), hit(3)];
    final r = (await backend.search(request(limit: 1, offset: 2), cancel: SemanticCancelHandle())).response;
    expect(r.sessionRestarted, isTrue);
    expect(r.results.single.id.toInt(), 1);
  });

  test('a first page searches again when the kept session fell back', () async {
    port.hits = [hit(1)];
    port.sessionMeta = meta(fallbackReason: 'semantic failed', fallbackKind: 'query_failed', executed: se.HybridRetrieval.lexicalOnly);
    final r = (await backend.search(request(), cancel: SemanticCancelHandle())).response;
    expect(r.fallbackKind, SemanticFailureKind.queryFailed);
    expect(r.executedMode, SemanticExecutedMode.lexicalOnly);
    await backend.search(request(), cancel: SemanticCancelHandle());
    expect(port.sessions, hasLength(2));
    expect(port.sessions.first.closed, isTrue);
  });

  test('no vector set: the lexical fallback reports not configured', () async {
    port.hits = [hit(1)];
    port.sessionMeta = meta(fallbackKind: 'not_configured', executed: se.HybridRetrieval.lexicalOnly);
    final outcome = await backend.search(request(), cancel: SemanticCancelHandle());
    expect(outcome.fallbackKind, SemanticFailureKind.notConfigured);
    expect(outcome.response.semanticAvailable, isFalse);
  });

  test('same section: one card per (book, section), the rest its siblings; admitted once', () {
    final s = SeforimSemanticBackend.newSessionForTest();
    final hits = [
      hit(1, section: 5),
      hit(2, section: 6),
      hit(3, section: 5),
      hit(4, book: 2, section: 5),
    ];
    expect(SeforimSemanticBackend.admitWindow(s, hits, SemanticGroupingMode.sameSection, const {}), 3);
    expect(entries(s), ['1:3', '2:', '4:']);
    // the next window repeats them and adds a new line of a held section
    SeforimSemanticBackend.admitWindow(s, [...hits, hit(9, section: 6), hit(10, section: 7)], SemanticGroupingMode.sameSection, const {});
    expect(SeforimSemanticBackend.sessionEntriesForTest(s).map((e) => e.$1), [1, 2, 4, 10]);
  });

  test('identical text: grouped by the line text hash; an empty line is its own', () {
    final h1 = SeforimSemanticBackend.lineTextHash('<b>a</b>  b');
    expect(h1, SeforimSemanticBackend.lineTextHash('a b'));
    expect(SeforimSemanticBackend.lineTextHash('<br>'), 0);
    final s = SeforimSemanticBackend.newSessionForTest();
    SeforimSemanticBackend.admitWindow(s, [hit(1), hit(2), hit(3), hit(4)], SemanticGroupingMode.identicalText, {
      1: h1,
      2: SeforimSemanticBackend.lineTextHash('c'),
      3: h1,
    });
    expect(entries(s), ['1:3', '2:', '4:']);
  });

  test('grouped search: siblings in the card, the group count reported', () async {
    port.hits = [hit(1), hit(2), hit(3)];
    port.texts_ = {1: 'same', 2: 'other', 3: 'same'};
    final r = (await backend.search(request(limit: 5, grouping: SemanticGroupingMode.identicalText), cancel: SemanticCancelHandle())).response;
    expect(r.results.map((x) => x.id.toInt()), [1, 2]);
    expect(r.results.first.mergedCount, 2);
    expect(r.results.first.merged.single.id.toInt(), 3);
    expect(r.groupCount, 2);
  });

  test('search: cancelling stops the step through the engine token', () async {
    port.hits = [hit(1)];
    final cancel = SemanticCancelHandle();
    final pause = Completer<void>();
    port.pause = pause;
    final future = backend.search(request(), cancel: cancel);
    await waitUntil(() => port.sessions.isNotEmpty && port.sessions.single.windows.isNotEmpty);
    final s = port.sessions.single;
    cancel.cancel();
    pause.complete();
    await expectLater(future, throwsA(isA<SemanticFailure>().having((f) => f.kind, 'kind', SemanticFailureKind.cancelled)));
    expect(s.lastCancel, isNotNull);
  });

  test('passage highlights stay aligned with the targets; a gone line is not marked', () async {
    final out = await backend.passageHighlights(
      'q',
      [
        SemanticHighlightTarget(filePath: 'id:1', id: BigInt.from(5), window: 2),
        SemanticHighlightTarget(filePath: 'id:1', id: BigInt.zero),
      ],
      cancel: SemanticCancelHandle(),
    );
    expect(port.highlightQuery, 'q');
    expect(out.map((h) => h.isHighlighted), [true, false]);
    expect(out.first.snippetHtml, '<mark>line 5</mark>');
    expect(out.first.spanScore, 0.5);
    expect(out.last.id, BigInt.zero);
  });

  test('coverage maps the engine count of the live library', () async {
    final c = await backend.coverage('v', cancel: SemanticCancelHandle());
    expect(
      (c.liveKeyedLines, c.coveredLines, c.booksLive, c.booksCovered, c.vectorsLibraryVersion, c.ratio),
      (10, 4, 3, 2, 7, 0.4),
    );
  });

  test('compaction passes the live library version on', () async {
    await backend.compactVectors('v', liveLibraryVersion: 5, cancel: SemanticCancelHandle());
    await backend.compactVectors('v', cancel: SemanticCancelHandle());
    expect(port.compacted, [('v', 5), ('v', null)]);
  });

  test('the embedded window is shown first; the line when the window has no highlight', () async {
    port.hits = [hit(1, fused: 2), hit(2, fused: 1)];
    port.windows = {1: 'window of 1', 2: 'window of 2'};
    final lexical = (await backend.search(request(limit: 2), cancel: SemanticCancelHandle())).response;
    // FakePainter highlights every lexical text: the window wins
    expect(lexical.results.map((r) => r.snippetHtml), ['<b>window of 1</b>', '<b>window of 2</b>']);
    final none = SeforimSemanticBackend.paintShown(_NoMark(), 'line', 'window', lexical: true);
    expect(none, ('line', false));
    expect(SeforimSemanticBackend.paintShown(_NoMark(), 'line', 'window', lexical: false), ('window', false));
    expect(SeforimSemanticBackend.paintShown(FakePainter(), 'line', null, lexical: true), ('<b>line</b>', true));
  });

  test('the painter escapes, marks the matched words and bounds the snippet', () {
    expect(IndexMatcherPainter.plainText('<b>a</b>&amp; b'), 'a & b');
    expect(IndexMatcherPainter.bounded('a<b'), 'a&lt;b');
    final long = List.filled(400, 'ab').join(' ');
    final b = IndexMatcherPainter.bounded(long);
    expect(b.endsWith('…'), isTrue);
    expect(b.length, kSemanticSnippetBudget + 1);
    final (html, marked) = IndexMatcherPainter(null).paint('x', lexical: true);
    expect((html, marked), ('x', false));
  });

  test('footnote lines go down the library path, user lines the user index', () {
    expect(SeforimLibraryPort.isUserLineId((1 << 51) + 4), isTrue);
    expect(SeforimLibraryPort.isUserLineId((1 << 52) + (5 << 16)), isFalse);
    expect(SeforimLibraryPort.isUserLineId(7), isFalse);
  });

  test('the same facets in another order keep the session', () async {
    port.hits = [hit(1), hit(2), hit(3)];
    port.books = (_) => null;
    await backend.search(request(limit: 1, facets: ['/a', '/b']), cancel: SemanticCancelHandle());
    final r = (await backend.search(request(limit: 1, offset: 1, facets: ['/b', '/a']), cancel: SemanticCancelHandle())).response;
    expect(r.sessionRestarted, isFalse);
    expect(port.sessions, hasLength(1));
  });
}
