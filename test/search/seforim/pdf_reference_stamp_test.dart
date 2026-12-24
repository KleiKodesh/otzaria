import 'package:flutter_test/flutter_test.dart';
import 'package:otzaria/indexing/repository/indexing_repository.dart';
import 'package:otzaria/search/seforim/seforim_index_writer.dart';
import 'package:otzaria_search/seforim_db.dart' as sdb;

class _Store implements UserIndexStore {
  final put = <sdb.UserDocument>[];
  @override
  Future<List<sdb.UserDocumentInfo>> documents() async => const [];
  @override
  Future<int> updateUserDocuments({
    List<sdb.UserDocument> put = const [],
    List<String> delete = const [],
    bool merge = true,
    bool economy = false,
  }) async {
    this.put.addAll(put);
    return put.length;
  }
}

/// A PDF put with its pages' references carries a text stamp; a zero stamp
/// marks one put before references were kept, which startup puts again
/// (IndexingRepository.userDocumentsToRefeed).
void main() {
  test('a PDF put with page references has a non-zero text stamp', () async {
    final store = _Store();
    final writer = SeforimIndexWriteEngine(
      store,
      libraryKeys: () => const [],
      onLibraryBookChanged: () {},
      metadataFingerprint: ({required title, required topics, extraFacets}) =>
          BigInt.one,
    );
    final packed = IndexingRepository.packPdfPages([
      (
        reference: 'ספר, פרק א',
        text: 'שורה ראשונה של עמוד ארוכה דיה',
        pageIndex: 0,
      ),
    ]);
    final added = await writer.addPdfBookBytes(
      title: 'ספר',
      topics: '',
      filePath: 'c:/docs/a.pdf',
      bytes: packed.bytes,
      ends: packed.ends,
      pageIndexes: packed.pageIndexes,
    );
    expect(added, greaterThan(0));
    await writer.commit();
    final stamp = SeforimStamp.decode(store.put.single.stamp)!;
    expect(stamp.textHash, isNot(BigInt.zero));
  });
}
