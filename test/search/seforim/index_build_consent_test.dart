import 'package:flutter_test/flutter_test.dart';
import 'package:otzaria/search/seforim/seforim_backend.dart';

/// The library index is built only with the user's consent (automatic index
/// updates, or an indexing run): Y-PLONI, issue 53 - opening the engine built
/// the whole index even with automatic updates off.
void main() {
  final backend = SeforimBackend.instance;
  tearDown(() => backend.buildAllowed = () => true);

  test('with consent nothing waits for the user', () async {
    backend.buildAllowed = () => true;
    expect(await backend.indexAwaitsConsent(), isFalse);
  });

  test('the not-built error says why', () {
    expect(
      const SeforimIndexNotBuilt().toString(),
      contains('automatic index updates are off'),
    );
  });
}
