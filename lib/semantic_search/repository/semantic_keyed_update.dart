part of 'semantic_search_repository.dart';

/// The vector set in the engine's keyed format (`vectors-<model>-keyed-<tag>`,
/// Otzaria/SeforimLibrary#320): installed and kept current by the engine's
/// own update ([SemanticUpdate]), from the network or from a mirror drive.
/// The OXV download path never touches it.
///
/// A user whose `vectors` folder still holds an OXV set keeps searching it
/// while the keyed set is installed beside it ([SemanticPaths.keyedStagingDirectory]);
/// the two folders are swapped once the keyed set is complete.
extension SemanticKeyedUpdate on SemanticSearchRepository {
  /// The catalogue's current profile publishes keyed sets: updates go
  /// through [SemanticUpdate].
  bool get _keyedCatalog =>
      _catalogClient != null &&
      modelChoice == SemanticModelChoice.meivin &&
      (_catalog?.preferred?.keyedVectors ?? false);

  /// One update of the keyed set over the network, at the user's update
  /// frequency (an explicit request always runs).
  Future<void> _performKeyedJob(SemanticPaths paths, {required bool offline}) async {
    final version = await _libraryVersion();
    if (version == null) {
      throw const SemanticFailure(SemanticFailureKind.libraryVersionUnknown);
    }
    await _finishKeyedSwap(paths);
    final dir = paths.vectorsDirectory;
    final format = await vectorsFormatOf(dir);
    final keyed = format == 'keyed';
    var installed = SemanticVectorsSummary.absent;
    if (keyed) {
      try {
        installed = await _backend.vectorsInfo(dir);
      } on SemanticFailure catch (failure) {
        if (failure.kind != SemanticFailureKind.artifactCorrupt) rethrow;
      }
      _vectors = installed;
    }
    // At the user's update frequency, as every update of the set: a user who
    // enabled smart search before gets the keyed set at the next due update,
    // with no new question.
    final updateDue =
        _explicitUpdate ||
        isSemanticRoutineUpdateDue(
          frequency: _settings.updateFrequency,
          lastUpdate: _settings.lastVectorsUpdate,
          now: DateTime.now(),
        );
    if (!updateDue) return;
    if (keyed && installed.libraryVersion == version && !_explicitUpdate) {
      return;
    }
    if (offline) return _skipOrThrow(SemanticFailureKind.offline);
    if (_onnxRuntimePath() == null) {
      throw const SemanticFailure(
        SemanticFailureKind.onnxRuntimeMissing,
        'the bundled ONNX Runtime library is missing',
      );
    }
    // Another set (Otzaria's OXV, or a damaged one) stays in place until
    // the keyed one beside it is complete.
    final target = keyed || format == null
        ? dir
        : paths.keyedStagingDirectory;
    await SemanticSearchRepository._ensureOwnedOrAbsent(target);
    await markSemanticDirectory(target);
    final outcome = await _runSemanticUpdate(
      () => SemanticUpdate.start(
        vectorsDir: target,
        libraryVersion: version,
        libraryTag: _libraryTagHint,
        catalogUrl: _catalogClient!.catalogUrl,
        apiBase: SemanticVectorsReleaseLocator.defaultApiBase,
        webBase: SemanticVectorsReleaseLocator.defaultWebBase,
        busyRetryDelay: Duration.zero,
        failWhenBusy: true,
        hostHttp: true,
      ),
      hostHttp: true,
    );
    if (outcome == null) return;
    _unpublishedVersion = outcome.unpublishedVersion;
    if (target != dir && await _engineManaged(target)) {
      await _finishKeyedSwap(paths);
    } else if (outcome.updated) {
      // The open engine still serves the previous generation.
      await _closeSession();
    }
    if (outcome.updated || outcome.unpublishedVersion == null) {
      await _settings.setLastVectorsUpdate(DateTime.now());
    }
  }

  /// One update of the keyed set from a mirror drive ([mirrorRoot], with
  /// `otzaria-mirror-api.json` at its root): the drive holds the set and the
  /// catalogue at the build's catalogue address. Only an installed set the
  /// user enabled is updated; true when a release was installed.
  Future<bool> _performKeyedMirrorJob(String mirrorRoot) async {
    final version = await _libraryVersion();
    if (version == null) return false;
    final paths = await _paths(model: modelChoice);
    final dir = paths.vectorsDirectory;
    if (!await _engineManaged(dir)) return false;
    final outcome = await _runSemanticUpdate(
      () => _startKeyedMirror(dir, version, mirrorRoot),
      hostHttp: false,
    );
    if (outcome == null || !outcome.updated) return false;
    await _closeSession();
    await _settings.setLastVectorsUpdate(DateTime.now());
    return true;
  }

  /// The release a mirror drive would install over the keyed set (the last
  /// of a chain of deltas), or null when the set is current or the drive
  /// has nothing for it. Nothing is downloaded or installed.
  Future<String?> _keyedMirrorOffer(String mirrorRoot) async {
    final version = await _libraryVersion();
    if (version == null) return null;
    final paths = await _paths(model: modelChoice);
    final dir = paths.vectorsDirectory;
    if (!await _engineManaged(dir)) return null;
    final installed = await _backend.vectorsInfo(dir);
    if (installed.libraryVersion >= version) return null;
    final update = _startKeyedMirror(dir, version, mirrorRoot, checkOnly: true);
    try {
      while (update.progress.state == 'running') {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      final plan = update.wait().plan;
      return plan == null || plan.releases.isEmpty
          ? null
          : plan.releases.last.releaseTag;
    } on SemanticSearchException catch (error) {
      throw _keyedFailure(error);
    } finally {
      update.dispose();
    }
  }

  SemanticUpdate _startKeyedMirror(
    String dir,
    int version,
    String mirrorRoot, {
    bool checkOnly = false,
  }) {
    try {
      return SemanticUpdate.start(
        vectorsDir: dir,
        libraryVersion: version,
        libraryTag: _libraryTagHint,
        catalogUrl: _catalogClient!.catalogUrl,
        apiBase: SemanticVectorsReleaseLocator.defaultApiBase,
        webBase: SemanticVectorsReleaseLocator.defaultWebBase,
        failWhenBusy: true,
        checkOnly: checkOnly,
        mirrorDir: mirrorRoot,
      );
    } on SemanticSearchException catch (error) {
      throw _keyedFailure(error);
    }
  }

  /// Puts a complete keyed set from the staging folder in place of the
  /// `vectors` folder (an OXV set), also when an earlier swap stopped half
  /// way. Nothing happens while the staging folder holds no complete set.
  Future<void> _finishKeyedSwap(SemanticPaths paths) async {
    final staging = paths.keyedStagingDirectory;
    final dir = paths.vectorsDirectory;
    if (!await Directory(staging).exists() || !await _engineManaged(staging)) {
      return;
    }
    if (await _engineManaged(dir)) {
      // A keyed set is in place already: the staging copy is a leftover.
      await deleteSemanticOwnedDirectory(staging);
      return;
    }
    _cancelAllSearches();
    await _closeSession();
    final old = '$dir-replaced';
    await deleteSemanticOwnedDirectory(old);
    if (await Directory(dir).exists()) {
      await SemanticSearchRepository._ensureOwnedOrAbsent(dir);
      await Directory(dir).rename(old);
    }
    await Directory(staging).rename(dir);
    await deleteSemanticOwnedDirectory(old);
    _vectors = await _backend.vectorsInfo(dir);
    _needsRepair = false;
    _invalidateCoveredBooks();
  }

  /// Runs one engine update to its end, showing its progress, cancelled with
  /// the job. Null when cancelled. [hostHttp]: the app's own HTTP stack
  /// sends the update's requests (system certificates and proxy), and the
  /// catalogue address is answered with this build's catalogue.
  Future<SemanticUpdateOutcome?> _runSemanticUpdate(
    SemanticUpdate Function() start, {
    required bool hostHttp,
  }) async {
    final SemanticUpdate update;
    try {
      update = start();
    } on SemanticSearchException catch (error) {
      throw _keyedFailure(error);
    }
    _jobSteps = const [SemanticDownloadItem.vectors, SemanticDownloadItem.install];
    _jobModelBytes = 0;
    _jobTotalBytes = 0;
    var cancelled = false;
    void poll() {
      if (_jobCancel.isCancelled && !cancelled) {
        cancelled = true;
        update.cancel();
      }
      final p = update.progress;
      if (p.state != 'running') return;
      _jobTotalBytes = p.bytesTotal;
      final item = p.phase == 'install'
          ? SemanticDownloadItem.install
          : SemanticDownloadItem.vectors;
      _setJob(
        item == SemanticDownloadItem.install
            ? SemanticAvailabilityPhase.installing
            : SemanticAvailabilityPhase.downloading,
        _progressOf(item, p.bytesDone),
      );
    }

    final timer = Timer.periodic(const Duration(milliseconds: 500), (_) => poll());
    final client = HttpClient();
    try {
      if (hostHttp) {
        await _serveUpdate(update, client, poll);
      } else {
        while (update.progress.state == 'running') {
          await Future<void>.delayed(const Duration(milliseconds: 200));
        }
      }
      try {
        return update.wait();
      } on SemanticSearchException catch (error) {
        if (error.kind == 'cancelled' || cancelled) return null;
        throw _keyedFailure(error);
      }
    } finally {
      timer.cancel();
      client.close(force: true);
      update.dispose();
    }
  }

  /// [SemanticUpdate.serveHttp], with the catalogue address answered with
  /// the catalogue this build reads ([SemanticCatalogClient.fetch], else the
  /// bundled one): the build commit's catalogue.
  Future<void> _serveUpdate(
    SemanticUpdate update,
    HttpClient client,
    void Function() poll,
  ) async {
    final catalogUrl = _catalogClient!.catalogUrl;
    while (true) {
      final request = update.nextHttpRequest();
      if (request == null) {
        poll();
        if (update.progress.state != 'running') return;
        await Future<void>.delayed(const Duration(milliseconds: 20));
        continue;
      }
      if (request.url == catalogUrl) {
        await _answerCatalog(update, request);
        continue;
      }
      await _send(update, client, request);
    }
  }

  Future<void> _answerCatalog(
    SemanticUpdate update,
    SemanticHttpRequest request,
  ) async {
    String raw;
    try {
      raw = await _catalogClient!.fetch();
    } catch (error, stackTrace) {
      SemanticSearchRepository._log('keyed catalogue', error, stackTrace);
      raw = await _catalogClient!.bundled();
    }
    final bytes = Uint8List.fromList(utf8.encode(raw));
    if (!update.respondHttp(request.id, 200, [
      ('content-length', '${bytes.length}'),
    ])) {
      return;
    }
    if (request.method == 'GET' && bytes.isNotEmpty) {
      var sent = update.sendHttpBody(request.id, bytes);
      while (sent == SemanticBodyResult.full) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
        sent = update.sendHttpBody(request.id, bytes);
      }
      if (sent == SemanticBodyResult.gone) return;
    }
    update.endHttp(request.id);
  }

  /// One request of the update through [client] (the engine's
  /// `SemanticUpdate._send`, which is private there).
  Future<void> _send(
    SemanticUpdate update,
    HttpClient client,
    SemanticHttpRequest request,
  ) async {
    try {
      Future<void> call() async {
        final sent = await client.openUrl(request.method, Uri.parse(request.url));
        sent.followRedirects = request.followRedirects;
        for (final (name, value) in request.headers) {
          sent.headers.set(name, value);
        }
        final response = await sent.close();
        final headers = <(String, String)>[];
        response.headers.forEach(
          (name, values) => headers.add((name, values.join(', '))),
        );
        if (!update.respondHttp(request.id, response.statusCode, headers)) {
          await response.drain<void>();
          return;
        }
        await for (final chunk in response) {
          final bytes = chunk is Uint8List ? chunk : Uint8List.fromList(chunk);
          var sentBody = update.sendHttpBody(request.id, bytes);
          while (sentBody == SemanticBodyResult.full) {
            await Future<void>.delayed(const Duration(milliseconds: 5));
            sentBody = update.sendHttpBody(request.id, bytes);
          }
          if (sentBody == SemanticBodyResult.gone) return;
        }
        update.endHttp(request.id);
      }

      final timeout = request.timeout;
      await (timeout == null ? call() : call().timeout(timeout));
    } on SemanticSearchException {
      rethrow;
    } catch (e) {
      update.endHttp(request.id, '$e');
    }
  }

  static SemanticFailure _keyedFailure(SemanticSearchException error) =>
      SemanticFailure(switch (error.kind) {
        'busy' => SemanticFailureKind.vectorsBusy,
        'network' => SemanticFailureKind.network,
        'rate_limited' => SemanticFailureKind.rateLimited,
        'insufficient_space' => SemanticFailureKind.insufficientDiskSpace,
        'cancelled' => SemanticFailureKind.cancelled,
        'onnx_runtime_unavailable' => SemanticFailureKind.onnxRuntimeUnusable,
        'model_missing' => SemanticFailureKind.modelMissing,
        _ => SemanticFailureKind.internal,
      }, error.message);
}
