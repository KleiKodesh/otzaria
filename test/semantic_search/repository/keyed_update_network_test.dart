// The keyed vector set installed for real, over the network, through the
// app's own update path (SemanticSearchRepository -> SemanticUpdate.start,
// the app's HTTP stack, this build's catalogue): Otzaria's published keyed
// set for the library version in KEYED_LIBRARY_TAG (e.g.
// v44-20261218123905, release vectors-daas-p256-keyed-v44-20261218123905,
// about 2.9 GB). Needs SEFORIM_SEARCH_NATIVE and KEYED_LIBRARY_TAG; skipped
// without (flutter_tests.yml's "Keyed semantic set, real install" job sets
// both). KEYED_VECTORS_ROOT (optional) keeps the installed set there.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:otzaria/semantic_search/engine/keyed_semantic_backend.dart';
import 'package:otzaria/semantic_search/engine/semantic_engine_backend.dart';
import 'package:otzaria/semantic_search/models/semantic_paths.dart';
import 'package:otzaria/semantic_search/models/semantic_search_request.dart';
import 'package:otzaria/semantic_search/repository/semantic_catalog_store.dart';
import 'package:otzaria/semantic_search/repository/semantic_search_repository.dart';
import 'package:otzaria/utils/file/disk_free_space.dart';
import 'package:otzaria_search/otzaria_search.dart';
import 'package:otzaria_search/semantic_search.dart'
    show HybridBookRows, SemanticBookNote, SemanticEngine;
import 'package:path/path.dart' as p;

import '../semantic_test_support.dart';

/// Only the worker is used: the install reads no library line.
class _Host implements KeyedSemanticHost {
  _Host(this._worker);
  final SearchWorker _worker;
  @override
  Future<SearchWorker> worker() async => _worker;
  @override
  int get generation => 0;
  @override
  Future<SearchOptions?> fullText(SemanticSearchRequest request) async =>
      null;
  @override
  Future<List<int>?> booksFor(List<String> facets) async => null;
  @override
  bool get mapMovedLines => true;
  @override
  Future<HybridBookRows> bookRows(int bookId) async =>
      (rows: const <String>[], notes: const <SemanticBookNote>[]);
  @override
  Future<Map<int, String>> texts(List<int> lineIds) async => const {};
  @override
  Future<Map<int, String>> embeddedTexts(List<int> lineIds) async => const {};
  @override
  Future<int?> libraryVersion() async => null;
  @override
  Future<Map<(int, int), int>> lineIdsAt(List<(int, int)> places) async =>
      const {};
  @override
  Future<Map<int, String>> references(List<int> lineIds) async => const {};
  @override
  Future<({String title, String filePath})> book(int bookId) async =>
      (title: '', filePath: 'id:$bookId');
  @override
  Future<int?> bookIdOf(String filePath) async => null;
}

void main() {
  final native = Platform.environment['SEFORIM_SEARCH_NATIVE'];
  final tag = Platform.environment['KEYED_LIBRARY_TAG'];
  final skip = native == null || tag == null
      ? 'set SEFORIM_SEARCH_NATIVE and KEYED_LIBRARY_TAG'
      : null;

  test(
    'a first install of the keyed set over the network, then an update '
    'check that finds it current',
    () async {
      SeforimNative.load(native);
      final version = int.parse(tag!.split('-').first.substring(1));
      final keep = Platform.environment['KEYED_VECTORS_ROOT'];
      final root = keep != null
          ? (Directory(keep)..createSync(recursive: true))
          : Directory.systemTemp.createTempSync('keyed-update');
      final indexDir = Directory(p.join(root.path, 'index'));
      SeforimIndex.create(indexDir.path).close();
      final worker = await SearchWorker.spawn(
        indexDir.path,
        nativePath: native,
      );
      final settings = FakeSettingsStore()..dataEnabled = true;
      final repo = SemanticSearchRepository(
        backend: RoutingSemanticBackend(
          keyed: KeyedSemanticBackend(_Host(worker)),
          other: const UnavailableSemanticEngineBackend(),
        ),
        settings: settings,
        consent: () => FakeConsentStore(),
        paths: () async => SemanticPaths(
          p.join(root.path, 'otzaria'),
          root: root.path,
        ),
        libraryVersion: () async => version,
        onnxRuntimePath: () => '/app/runtime',
        isPlatformSupported: () => true,
        diskSpace: (_) async =>
            const DiskSpaceInfo(volumeId: 'test', freeBytes: -1),
        // a build with no commit: the update's catalogue address is
        // answered with the bundled catalogue (this commit's)
        catalogClient: SemanticCatalogClient(
          revision: '',
          bundledCatalog: () =>
              File('assets/semantic/catalog.json').readAsString(),
        ),
      );
      final vectors = p.join(root.path, 'vectors');
      try {
        expect(await vectorsFormatOf(vectors), isNull);
        repo.scheduleVectorsUpdate(libraryTag: tag);
        await repo.enableAndDownload();
        await repo.pendingJob;
        final availability = repo.availability;
        // ignore: avoid_print
        print('availability after install: $availability');
        expect(availability.failure, isNull);
        expect(await vectorsFormatOf(vectors), 'keyed');
        final info = SemanticEngine.vectorsInfo(vectors)!;
        // ignore: avoid_print
        print(
          'installed: library version ${info.libraryVersion}, '
          'generation ${info.generation}, ${info.bytesOnDisk} bytes',
        );
        expect(info.libraryVersion, version);
        expect(settings.lastVectorsUpdate, isNotNull);

        // a later due update finds the set current and keeps it
        final generation = info.generation;
        await repo.enableAndDownload();
        await repo.pendingJob;
        expect(repo.availability.failure, isNull);
        expect(SemanticEngine.vectorsInfo(vectors)!.generation, generation);
      } finally {
        await worker.close();
        if (keep == null) root.deleteSync(recursive: true);
      }
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 90)),
  );
}
