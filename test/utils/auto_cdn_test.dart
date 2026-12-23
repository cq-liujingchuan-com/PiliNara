import 'package:PiliPlus/models/common/video/cdn_type.dart';
import 'package:PiliPlus/utils/auto_cdn.dart';
import 'package:PiliPlus/utils/cdn_speed_tester.dart';
import 'package:PiliPlus/utils/video_utils.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('VideoUtils.switchCdnHost', () {
    test('可跨 host 的 /upgcxcode/ 地址换节点并回落 443，签名原样保留', () {
      const source =
          'http://upos-sz-mirrorali.bilivideo.com:4483/upgcxcode/01/v.m4s?os=hwbv&upsig=a%2Bb';
      final result = VideoUtils.switchCdnHost(source, CDNService.cos.host!);
      final uri = Uri.parse(result!);
      expect(uri.scheme, 'https');
      expect(uri.host, CDNService.cos.host!);
      expect(uri.hasPort ? uri.port : 443, 443);
      expect(uri.path, '/upgcxcode/01/v.m4s');
      expect(uri.query, 'os=hwbv&upsig=a%2Bb');
    });

    test('已是目标 host 的标准 https 地址原样返回', () {
      const source =
          'https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/01/v.m4s?os=hwbv';
      expect(VideoUtils.switchCdnHost(source, CDNService.cos.host!), source);
    });

    test('不可移植路径、空值与空 host 不被破坏', () {
      const resource =
          'https://upos-sz-mirrorali.bilivideo.com:8082/v1/resource/abc?os=mcdn';
      expect(
        VideoUtils.switchCdnHost(resource, CDNService.cos.host!),
        resource,
      );
      expect(VideoUtils.switchCdnHost(null, CDNService.cos.host!), isNull);
      expect(VideoUtils.switchCdnHost('', CDNService.cos.host!), '');
      const source =
          'https://upos-sz-mirrorali.bilivideo.com/upgcxcode/01/v.m4s';
      expect(VideoUtils.switchCdnHost(source, ''), source);
    });

    test('mcdn 的 /v1/resource/upgcxcode/ 路径不能搬到官方镜像', () {
      const mcdn =
          'https://xy36x248x200x206xy.mcdn.bilivideo.cn:8082/v1/resource/upgcxcode/99/a.m4s?os=hwo1bv&upsig=abc';
      expect(VideoUtils.switchCdnHost(mcdn, CDNService.cos.host!), mcdn);
      expect(VideoUtils.urlForHost([mcdn], CDNService.cos.host!), isNull);
    });
  });

  group('VideoUtils.urlForHost', () {
    const clean =
        'https://upos-sz-mirrorali.bilivideo.com/upgcxcode/01/v.m4s?os=hwbv&upsig=abc';
    test('普通云镜像由 /upgcxcode/ 样本改写生成', () {
      final url = VideoUtils.urlForHost([clean], CDNService.hw.host!);
      final uri = Uri.parse(url!);
      expect(uri.host, CDNService.hw.host);
      expect(uri.query, 'os=hwbv&upsig=abc');
    });

    test('akamai 只接受样本里自带签名的地址，不能拿别家签名改写', () {
      expect(VideoUtils.urlForHost([clean], CDNService.akamai.host!), isNull);
      const akamai =
          'https://upos-hz-mirrorakam.akamaized.net/upgcxcode/01/v.m4s?hdnts=xyz';
      expect(
        VideoUtils.urlForHost([clean, akamai], CDNService.akamai.host!),
        akamai,
      );
    });

    test('不可移植的 PCDN 样本无法生成其他节点地址', () {
      const pcdn =
          'https://upos-sz-mirrorali.bilivideo.com:8082/v1/resource/abc';
      expect(VideoUtils.urlForHost([pcdn], CDNService.cos.host!), isNull);
      expect(VideoUtils.urlForHost([clean], ''), isNull);
    });

    test('跳过 mcdn 的不可移植首址，改用后面的官方镜像样本', () {
      const mcdn =
          'https://xy36x248x200x206xy.mcdn.bilivideo.cn:8082/v1/resource/upgcxcode/99/a.m4s?os=hwo1bv';
      final url = VideoUtils.urlForHost([mcdn, clean], CDNService.cos.host!);
      expect(Uri.parse(url!).host, CDNService.cos.host);
      expect(Uri.parse(url).path, '/upgcxcode/01/v.m4s');
    });
  });

  group('AutoCdn 选路', () {
    const ali = 'upos-sz-mirrorali.bilivideo.com';
    const cos = 'upos-sz-mirrorcos.bilivideo.com';
    const hw = 'upos-sz-mirrorhw.bilivideo.com';

    test('没有当前节点时取速度最高的可用节点，忽略失败与非法值', () {
      final pick = AutoCdn.selectForTesting([
        (host: ali, speed: 1.2),
        (host: cos, speed: null),
        (host: hw, speed: 3.5),
        (host: 'x.example', speed: 0),
        (host: 'y.example', speed: double.nan),
      ], null);
      expect(pick?.host, hw);
      expect(pick?.speed, 3.5);
    });

    test('当前节点不是最快就切到实测最快，不再有够快就不切的迟滞', () {
      final results = [
        (host: ali, speed: 3.0),
        (host: cos, speed: 3.6),
      ];
      expect(AutoCdn.selectForTesting(results, ali)?.host, cos);
    });

    test('综合分比较：含 TTFB 与停顿扣分后的第一名胜出，当前节点不再受保护', () {
      final pick = AutoCdn.selectMetricsForTesting([
        (host: ali, speed: 4.0, score: 2.1),
        (host: cos, speed: 5.0, score: 4.2),
        (host: hw, speed: 6.0, score: 3.3),
      ], ali);
      expect(pick?.host, cos);
      expect(pick?.speed, 5.0);
    });

    test('未测完的节点 score 为空不参与，即使它的残片吞吐看起来很高', () {
      final pick = AutoCdn.selectMetricsForTesting([
        (host: ali, speed: 9.0, score: null),
        (host: cos, speed: 1.2, score: 1.0),
      ], ali);
      expect(pick?.host, cos);
    });

    test('别的节点明显更快时切到最快的那个', () {
      final pick = AutoCdn.selectForTesting([
        (host: ali, speed: 1.0),
        (host: cos, speed: 3.0),
        (host: hw, speed: 5.0),
      ], ali);
      expect(pick?.host, hw);
    });

    test('当前节点测速失败时切到最快可用节点', () {
      final pick = AutoCdn.selectForTesting([
        (host: ali, speed: null),
        (host: cos, speed: 0.8),
        (host: hw, speed: 2.4),
      ], ali);
      expect(pick?.host, hw);
    });

    test('当前节点已确认打不开时强制排除它，即使它测速最快', () {
      final pick = AutoCdn.selectForTesting(
        [
          (host: ali, speed: 8.0),
          (host: cos, speed: 1.0),
          (host: hw, speed: 4.0),
        ],
        ali,
        forceSwitch: true,
      );
      expect(pick?.host, hw);
    });

    test('除当前节点外全部不可用时不乱切，全部失败返回 null', () {
      expect(
        AutoCdn.selectForTesting(
          [
            (host: ali, speed: 8.0),
            (host: cos, speed: null),
            (host: hw, speed: 0),
          ],
          ali,
          forceSwitch: true,
        ),
        isNull,
      );
      expect(
        AutoCdn.selectForTesting([
          (host: ali, speed: null),
          (host: cos, speed: null),
        ], ali),
        isNull,
      );
    });

    test('复赛大样本第一名胜出，即使初赛第一名是另一个节点', () {
      final pick = AutoCdn.selectTournamentForTesting(
        screen: [
          (host: ali, speed: 9.0, score: 9.0),
          (host: cos, speed: 6.0, score: 6.0),
          (host: hw, speed: 5.0, score: 5.0),
        ],
        finals: [
          (host: cos, speed: 8.0, score: 7.5),
          (host: hw, speed: 5.5, score: 5.2),
        ],
        currentHost: ali,
      );
      expect(pick?.host, cos);
      expect(pick?.speed, 8.0);
    });

    test('复赛全部超时或失败时退回初赛最佳有效节点', () {
      final pick = AutoCdn.selectTournamentForTesting(
        screen: [
          (host: ali, speed: 3.0, score: 2.8),
          (host: cos, speed: 2.0, score: 1.9),
        ],
        finals: [
          (host: cos, speed: 9.0, score: null),
        ],
        currentHost: ali,
      );
      expect(pick?.host, ali);
    });

    test('复赛强制排除打不开的当前节点', () {
      final pick = AutoCdn.selectTournamentForTesting(
        screen: [
          (host: ali, speed: 9.0, score: 9.0),
          (host: cos, speed: 2.0, score: 2.0),
          (host: hw, speed: 1.0, score: 1.0),
        ],
        finals: [
          (host: ali, speed: 9.0, score: 9.0),
          (host: cos, speed: 1.5, score: 1.5),
        ],
        currentHost: ali,
        forceSwitch: true,
      );
      expect(pick?.host, cos);
    });

    test('初赛只取综合分最高的前 N 名，残片与失败不占名额', () {
      final shortlist = AutoCdn.shortlistForTesting([
        (host: ali, speed: 9.0, score: null),
        (host: cos, speed: 6.0, score: 6.0),
        (host: hw, speed: null, score: null),
        (host: 'a', speed: 5.0, score: 5.0),
        (host: 'b', speed: 4.0, score: 4.0),
      ], limit: 2);
      expect(shortlist, [cos, 'a']);
    });
  });

  group('CdnSpeedTester.scoreFor', () {
    test('平稳节点不扣分，累计停顿与最长冻住分别扣分', () {
      const speed = 5.0;
      final steady = CdnSpeedTester.scoreFor(
        speed: speed,
        elapsedUs: 4000000,
        stallUs: 0,
        maxGapUs: 100000,
        completed: true,
      );
      expect(steady, speed);
      final jitter = CdnSpeedTester.scoreFor(
        speed: speed,
        elapsedUs: 4000000,
        stallUs: 1000000,
        maxGapUs: 100000,
        completed: true,
      );
      final frozen = CdnSpeedTester.scoreFor(
        speed: speed,
        elapsedUs: 4000000,
        stallUs: 1000000,
        maxGapUs: 1000000,
        completed: true,
      );
      expect(jitter, lessThan(steady!));
      expect(frozen, lessThan(jitter!));
      expect(frozen, closeTo(speed / 1.5, 1e-9));
    });

    test('未测完的残片、非正分与非有限值都不参与排名', () {
      double? score(double speed, {bool completed = true}) =>
          CdnSpeedTester.scoreFor(
            speed: speed,
            elapsedUs: 2000000,
            stallUs: 0,
            maxGapUs: 0,
            completed: completed,
          );
      expect(score(9.0, completed: false), isNull);
      expect(score(0), isNull);
      expect(score(-1), isNull);
      expect(score(double.infinity), isNull);
    });
  });

  group('自动择优的真实播放校验', () {
    const video =
        'https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/01/v.m4s?os=cosbv&upsig=v';
    const audio =
        'https://upos-sz-mirrorhwo1.bilivideo.com/upgcxcode/01/a.m4s?os=hwo1bv&upsig=a';
    const mcdnAudio =
        'https://xy36x248x200x206xy.mcdn.bilivideo.cn:8082/v1/resource/upgcxcode/01/a.m4s?os=hwo1bv';
    const cos = 'upos-sz-mirrorcos.bilivideo.com';

    test('视频能下但音频测不通的候选整条淘汰', () {
      const ok = CdnSpeedResult(4.0, '4MB/s', score: 4.0, completed: true);
      expect(
        CdnSpeedTester.mergePairForTesting(ok, CdnSpeedResult.fail),
        same(CdnSpeedResult.fail),
      );
      expect(CdnSpeedTester.mergePairForTesting(ok, ok), same(ok));
      expect(CdnSpeedTester.mergePairForTesting(ok, null), same(ok));
    });

    test('音频只有 mcdn 不可移植地址时没有可用候选', () {
      expect(
        AutoCdn.candidateHostsForTesting(
          videoUrls: [video],
          audioUrls: [mcdnAudio],
        ),
        isEmpty,
      );
    });

    test('音频有官方可移植地址时生成候选，但不再选回真实播放失败的节点', () {
      final all = AutoCdn.candidateHostsForTesting(
        videoUrls: [video],
        audioUrls: [mcdnAudio, audio],
        currentHost: cos,
      );
      expect(all, contains(cos));
      AutoCdn.markUnhealthyForTesting(cos);
      final remaining = AutoCdn.candidateHostsForTesting(
        videoUrls: [video],
        audioUrls: [mcdnAudio, audio],
        currentHost: cos,
        clearFailures: false,
      );
      expect(remaining, isNotEmpty);
      expect(remaining, isNot(contains(cos)));
    });
  });
}
