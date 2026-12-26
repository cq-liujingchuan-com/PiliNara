import 'package:PiliPlus/utils/pip_auto_entry_policy.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('automatic PiP is suppressed when pushing the vertical feed', () {
    expect(
      shouldSuppressAutoInAppPip(
        currentRoute: '/verticalFeed',
        manual: false,
        enteringVerticalFeed: false,
      ),
      isTrue,
    );
  });

  test('controller entry flag suppresses PiP even before GetX route updates', () {
    expect(
      shouldSuppressAutoInAppPip(
        currentRoute: '/videoV',
        manual: false,
        enteringVerticalFeed: true,
      ),
      isTrue,
    );
  });

  test('automatic PiP still works when leaving to ordinary pages', () {
    expect(
      shouldSuppressAutoInAppPip(
        currentRoute: '/searchResult',
        manual: false,
        enteringVerticalFeed: false,
      ),
      isFalse,
    );
  });

  test('explicit PiP request from the PiP button is never suppressed', () {
    expect(
      shouldSuppressAutoInAppPip(
        currentRoute: '/verticalFeed',
        manual: true,
        enteringVerticalFeed: true,
      ),
      isFalse,
    );
  });
}
