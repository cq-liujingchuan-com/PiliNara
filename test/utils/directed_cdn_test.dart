import 'dart:convert';
import 'dart:io';

import 'package:PiliPlus/models/common/video/cdn_type.dart';
import 'package:PiliPlus/models/common/video/base_quality.dart';
import 'package:PiliPlus/models_new/live/live_room_play_info/codec.dart';
import 'package:PiliPlus/models_new/live/live_room_play_info/url_info.dart';
import 'package:PiliPlus/utils/directed_cdn.dart';
import 'package:PiliPlus/utils/video_utils.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('DirectedCdn 线路分档', () {
    test('联通优先，其次主流云厂商，再其他国内，最后海外/移动', () {
      expect(
        DirectedCdn.tierOf('cn-sh-cu-01-01.bilivideo.com'),
        DirectedTier.unicom,
      );
      for (final host in [
        'upos-sz-mirrorali.bilivideo.com',
        'upos-sz-mirroralio1.bilivideo.com',
        'upos-sz-mirrorcos.bilivideo.com',
        'upos-sz-mirrorcoso1.bilivideo.com',
        'upos-sz-mirrorhw.bilivideo.com',
        'upos-sz-mirror08h.bilivideo.com',
        'upos-tf-all-hw.bilivideo.com',
        'upos-tf-all-tx.bilivideo.com',
      ]) {
        expect(DirectedCdn.tierOf(host), DirectedTier.majorCloud, reason: host);
      }
      expect(
        DirectedCdn.tierOf('cn-sh-ct-01-01.bilivideo.com'),
        DirectedTier.otherDomestic,
      );
      expect(
        DirectedCdn.tierOf('cn-sh-cm-01-01.bilivideo.com'),
        DirectedTier.overseasOrMobile,
      );
      for (final host in [
        'upos-hz-mirrorakam.akamaized.net',
        'upos-sz-mirroraliov.bilivideo.com',
        'upos-sz-mirrorcosov.bilivideo.com',
        'upos-sz-mirrorhwov.bilivideo.com',
        'cn-hk-eq-01-01.bilivideo.com',
        'd1--ov-gotcha01.bilivideo.com',
      ]) {
        expect(
          DirectedCdn.tierOf(host),
          DirectedTier.overseasOrMobile,
          reason: host,
        );
      }
    });

    test('hostOf 兼容完整 URL、协议相对地址与裸 host', () {
      expect(
        DirectedCdn.hostOf('HTTPS://CDN.BiliVideo.com:443/a?x=1'),
        'cdn.bilivideo.com',
      );
      expect(
        DirectedCdn.hostOf('//cn-sh-cu-01-01.bilivideo.com/upgcxcode'),
        'cn-sh-cu-01-01.bilivideo.com',
      );
      expect(
        DirectedCdn.hostOf(' upos-sz-mirrorali.bilivideo.com '),
        'upos-sz-mirrorali.bilivideo.com',
      );
      expect(DirectedCdn.hostOf(''), '');
    });

    test('节点表在外时退化为内置厂商镜像并按档位排序', () {
      final plan = DirectedCdn.planHosts(
        extraHosts: [
          for (final service in CDNService.values)
            if (service.host != null) service.host!,
        ],
      );
      expect(plan, isNotEmpty);
      final tiers = [for (final host in plan) DirectedCdn.tierOf(host).index];
      expect(tiers, orderedEquals([...tiers]..sort()));
      expect(tiers.first, DirectedTier.majorCloud.index);
      expect(plan.toSet().length, plan.length);
    });
  });

  group('内置节点资产', () {
    late Map<String, List<String>> nodes;
    setUpAll(() {
      final raw = jsonDecode(File('assets/cdn_nodes.json').readAsStringSync());
      nodes = {
        for (final entry in (raw as Map<String, dynamic>).entries)
          entry.key: (entry.value as List).cast<String>(),
      };
    });

    test('全表去重后联通的 59 个节点排最前，其后才是主流厂商', () {
      final plan = DirectedCdn.planHosts(nodes: nodes);
      expect(plan.length, greaterThanOrEqualTo(362));
      expect(plan.toSet().length, plan.length);
      expect(
        DirectedCdn.countTier(plan, DirectedTier.unicom, nodes: nodes),
        59,
      );
      for (var i = 0; i < plan.length; i++) {
        final tier = DirectedCdn.tierOf(plan[i], nodes: nodes);
        if (i < 59) {
          expect(tier, DirectedTier.unicom, reason: plan[i]);
        } else {
          expect(tier, isNot(DirectedTier.unicom), reason: plan[i]);
        }
      }
      final majorCount = DirectedCdn.countTier(
        plan,
        DirectedTier.majorCloud,
        nodes: nodes,
      );
      expect(majorCount, greaterThan(0));
      expect(
        DirectedCdn.tierOf(plan[59], nodes: nodes),
        DirectedTier.majorCloud,
      );
      expect(
        DirectedCdn.countTier(
          plan,
          DirectedTier.overseasOrMobile,
          nodes: nodes,
        ),
        greaterThan(0),
      );
    });
  });

  group('VideoUtils 定向模式接管', () {
    const src =
        'https://upos-sz-mirrorcoso1.bilivideo.com/upgcxcode/01/v.m4s'
        '?os=coso1bv&upsig=abc%2bdef';
    const cu1 = 'cn-sh-cu-01-01.bilivideo.com';
    const cu2 = 'cn-bj-cu-02-02.bilivideo.com';

    setUp(() {
      VideoUtils.setDirectedTraffic(false);
      VideoUtils.debugDirectedNodes = null;
    });

    tearDown(() {
      VideoUtils.setDirectedTraffic(false);
      VideoUtils.debugDirectedNodes = null;
    });

    test('点播/音频/下载忽略手动与自动 CDN，固定使用联通节点并保留签名', () {
      VideoUtils.debugDirectedNodes = {
        '上海': ['cn-sh-ct-01-01.bilivideo.com', cu1],
        '北京': [cu2],
      };
      VideoUtils.customCDNUrl = 'custom.example.test';
      VideoUtils.autoCDN = true;
      VideoUtils.autoCdnHost = 'upos-sz-mirrorcos.bilivideo.com';
      VideoUtils.cdnService = CDNService.akamai;
      VideoUtils.disableAudioCDN = true;
      VideoUtils.directedTraffic = true;

      final first = VideoUtils.getCdnUrl([src]);
      final uri = Uri.parse(first);
      expect([cu1, cu2], contains(uri.host));
      expect(uri.path, Uri.parse(src).path);
      expect(uri.query, Uri.parse(src).query);
      // 同一轮播放生命周期内保持选中节点，不因每次取址而抖动。
      expect(VideoUtils.getCdnUrl([src]), first);
      expect(
        Uri.parse(VideoUtils.getCdnUrl([src], isAudio: true)).host,
        uri.host,
      );
      // 其它显式传入 CDN 的调用方（测速、规则测试）不受定向模式影响。
      expect(
        VideoUtils.getCdnUrl([src], defaultCDNService: CDNService.cos),
        Uri.parse(src).replace(host: CDNService.cos.host).toString(),
      );
    });

    test('节点表未就绪时先用阿里等主流厂商，绝不用自定义或海外', () {
      VideoUtils.customCDNUrl = 'custom.example.test';
      VideoUtils.cdnService = CDNService.akamai;
      VideoUtils.directedTraffic = true;
      final uri = Uri.parse(VideoUtils.getCdnUrl([src]));
      expect(DirectedCdn.tierOf(uri.host), DirectedTier.majorCloud);
      expect(
        DirectedCdn.planHosts(
          extraHosts: [
            for (final service in CDNService.values)
              if (service.host != null) service.host!,
          ],
        ),
        contains(uri.host),
      );
    });

    test('不可替换的 upgcxcode 地址不落回阿里云兜底', () {
      VideoUtils.directedTraffic = true;
      const blocked = 'https://bvc-api.bilivideo.com/upgcxcode/01/a.m4s?sig=x';
      expect(VideoUtils.getCdnUrl([blocked]), blocked);
    });

    test('直播只在服务端返回的 host 中按档位选，忽略手填直播 CDN', () {
      VideoUtils.debugDirectedNodes = {
        '上海': [cu1, 'cn-sh-cm-01-01.bilivideo.com'],
      };
      VideoUtils.liveCdnUrl = 'https://manual.live.example.test';
      VideoUtils.directedTraffic = true;
      final codec = CodecItem(
        codecName: 'avc',
        currentQn: LiveQuality.origin,
        acceptQn: const [LiveQuality.origin],
        baseUrl: '/live-bvc/123.flv?key=abc',
        urlInfo: [
          UrlInfo(host: 'https://cn-sh-cm-01-01.bilivideo.com', extra: '&a=1'),
          UrlInfo(host: 'https://$cu1', extra: '&a=2'),
          UrlInfo(host: 'https://cn-sh-cm-01-02.bilivideo.com', extra: '&a=3'),
        ],
      );
      expect(
        VideoUtils.getLiveCdnUrl(codec),
        'https://$cu1/live-bvc/123.flv?key=abc&a=2',
      );
      // 关闭定向模式后仍尊重原有手填直播 CDN。
      VideoUtils.setDirectedTraffic(false);
      expect(
        VideoUtils.getLiveCdnUrl(codec),
        'https://manual.live.example.test/live-bvc/123.flv?key=abc&a=1',
      );
    });
  });
}
