import 'package:PiliPlus/models/common/avatar_badge_type.dart';
import 'package:PiliPlus/models/video/play/url.dart';
import 'package:PiliPlus/pages/vertical_feed/controller.dart';
import 'package:PiliPlus/pages/vertical_feed/long_press_seek.dart';
import 'package:PiliPlus/pages/vertical_feed/models/feed_video.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('竖屏 UP 主资料与投币展示', () {
    test('粉丝数：不足一万显示原数，过万折算成万', () {
      final video = FeedVideo(bvid: 'BV1');
      expect(video.upFollower, isNull);
      video.upFollower = 999;
      expect(video.followerLabel, '999粉丝');
      video.upFollower = 12345;
      expect(video.followerLabel, '1.2万粉丝');
    });

    test('闪电标记：仅个人认证(0)与机构认证(1)显示，其余不显示', () {
      final video = FeedVideo(bvid: 'BV1');
      expect(video.upBadgeType, BadgeType.none);
      video.upOfficialType = -1;
      expect(video.upBadgeType, BadgeType.none);
      video.upOfficialType = 2;
      expect(video.upBadgeType, BadgeType.none);
      video.upOfficialType = 0;
      expect(video.upBadgeType, BadgeType.person);
      expect(video.upBadgeType.color, isNotNull);
      video.upOfficialType = 1;
      expect(video.upBadgeType, BadgeType.institution);
      expect(video.upBadgeType.color, isNotNull);
    });

    test('投币总数：不足一万带「个」，满一万带「万」', () {
      final video = FeedVideo(bvid: 'BV1', coinCount: 0);
      expect(video.coinLabel, '0个');
      video.coinCount = 9999;
      expect(video.coinLabel, '9999个');
      video.coinCount = 10000;
      expect(video.coinLabel, '1万');
      video.coinCount = 12345;
      expect(video.coinLabel, '1.2万');
    });

    test('接口总数未到时先显示已投数量，总数回来后叠加本地点投增量', () {
      final video = FeedVideo(bvid: 'BV1');
      expect(video.coinLabel, '0个');
      video.addCoinCount(2);
      expect(video.coinLabel, '2个');
      video.initCoinCount(100);
      expect(video.coinCount, 102);
      expect(video.coinLabel, '102个');
      video.addCoinCount(1);
      expect(video.coinCount, 103);
      // 迟到的重复初始化不能覆盖已经累加过的总数
      video.initCoinCount(50);
      expect(video.coinCount, 103);
    });

    test('详情已有投币总数时再投币直接累加', () {
      final video = FeedVideo(bvid: 'BV1', coinCount: 9999)
        ..addCoinCount(2);
      expect(video.coinCount, 10001);
      expect(video.coinLabel, '1万');
    });

    test('稍后再看：默认未加入，状态按条目各自记录', () {
      final first = FeedVideo(bvid: 'BV1');
      final second = FeedVideo(bvid: 'BV2');
      expect(first.isLater, isFalse);
      first.isLater = true;
      expect(first.isLater, isTrue);
      // 滑到别的视频不受上一条影响，滑回来仍保留
      expect(second.isLater, isFalse);
      expect(first.isLater, isTrue);
    });
  });

  group('竖屏长按横滑快进换算', () {
    const viewport = 400.0;
    const duration = 600000;
    int resolve(int base, double dx, {num scale = 90000}) =>
        resolveLongPressSeekMs(
          baseMs: base,
          dragDx: dx,
          viewportWidth: viewport,
          sliderScale: scale,
          durationMs: duration,
        );

    test('没位移时停在切入进度，不跳进度', () {
      expect(resolve(30000, 0), 30000);
    });

    test('位移只按相对切入点的距离线性换算，并带 40% 阻尼', () {
      // 90s（整屏换算）× 0.4 × 100px / 400px = 9s
      expect(resolve(30000, 100), 39000);
      expect(resolve(30000, -100), 21000);
      expect(resolve(30000, 50), 34500);
      expect(kLongPressSeekDamping, 0.4);
    });

    test('逐帧小幅拖动不会把位移重复累加', () {
      const base = 30000;
      var last = base;
      for (var px = 1; px <= 100; px++) {
        // 每帧都从切入进度起算，只传入相对切入点累计的总位移
        last = resolve(base, px.toDouble());
      }
      expect(last, resolve(base, 100));
      expect(last, 39000);
      // 旧实现以每帧目标进度为基准再加一次偏移，100 帧后会远超 39s。
      expect(last, lessThan(60000));
    });

    test('相对模式按视频时长等比换算，同样受阻尼约束', () {
      // 600s 视频，整屏 90% 时长 = 540s；0.4 阻尼后 100px 走 54s
      expect(resolve(100000, 100, scale: 540000), 154000);
    });

    test('进度夹在 0 到总时长之间', () {
      expect(resolve(1000, -100000), 0);
      expect(resolve(duration - 1000, 100000), duration);
    });

    test('时长或宽度未知时安全返回', () {
      expect(
        resolveLongPressSeekMs(
          baseMs: 30000,
          dragDx: 100,
          viewportWidth: viewport,
          sliderScale: 90000,
          durationMs: 0,
        ),
        0,
      );
      expect(resolve(30000, 100), 39000);
      expect(
        resolveLongPressSeekMs(
          baseMs: 30000,
          dragDx: 100,
          viewportWidth: 0,
          sliderScale: 90000,
          durationMs: duration,
        ),
        30000,
      );
    });
  });

  group('竖屏设置画质快照', () {
    test('从视频页带进来的画质列表、可选画质与当前画质被完整保留', () {
      final formats = [
        FormatItem(quality: 127, newDesc: '超高清 8K'),
        FormatItem(quality: 80, newDesc: '高清 1080P+'),
        FormatItem(quality: 64, newDesc: '高清 1080P'),
        FormatItem(quality: 32, newDesc: '清晰 480P'),
      ];
      final seed = VerticalFeedController.qualitySeedFromArgs({
        'initialFormats': formats,
        'initialAvailableQa': [127, 80, 64, 32],
        'initialQa': 80,
      });
      expect(seed, isNotNull);
      expect(seed!.formats.map((e) => e.quality), [127, 80, 64, 32]);
      expect(seed.formats[1].newDesc, '高清 1080P+');
      expect(seed.availableQa, [127, 80, 64, 32]);
      expect(seed.currentQa, 80);
    });

    test('非视频页入口或脏数据不产生画质快照', () {
      expect(VerticalFeedController.qualitySeedFromArgs(null), isNull);
      expect(VerticalFeedController.qualitySeedFromArgs(const {}), isNull);
      expect(
        VerticalFeedController.qualitySeedFromArgs(const {
          'initialFormats': null,
          'initialAvailableQa': null,
          'initialQa': null,
        }),
        isNull,
      );
      final seed = VerticalFeedController.qualitySeedFromArgs(const {
        'initialFormats': ['bad'],
        'initialAvailableQa': [80, 'bad', 64],
        'initialQa': '80',
      });
      expect(seed, isNotNull);
      expect(seed!.formats, isEmpty);
      expect(seed.availableQa, [80, 64]);
      expect(seed.currentQa, isNull);
    });
  });
}
