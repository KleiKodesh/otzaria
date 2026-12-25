import 'package:otzaria/search/models/search_result_list.dart';
import 'package:otzaria/search/search_engine_gateway.dart';

import 'result_lists.dart';

/// מנוע מזויף שלוכד את הבקשה האחרונה שהגיעה אליו.
class RecordingSearchEngine extends SearchEngineOperations {
  SearchEngineRequest? lastRequest;

  @override
  Stream<SearchResultList> search(SearchEngineRequest request) {
    lastRequest = request;
    return Stream.value(FakeResultList(const []));
  }

  @override
  Future<Map<String, int>> countByBook(SearchEngineRequest request) async {
    lastRequest = request;
    return const {};
  }
}
