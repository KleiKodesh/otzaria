// The semantic search scope over library, personal and attached books
// (ported from the old engine test to the seforim backend): the app's scope
// facets become the engine's book filter (BookCatalog.booksFor, the same as
// the lexical search), and the results carry each book's own key.
import 'package:flutter_test/flutter_test.dart';
import 'package:otzaria/models/books.dart';
import 'package:otzaria/search/seforim/seforim_backend.dart';
import 'package:otzaria/semantic_search/engine/seforim_semantic_backend.dart';
import 'package:otzaria/semantic_search/models/semantic_engine_models.dart';
import 'package:otzaria/semantic_search/models/semantic_engine_types.dart';
import 'package:otzaria/semantic_search/models/semantic_mode_gate.dart';
import 'package:otzaria/semantic_search/models/semantic_search_request.dart';

import 'engine/seforim_semantic_backend_test.dart' show FakePort, hit, meta;

const _userBase = 1 << 51;

class _ScopePort extends FakePort {
  _ScopePort(this.catalog);
  final BookCatalog catalog;

  @override
  Future<Map<int, SemanticLinePlace>> places(List<(int, int)> lines) async => {
    for (final (id, book) in lines)
      id: SemanticLinePlace(title: '', reference: '', filePath: catalog.of(book)!.key, segment: 0),
  };
}

void main() {
  const books = [
    (key: 'id:1', facet: '/c/id:1', id: 1),
    (key: 'uid:4', facet: '/uid:4', id: _userBase + 4),
    (key: 'db:lib:3', facet: '/db:lib:3', id: _userBase + 3),
  ];
  final catalog = BookCatalog({
    1: CatalogBook(TextBook(id: 1, title: 'id:1'), 'id:1', ['/c/id:1']),
  });
  for (final b in books.skip(1)) {
    catalog.byUserBookId[b.id] = CatalogBook(TextBook(title: b.key), b.key, [b.facet]);
  }

  for (final mode in SemanticLexicalMode.values) {
    test('the scope keeps exactly the selected books: $mode', () async {
      for (final selection in [
        [books[1]],
        [books[2]],
        [books[0], books[1]],
        books,
      ]) {
        final port = _ScopePort(catalog)
          ..books = catalog.booksFor
          ..hits = [for (final b in books) hit(books.indexOf(b) + 1, book: b.id)]
          ..sessionMeta = meta(lexicalTotal: selection.length);
        final backend = SeforimSemanticBackend(port: port);
        final facets = selection.map((book) => book.facet).toList();
        expect(
          facets.every((facet) => isSemanticScopeFacetSupported(facet, includeLexical: true)),
          isTrue,
        );
        final response = (await backend.search(
          SemanticSearchRequest(query: 'q', facets: semanticScopeFacets(facets), limit: 10, lexicalMode: mode),
          cancel: SemanticCancelHandle(),
        )).response;
        expect(response.results.map((result) => result.filePath).toSet(), selection.map((book) => book.key).toSet());
        expect(response.lexicalTotalCount, selection.length);
      }
    });
  }
}
