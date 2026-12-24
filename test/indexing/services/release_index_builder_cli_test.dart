import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:otzaria/indexing/services/release_index_builder_cli.dart';
import 'package:path/path.dart' as p;
import 'package:otzaria_search/otzaria_search.dart';
import 'package:otzaria_search/seforim_db.dart' show noteIdBase;

void main() {
  late StringBuffer out;
  late StringBuffer err;
  late Directory tmp;

  setUp(() {
    out = StringBuffer();
    err = StringBuffer();
    tmp = Directory.systemTemp.createTempSync('release_index_cli');
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  test('missing arguments are a usage error', () async {
    final code = await ReleaseIndexBuilderCli.run(
      ['--library', 'x'],
      out: out,
      err: err,
    );
    expect(code, ReleaseIndexBuilderCliExitCode.usageError);
    expect(err.toString(), isNotEmpty);
  });

  test('--help prints usage and succeeds', () async {
    final code = await ReleaseIndexBuilderCli.run(
      ['--help'],
      out: out,
      err: err,
    );
    expect(code, ReleaseIndexBuilderCliExitCode.success);
    expect(out.toString(), contains('build-release-index'));
  });

  test('a failed build exits 1', () async {
    final code = await ReleaseIndexBuilderCli.run(
      ['--library=a', '--index=b', '--data=c'],
      out: out,
      err: err,
      build: (config, log) async => throw StateError('boom'),
    );
    expect(code, ReleaseIndexBuilderCliExitCode.buildFailed);
    expect(err.toString(), contains('boom'));
  });

  test('the build gets absolute paths and succeeds', () async {
    ReleaseIndexBuilderConfig? seen;
    final code = await ReleaseIndexBuilderCli.run(
      ['--library', 'a', '--index', 'b', '--data', 'c'],
      out: out,
      err: err,
      build: (config, log) async => seen = config,
    );
    expect(code, ReleaseIndexBuilderCliExitCode.success);
    expect(p.isAbsolute(seen!.indexPath), isTrue);
  });

  test('index meta carries the engine format, schema, version, options and line text version', () {
    ReleaseIndexBuilderCli.writeIndexMeta(
      tmp.path,
      engineVersion: 'otzaria_search@abc',
    );
    final meta = jsonDecode(
      File(
        p.join(tmp.path, ReleaseIndexBuilderCli.indexMetaFileName),
      ).readAsStringSync(),
    );
    expect(meta, {
      'format': indexFormat,
      'schema_version': indexSchemaVersion,
      'engine_version': 'otzaria_search@abc',
      'options': {'positions': true, 'keepMarks': true, 'textParts': true},
      'line_text_version': 4,
    });
  });

  test('the engine version comes from pubspec.lock', () {
    final lock = File(p.join(tmp.path, 'pubspec.lock'))
      ..writeAsStringSync('''
packages:
  other:
    description:
      resolved-ref: "zzz"
  otzaria_search:
    dependency: "direct main"
    description:
      path: otzaria
      ref: "f77b"
      resolved-ref: "f77bf9e9"
      url: "https://github.com/Otzaria/SeforimSearchEngine"
    source: git
''');
    expect(
      ReleaseIndexBuilderCli.engineVersionFromLock(lock.path),
      'otzaria_search@f77bf9e9',
    );
    expect(
      ReleaseIndexBuilderCli.engineVersionFromLock(p.join(tmp.path, 'none')),
      isNull,
    );
  });

  test('--engine-version reaches the build', () async {
    ReleaseIndexBuilderConfig? seen;
    await ReleaseIndexBuilderCli.run(
      ['--library=a', '--index=b', '--data=c', '--engine-version', 'x@1'],
      out: out,
      err: err,
      build: (config, log) async => seen = config,
    );
    expect(seen!.engineVersion, 'x@1');
  });

  test('with lines of parts the notes books feed no lines', () {
    final notes = noteIdBase + 1;
    final c = ReleaseIndexBuilderCli.catalogueLines(
      [1, notes, 2],
      {1: 10, notes: 7, 2: 5},
      textParts: true,
    );
    expect(c.books, 2);
    expect(c.lines, 15);
    expect(
      ReleaseIndexBuilderCli.catalogueLines(
        [1, notes, 2],
        {1: 10, notes: 7, 2: 5},
        textParts: false,
      ).lines,
      22,
    );
  });

  test('an empty library index is rejected', () {
    expect(
      () => ReleaseIndexBuilderCli.verifyReleaseIndex(tmp.path),
      throwsStateError,
    );
  });

  group('line-count completeness', () {
    test('equal counts pass', () {
      ReleaseIndexBuilderCli.checkLineCounts(
        expected: 10,
        indexed: 10,
        payload: '{"lines":10,"db":"x"}',
      );
    });
    test('fewer indexed lines fail', () {
      expect(
        () => ReleaseIndexBuilderCli.checkLineCounts(
          expected: 10,
          indexed: 9,
          payload: '{"lines":10}',
        ),
        throwsStateError,
      );
    });
    test('a build that fed fewer lines fails', () {
      expect(
        () => ReleaseIndexBuilderCli.checkLineCounts(
          expected: 10,
          indexed: 10,
          payload: '{"lines":9}',
        ),
        throwsStateError,
      );
    });
    test('no payload or an empty catalogue fails', () {
      expect(
        () => ReleaseIndexBuilderCli.checkLineCounts(
          expected: 10,
          indexed: 10,
          payload: null,
        ),
        throwsStateError,
      );
      expect(
        () => ReleaseIndexBuilderCli.checkLineCounts(
          expected: 0,
          indexed: 0,
          payload: '{"lines":0}',
        ),
        throwsStateError,
      );
    });
  });
}
