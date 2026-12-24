import 'package:flutter_test/flutter_test.dart';
import 'package:otzaria/models/books.dart';
import 'package:otzaria/search/seforim/seforim_backend.dart';
import 'package:otzaria_search/seforim_db.dart'
    show UserDocumentInfo, noteIdBase;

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
  test('an in-book range searches only its book', () {
    expect(catalog.booksOfKeys({'id:3'}), [3, noteIdBase + 3]);
  });
  test(
    'a personal document stored without its leading slash finds its book',
    () {
      final pdf = CatalogBook(TextBook(title: 'p'), '/home/u/a.pdf', const [
        '/p',
      ]);
      final c = BookCatalog({}, {'/home/u/a.pdf': pdf});
      c.attachUserDocuments(const [
        UserDocumentInfo(key: 'home/u/a.pdf', stamp: '', bookId: 7, lines: 1),
      ]);
      expect(c.of(7), same(pdf));
    },
  );
}
