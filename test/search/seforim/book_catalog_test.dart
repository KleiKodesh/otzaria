import 'package:flutter_test/flutter_test.dart';
import 'package:otzaria/models/books.dart';
import 'package:otzaria/search/models/search_engine_types.dart';
import 'package:otzaria/search/seforim/seforim_backend.dart';
import 'package:otzaria/search/seforim/seforim_search_engine_operations.dart';
import 'package:otzaria_search/seforim_db.dart' show noteIdBase;

/// A period and an author narrow the books together (Y-PLONI, issue 53:
/// 792 results instead of 12 when they were OR-ed); values of one dimension
/// stay OR-ed.
void main() {
  CatalogBook book(int id, List<String> facets) =>
      CatalogBook(TextBook(id: id, title: 'b$id'), 'id:$id', ['/c', ...facets]);
  final catalog = BookCatalog({
    1: book(1, ['/era/ראשונים', '/author/א']),
    2: book(2, ['/era/ראשונים', '/author/ב']),
    3: book(3, ['/era/אחרונים', '/author/א']),
    4: book(4, ['/era/אחרונים', '/author/ג']),
  });
  List<int> real(List<String> f) => [
    for (final id in catalog.booksFor(f)!)
      if (id < noteIdBase) id,
  ]..sort();

  test('an era and an author: books of both', () {
    expect(real(['/era/ראשונים', '/author/א']), [1]);
  });
  test('two authors: books of either', () {
    expect(real(['/author/א', '/author/ג']), [1, 3, 4]);
  });
  test('two eras and an author', () {
    expect(real(['/era/ראשונים', '/era/אחרונים', '/author/א']), [1, 3]);
  });
  test('dimension kind', () {
    expect(BookCatalog.dimensionKindOf('/author/א'), '/author');
    expect(BookCatalog.dimensionKindOf('/base'), '/base');
  });
  test('an in-book range: the engine line ranges of its book', () {
    expect(catalog.booksOfKeys({'id:3'}), [3, noteIdBase + 3]);
    expect(
      SeforimSearchEngineOperations.lineRangesFor(catalog, const [
        BookLineRange(filePath: 'id:3', start: 10, end: 20),
        BookLineRange(filePath: 'id:4', start: 5),
      ]),
      [(3, 10, 19), (4, 5, 0x7fffffff)],
    );
    expect(SeforimSearchEngineOperations.lineRangesFor(catalog, null), isNull);
  });
  test('a personal PDF page without a reference: title and page, as 7.6.2', () {
    String ref(String r, {bool pdf = true, int? page = 4}) =>
        SeforimSearchEngineOperations.pdfPageReference(
          r,
          isPdf: pdf,
          title: 'ספר',
          page: page,
        );
    expect(ref(''), 'ספר, עמוד 5');
    expect(ref('פרק א'), 'פרק א');
    expect(ref('', pdf: false), '');
    expect(ref('', page: null), '');
  });
}
