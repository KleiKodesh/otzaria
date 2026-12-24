import 'package:flutter_test/flutter_test.dart';
import 'package:otzaria/search/models/search_configuration.dart'
    show SearchMode;
import 'package:otzaria/search/models/search_engine_types.dart';
import 'package:otzaria/search/search_engine_gateway.dart';
import 'package:otzaria/search/seforim/request_translation.dart' as tr;
import 'package:otzaria/search/seforim/seforim_search_engine_operations.dart';

/// Otzaria 7.6.2 continues a match onto the next line except in fuzzy
/// search, any order, vocalized search and the paragraph / section scopes
/// (Y-PLONI, issue 53: approximate `קריאת שמע` took 132 s with it on).
void main() {
  bool rule(SearchEngineRequest r, tr.SearchMode m) =>
      SeforimSearchEngineOperations.crossLineFor(r, m);
  SearchEngineRequest req({
    bool anyOrder = false,
    bool nikud = false,
    SearchScope scope = SearchScope.wordDistance,
    Map<String, Map<String, bool>> options = const {},
  }) => SearchEngineRequest(
    query: 'קריאת שמע',
    facets: const [],
    searchMode: SearchMode.advanced,
    anyOrder: anyOrder,
    matchNikud: nikud,
    scope: scope,
    searchOptions: options,
  );

  test('exact and advanced in order: on', () {
    expect(rule(req(), tr.SearchMode.exact), isTrue);
    expect(rule(req(), tr.SearchMode.advanced), isTrue);
  });
  test('fuzzy: off', () => expect(rule(req(), tr.SearchMode.fuzzy), isFalse));
  test('any order: off', () {
    expect(rule(req(anyOrder: true), tr.SearchMode.advanced), isFalse);
  });
  test('vocalized: off', () {
    expect(rule(req(nikud: true), tr.SearchMode.exact), isFalse);
    expect(
      rule(
        req(
          options: {
            'שמע_1': {tr.OtzariaOption.nikud: true},
          },
        ),
        tr.SearchMode.advanced,
      ),
      isFalse,
    );
  });
  test('paragraph and section scope: off', () {
    expect(
      rule(req(scope: SearchScope.sameParagraph), tr.SearchMode.advanced),
      isFalse,
    );
    expect(
      rule(req(scope: SearchScope.sameSection), tr.SearchMode.advanced),
      isFalse,
    );
  });
}
