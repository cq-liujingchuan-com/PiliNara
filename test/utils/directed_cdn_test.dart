import 'package:PiliPlus/models/common/video/base_quality.dart';
import 'package:PiliPlus/models/common/video/cdn_type.dart';
import 'package:PiliPlus/models_new/live/live_room_play_info/codec.dart';
import 'package:PiliPlus/models_new/live/live_room_play_info/url_info.dart';
import 'package:PiliPlus/utils/directed_cdn.dart';
import 'package:PiliPlus/utils/video_utils.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('DirectedCdn 官方镜像判定', () {
    test('只承认 B 站官方国内云镜像，联通自建节点/海外/PCDN 都不算', () {
      for (final service in CDNService.values) {
        final host = service.host;
        if (host == null) continue;
        final domestic =
            !host.contains('akamaized') &&
            !host.contains('ov.') &&
            !host.contains('hk-bcache');
        expect(DirectedCdn.isOfficialMirror(host), domestic, reason: host);
      }
      expect(
        DirectedCdn.isOfficialMirror(
          'https://upos-sz-mirrorali.bilivideo.com/x',
        ),
        isTrue,
      );
      expect(
        DirectedCdn.isOfficialMirror('UPOS-SZ-MIRRORHW.BILIVIDEO.COM'),
        isTrue,
      );
      for (final host in [
        'cn-sccd-cu-01-09.bilivideo.com',
        'cn-sdqd-cu-01-22.bilivideo.com',
        'upos-sz-mirroraliov.bilivideo.com',
        'upos-hz-mirrorakam.akamaized.net',
        'd1--ov-gotcha01.bilivideo.com',
        'upos-sz-mirrorali.bilivideo.com.mcdn.example.com',
        '',
      ]) {
        expect(DirectedCdn.isOfficialMirror(host), isFalse, reason: host);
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
  });

  group('VideoUtils 定向模式接管', () {
    const cleanAli =
        'https://upos-sz-mirrorali.bilivideo.com/upgcxcode/01/v.m4s'
        '?os=hwbv&upsig=abc%2bdef';
    const cleanCos =
        'https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/01/v.m4s'
        '?os=cosbv&upsig=xyz';
    const cuNode = 'cn-sccd-cu-01-09.bilivideo.com';

    setUp(() {
      VideoUtils.setDirectedTraffic(false);
      VideoUtils.debugDirectedMobile = null;
      VideoUtils.customCDNUrl = null;
      VideoUtils.autoCDN = false;
      VideoUtils.autoCdnHost = null;
      VideoUtils.cdnService = CDNService.baseUrl;
      VideoUtils.disableAudioCDN = false;
    });

    tearDown(() {
      VideoUtils.setDirectedTraffic(false);
      VideoUtils.debugDirectedMobile = null;
      VideoUtils.customCDNUrl = null;
      VideoUtils.autoCDN = false;
      VideoUtils.autoCdnHost = null;
      VideoUtils.cdnService = CDNService.baseUrl;
      VideoUtils.disableAudioCDN = false;
    });

    test('移动数据下保留服务端官方非 PCDN 地址，忽略手动/海外设置', () {
      VideoUtils.debugDirectedMobile = true;
      VideoUtils.customCDNUrl = 'custom.example.test';
      VideoUtils.autoCDN = false;
      VideoUtils.autoCdnHost = null;
      VideoUtils.cdnService = CDNService.akamai;
      VideoUtils.disableAudioCDN = true;
      VideoUtils.setDirectedTraffic(true);

      // 服务端给的第一条就是干净的官方镜像：原样使用，不改 host、不动签名。
      expect(VideoUtils.getCdnUrl([cleanAli, cleanCos]), cleanAli);
      expect(
        VideoUtils.getCdnUrl([cleanAli], isAudio: true),
        cleanAli,
      );
      // 官方镜像排在 PCDN 之后也优先选官方那条。
      expect(
        VideoUtils.getCdnUrl([
          'https://upos-sz-mirrorali.bilivideo.com:4483/upgcxcode/01/a.m4s?os=mcdn',
          cleanCos,
        ]),
        cleanCos,
      );
    });

    test('定向模式采用自动 CDN 选出的最快官方镜像，非官方 host 一律忽略', () {
      VideoUtils.debugDirectedMobile = true;
      VideoUtils.setDirectedTraffic(true);

      // 自动测速选中腾讯云 cos：即使服务端首条是阿里云，也改写到 cos，签名不动。
      VideoUtils.autoCDN = true;
      VideoUtils.autoCdnHost = CDNService.cos.host;
      expect(VideoUtils.getCdnUrl([cleanAli, cleanCos]), cleanCos);
      final rewritten = Uri.parse(cleanAli).replace(host: CDNService.cos.host);
      expect(VideoUtils.getCdnUrl([cleanAli]), rewritten.toString());
      expect(
        VideoUtils.getCdnUrl([cleanAli], isAudio: true),
        rewritten.toString(),
      );

      // 自动结果若被污染成非官方节点，定向模式绝不采用。
      VideoUtils.autoCdnHost = cuNode;
      expect(VideoUtils.getCdnUrl([cleanAli]), cleanAli);
    });

    test('PCDN 地址改写到官方镜像：回落 443、保留路径与签名', () {
      VideoUtils.debugDirectedMobile = true;
      VideoUtils.setDirectedTraffic(true);
      // 非标端口 + os=mcdn 的镜像地址：同一 host 回落 443。
      final portUrl = VideoUtils.getCdnUrl([
        'https://upos-sz-mirrorali.bilivideo.com:4483/upgcxcode/76/83/a.m4s?os=mcdn&upsig=s1',
      ]);
      final p1 = Uri.parse(portUrl);
      expect(p1.host, 'upos-sz-mirrorali.bilivideo.com');
      expect(p1.hasPort ? p1.port : 443, 443);
      expect(p1.path, '/upgcxcode/76/83/a.m4s');
      expect(p1.query, 'os=mcdn&upsig=s1');
      // 联通自建/PCDN 节点：改到官方兜底镜像，绝不再返回 -cu- 主机。
      final cuUrl = VideoUtils.getCdnUrl([
        'https://$cuNode/upgcxcode/29/85/b.m4s?os=hwbv&upsig=s2',
      ]);
      final p2 = Uri.parse(cuUrl);
      expect(p2.host, DirectedCdn.fallbackMirror);
      expect(p2.path, '/upgcxcode/29/85/b.m4s');
      expect(p2.query, 'os=hwbv&upsig=s2');
    });

    test('不可跨 host 的 /v1/resource 与受保护前缀保持原样', () {
      VideoUtils.debugDirectedMobile = true;
      VideoUtils.setDirectedTraffic(true);
      const resource =
          'https://upos-sz-mirrorali.bilivideo.com:8082/v1/resource/abc?os=mcdn';
      expect(VideoUtils.getCdnUrl([resource]), resource);
      const blocked = 'https://bvc-api.bilivideo.com/upgcxcode/01/a.m4s?sig=x';
      expect(VideoUtils.getCdnUrl([blocked]), blocked);
    });

    test('WiFi 下定向模式不接管，沿用原有自定义 CDN', () {
      VideoUtils.debugDirectedMobile = false;
      VideoUtils.customCDNUrl = 'custom.example.test';
      VideoUtils.setDirectedTraffic(true);
      final uri = Uri.parse(VideoUtils.getCdnUrl([cleanAli]));
      expect(uri.host, 'custom.example.test');
      expect(uri.path, Uri.parse(cleanAli).path);
      expect(uri.query, Uri.parse(cleanAli).query);
      expect(VideoUtils.effectiveCdnDesc(), contains('待命'));
    });

    test('直播只在移动数据下接管：忽略手填 CDN，用服务端首个 host', () {
      VideoUtils.debugDirectedMobile = true;
      VideoUtils.liveCdnUrl = 'https://manual.live.example.test';
      VideoUtils.setDirectedTraffic(true);
      final codec = CodecItem(
        codecName: 'avc',
        currentQn: LiveQuality.origin,
        acceptQn: const [LiveQuality.origin],
        baseUrl: '/live-bvc/123.flv?key=abc',
        urlInfo: [
          UrlInfo(host: 'https://cn-sh-cm-01-01.bilivideo.com', extra: '&a=1'),
          UrlInfo(host: 'https://$cuNode', extra: '&a=2'),
        ],
      );
      expect(
        VideoUtils.getLiveCdnUrl(codec),
        'https://cn-sh-cm-01-01.bilivideo.com/live-bvc/123.flv?key=abc&a=1',
      );
      // WiFi 下不接管，仍尊重原有手填直播 CDN。
      VideoUtils.debugDirectedMobile = false;
      expect(
        VideoUtils.getLiveCdnUrl(codec),
        'https://manual.live.example.test/live-bvc/123.flv?key=abc&a=1',
      );
    });
  });
}
