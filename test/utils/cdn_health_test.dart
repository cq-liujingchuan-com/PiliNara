import 'package:PiliPlus/plugin/pl_player/models/data_source.dart';
import 'package:PiliPlus/utils/cdn_health.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const base = 'https://base.example.test/v.m4s';
  const backup1 = 'https://b1.example.test/v.m4s';
  const backup2 = 'https://b2.example.test/v.m4s';
  final now = DateTime(2026, 12, 25, 12);

  setUp(() async {
    CdnHealth.debugReset();
    await CdnHealth.ensureLoaded();
  });

  group('CdnHealth.normalizeResults', () {
    test('maps connectivity results to network buckets', () {
      expect(CdnHealth.normalizeResults([ConnectivityResult.mobile]), 'cell');
      expect(CdnHealth.normalizeResults([ConnectivityResult.wifi]), 'wifi');
      expect(
        CdnHealth.normalizeResults([ConnectivityResult.vpn]),
        'other',
      );
      expect(CdnHealth.normalizeResults([]), 'unknown');
      // 同时存在时 WiFi 优先
      expect(
        CdnHealth.normalizeResults([
          ConnectivityResult.mobile,
          ConnectivityResult.wifi,
        ]),
        'wifi',
      );
    });
  });

  group('CdnHealth.hostOf', () {
    test('extracts lower-case host, falls back to raw input', () {
      expect(CdnHealth.hostOf('https://Up.example.test:443/a.m4s?x=1'), 'up.example.test');
      expect(CdnHealth.hostOf('not a url'), 'not a url');
    });
  });

  group('CdnHealth.rank', () {
    test('keeps official order without evidence', () {
      expect(CdnHealth.rank('wifi', [base, backup1, backup2]), [base, backup1, backup2]);
    });

    test('dedups and drops empty entries', () {
      expect(
        CdnHealth.rank('wifi', ['', base, base, backup1]),
        [base, backup1],
      );
    });

    test('promotes a backup only when evidence is clearly better', () {
      CdnHealth.recordFailure('cell', 'base.example.test');
      CdnHealth.recordOpenSuccess('cell', 'b1.example.test', 300);
      expect(CdnHealth.rank('cell', [base, backup1, backup2]).first, backup1);
      // 另一网络类型互不影响
      expect(CdnHealth.rank('wifi', [base, backup1, backup2]).first, base);
    });

    test('keeps base when improvement is within margin', () {
      CdnHealth.recordOpenSuccess('wifi', 'base.example.test', 1000);
      CdnHealth.recordOpenSuccess('wifi', 'b1.example.test', 700);
      expect(CdnHealth.rank('wifi', [base, backup1]).first, base);
    });
  });

  group('CdnHealth scoring', () {
    test('failure raises score, success lowers it, decay pulls toward neutral', () {
      CdnHealth.recordFailure('wifi', 'base.example.test');
      final bad = CdnHealth.scoreOf(CdnHealth.debugEntry('wifi', 'base.example.test'));
      expect(bad, greaterThan(CdnHealth.neutralScore));

      CdnHealth.recordOpenSuccess('wifi', 'base.example.test', 300);
      final good = CdnHealth.scoreOf(CdnHealth.debugEntry('wifi', 'base.example.test'));
      expect(good, lessThan(bad));

      // 5 天后（>10 个半衰期）旧证据几乎完全回落向中性分
      final later = now.add(const Duration(days: 5));
      final decayed = CdnHealth.scoreOf(
        {'lat': 300, 'ok': 0.0, 'stall': 0.0, 'ts': now.millisecondsSinceEpoch},
        now: later,
      );
      expect(decayed, lessThan(bad));
      expect((decayed - CdnHealth.neutralScore).abs(), lessThan(10));
    });

    test('stall raises score', () {
      final before = CdnHealth.scoreOf(null);
      CdnHealth.recordStall('cell', 'base.example.test');
      final after = CdnHealth.scoreOf(CdnHealth.debugEntry('cell', 'base.example.test'));
      expect(after, greaterThan(before));
    });
  });

  group('NetworkSource candidates', () {
    test('stores an unmodifiable copy of official candidates', () {
      final urls = [base, backup1];
      final ds = NetworkSource(videoSource: base, audioSource: null, videoCandidates: urls);
      urls.add(backup2);
      expect(ds.videoCandidates, [base, backup1]);
      expect(() => ds.videoCandidates.add(backup2), throwsUnsupportedError);
      expect(ds.audioCandidates, isEmpty);
    });
  });
}
