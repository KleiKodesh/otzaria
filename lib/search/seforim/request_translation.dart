// The app's side of the Otzaria request mapping. The mapping itself
// (OtzariaSearch: Otzaria's modes, options, distance, negative query, regex
// queries and every Otzaria value the engine leaves to its host) is the engine
// package's Otzaria profile, package:otzaria_search/otzaria_query.dart. A line
// regex (a pattern crossing spaces) runs in library search too (the engine's
// line_regex_search), as in Otzaria 7.6.2.
export 'package:otzaria_search/otzaria_query.dart';
