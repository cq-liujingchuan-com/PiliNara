import 'package:PiliPlus/utils/update_mirror.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const raw =
      'https://github.com/cq-liujingchuan-com/PiliNara/releases/download/v2.6.3/PiliNara_ios_2.6.3+6435.ipa';
  const p1 = 'https://gh-proxy.com/';
  const p2 = 'https://ghproxy.net/';

  test('mirror disabled never uses third-party relays', () {
    for (final proxy in [false, true]) {
      expect(
        UpdateMirror.downloadSources(
          raw,
          viaProxy: proxy,
          mirrorEnabled: false,
        ),
        [raw],
      );
    }
  });

  test(
    'enabled direct mode tries every mirror before falling back to GitHub',
    () {
      expect(
        UpdateMirror.downloadSources(raw, viaProxy: false, mirrorEnabled: true),
        ['$p1$raw', '$p2$raw', raw],
      );
    },
  );

  test('preferred mirror goes first and is not duplicated', () {
    expect(
      UpdateMirror.downloadSources(
        raw,
        viaProxy: false,
        mirrorEnabled: true,
        preferred: '$p2$raw',
      ),
      ['$p2$raw', '$p1$raw', raw],
    );
    expect(
      UpdateMirror.downloadSources(
        raw,
        viaProxy: false,
        mirrorEnabled: true,
        preferred: raw,
      ),
      ['$p1$raw', '$p2$raw', raw],
    );
  });

  test('proxied downloads keep GitHub first but still retry mirrors', () {
    expect(
      UpdateMirror.downloadSources(
        raw,
        viaProxy: true,
        mirrorEnabled: true,
        preferred: '$p1$raw',
      ),
      [raw, '$p1$raw', '$p2$raw'],
    );
  });

  test('mirror candidates survive an asset URL with query string', () {
    const signed = '$raw?token=abc';
    expect(
      UpdateMirror.downloadSources(
        signed,
        viaProxy: false,
        mirrorEnabled: true,
      ),
      ['$p1$signed', '$p2$signed', signed],
    );
  });
}
