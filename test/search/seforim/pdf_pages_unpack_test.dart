import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:otzaria/search/seforim/seforim_index_writer.dart';

/// Each PDF page keeps its title (Otzaria 7.6.2's `title, bookmark, page`):
/// the engine returns it as the hit's reference.
void main() {
  test('pages unpack with their reference and text', () {
    final parts = ['ספר, פרק א, עמוד 1', 'טקסט ראשון', 'ספר, עמוד 3', 'שני'];
    final bytes = <int>[];
    final ends = <int>[];
    for (final s in parts) {
      bytes.addAll(utf8.encode(s));
      ends.add(bytes.length);
    }
    final pages = SeforimIndexWriteEngine.unpackPdfPages(bytes, ends, [0, 2]);
    expect([for (final p in pages) p.pageIndex], [0, 2]);
    expect([for (final p in pages) p.reference], [parts[0], parts[2]]);
    expect([for (final p in pages) p.text], [parts[1], parts[3]]);
  });
}
