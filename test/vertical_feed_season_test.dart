import 'package:PiliPlus/models_new/video/video_detail/data.dart';
import 'package:PiliPlus/pages/vertical_feed/models/feed_video.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, dynamic> _episode({
  required int aid,
  required String? bvid,
  required int? cid,
  required String title,
  required String pic,
  int duration = 120,
  int width = 1920,
  int height = 1080,
  int view = 1000,
  int? pageCid,
}) => {
  'aid': aid,
  'bvid': bvid,
  'cid': cid,
  'title': title,
  'arc': {
    'aid': aid,
    'pic': pic,
    'title': title,
    'duration': duration,
    'dimension': {'width': width, 'height': height},
    'stat': {
      'view': view,
      'danmaku': 20,
      'reply': 30,
      'like': 40,
      'favorite': 1,
      'coin': 2,
      'share': 3,
    },
  },
  if (pageCid != null) 'page': {'cid': pageCid, 'page': 1, 'part': title},
};

Map<String, dynamic> _detail({Map<String, dynamic>? ugcSeason}) => {
  'bvid': 'BVcurrent',
  'aid': 100,
  'cid': 12,
  'title': '当前视频',
  'duration': 300,
  'copyright': 1,
  'pic': 'detail_cover.jpg',
  'owner': {'mid': 7, 'name': '测试UP', 'face': 'face.jpg'},
  'stat': {'view': 1234, 'danmaku': 56, 'reply': 78, 'like': 90},
  if (ugcSeason != null) 'ugc_season': ugcSeason,
};

void main() {
  group('FeedVideo UP 合集剧集', () {
    test('没有合集时不产生剧集列表', () {
      final detail = VideoDetailData.fromJson(_detail());
      expect(detail.ugcSeason, isNull);
      expect(FeedVideo.fromUgcSeason(detail), isEmpty);
    });

    test('按章节原始顺序展开全部剧集并补齐字段', () {
      final detail = VideoDetailData.fromJson(
        _detail(
          ugcSeason: {
            'id': 99,
            'title': '我的合集',
            'cover': 'season.jpg',
            'mid': 7,
            'sections': [
              {
                'id': 1,
                'title': '第一章',
                'episodes': [
                  _episode(
                    aid: 101,
                    bvid: 'BVfirst',
                    cid: 11,
                    title: '第一集',
                    pic: 'p1.jpg',
                    duration: 61,
                    width: 1080,
                    height: 1920,
                    view: 101,
                  ),
                  _episode(
                    aid: 102,
                    bvid: 'BVsecond',
                    cid: 12,
                    title: '第二集',
                    pic: 'p2.jpg',
                    duration: 62,
                    view: 102,
                  ),
                ],
              },
              {
                'id': 2,
                'title': '第二章',
                'episodes': [
                  _episode(
                    aid: 103,
                    bvid: 'BVthird',
                    cid: null,
                    pageCid: 13,
                    title: '第三集',
                    pic: 'p3.jpg',
                    duration: 63,
                    view: 103,
                  ),
                ],
              },
            ],
          },
        ),
      );

      final episodes = FeedVideo.fromUgcSeason(detail);
      expect(episodes.map((e) => e.bvid), [
        'BVfirst',
        'BVsecond',
        'BVthird',
      ]);
      expect(episodes.map((e) => e.title), ['第一集', '第二集', '第三集']);
      expect(episodes.map((e) => e.cid), [11, 12, 13]);

      final first = episodes[0];
      expect(first.aid, 101);
      expect(first.cover, 'p1.jpg');
      expect(first.upName, '测试UP');
      expect(first.upMid, 7);
      expect(first.upAvatar, 'face.jpg');
      expect(first.viewCount, 101);
      expect(first.danmakuCount, 20);
      expect(first.likeCount, 40);
      expect(first.replyCount, 30);
      expect(first.duration, 61);
      expect(first.copyright, 1);
      expect(first.isVertical, isTrue);
      expect(episodes[1].isVertical, isFalse);
      expect(first.shareUrl, 'https://www.bilibili.com/video/BVfirst');
    });

    test('跳过没有 bvid 或重复的剧集', () {
      final detail = VideoDetailData.fromJson(
        _detail(
          ugcSeason: {
            'id': 99,
            'title': '合集',
            'sections': [
              {
                'id': 1,
                'episodes': [
                  _episode(
                    aid: 101,
                    bvid: 'BVfirst',
                    cid: 11,
                    title: '第一集',
                    pic: 'p1.jpg',
                  ),
                  _episode(
                    aid: 101,
                    bvid: 'BVfirst',
                    cid: 11,
                    title: '重复',
                    pic: 'p1.jpg',
                  ),
                  _episode(
                    aid: 102,
                    bvid: null,
                    cid: 12,
                    title: '无效',
                    pic: 'p2.jpg',
                  ),
                  _episode(
                    aid: 103,
                    bvid: '',
                    cid: 13,
                    title: '空 bvid',
                    pic: 'p3.jpg',
                  ),
                ],
              },
            ],
          },
        ),
      );
      final episodes = FeedVideo.fromUgcSeason(detail);
      expect(episodes.map((e) => e.bvid), ['BVfirst']);
    });

    test('当前剧集按 bvid、cid、aid 依次定位', () {
      final episodes = [
        FeedVideo(aid: 101, bvid: 'BVfirst', cid: 11, title: '第一集'),
        FeedVideo(aid: 102, bvid: 'BVsecond', cid: 12, title: '第二集'),
        FeedVideo(aid: 103, bvid: 'BVthird', cid: 13, title: '第三集'),
      ];
      expect(FeedVideo.findSeasonIndex(episodes, bvid: 'BVsecond'), 1);
      // bvid 不在列表里时退回 cid
      expect(
        FeedVideo.findSeasonIndex(episodes, bvid: 'BVother', cid: 13),
        2,
      );
      // bvid / cid 都缺失时退回 aid
      expect(FeedVideo.findSeasonIndex(episodes, aid: 101), 0);
      // bvid 命中优先于其它字段
      expect(
        FeedVideo.findSeasonIndex(
          episodes,
          bvid: 'BVthird',
          cid: 11,
          aid: 101,
        ),
        2,
      );
      expect(
        FeedVideo.findSeasonIndex(episodes, bvid: 'BVother', cid: 99),
        -1,
      );
      expect(FeedVideo.findSeasonIndex(const [], bvid: 'BVfirst'), -1);
    });

    test('当前视频能在合集详情里定位到正确索引', () {
      final detail = VideoDetailData.fromJson(
        _detail(
          ugcSeason: {
            'id': 99,
            'title': '合集',
            'sections': [
              {
                'id': 1,
                'episodes': [
                  _episode(
                    aid: 101,
                    bvid: 'BVfirst',
                    cid: 11,
                    title: '第一集',
                    pic: 'p1.jpg',
                  ),
                  _episode(
                    aid: 102,
                    bvid: 'BVsecond',
                    cid: 12,
                    title: '第二集',
                    pic: 'p2.jpg',
                  ),
                ],
              },
            ],
          },
        ),
      );
      final episodes = FeedVideo.fromUgcSeason(detail);
      final seed = FeedVideo.fromDetail(detail, cid: 12);
      expect(
        FeedVideo.findSeasonIndex(
          episodes,
          bvid: seed.bvid,
          cid: seed.cid,
          aid: seed.aid,
        ),
        1,
      );
    });
  });

  group('FeedVideo 合集归属只用于展示入口', () {
    Map<String, dynamic> seasonDetail({String? title = '我的合集'}) => _detail(
      ugcSeason: {
        'id': 99,
        'title': title,
        'sections': [
          {
            'id': 1,
            'episodes': [
              _episode(
                aid: 101,
                bvid: 'BVfirst',
                cid: 11,
                title: '第一集',
                pic: 'p1.jpg',
              ),
              _episode(
                aid: 102,
                bvid: 'BVsecond',
                cid: 12,
                title: '第二集',
                pic: 'p2.jpg',
              ),
            ],
          },
        ],
      },
    );

    test('属于合集的推荐视频挂上标题、剧集列表与所在位置', () {
      final detail = VideoDetailData.fromJson(seasonDetail());
      final rec = FeedVideo(
        aid: 102,
        bvid: 'BVsecond',
        cid: 12,
        title: '第二集',
      );
      expect(rec.hasSeason, isFalse);
      expect(rec.attachSeason(detail), isTrue);
      expect(rec.hasSeason, isTrue);
      expect(rec.seasonDisplayTitle, '我的合集');
      expect(rec.seasonPosition, 1);
      expect(rec.seasonEpisodes.map((e) => e.bvid), ['BVfirst', 'BVsecond']);
    });

    test('没有合集或不属于该合集的视频不出现合集入口', () {
      final plain = FeedVideo(aid: 101, bvid: 'BVfirst', cid: 11);
      expect(
        plain.attachSeason(VideoDetailData.fromJson(_detail())),
        isFalse,
      );
      expect(plain.hasSeason, isFalse);

      final outsider = FeedVideo(aid: 999, bvid: 'BVother', cid: 99);
      expect(
        outsider.attachSeason(VideoDetailData.fromJson(seasonDetail())),
        isFalse,
      );
      expect(outsider.hasSeason, isFalse);
      expect(outsider.seasonEpisodes, isEmpty);
    });

    test('合集标题为空时回退成「合集」', () {
      final detail = VideoDetailData.fromJson(seasonDetail(title: '   '));
      final rec = FeedVideo(aid: 101, bvid: 'BVfirst', cid: 11);
      expect(rec.attachSeason(detail), isTrue);
      expect(rec.hasSeason, isTrue);
      expect(rec.seasonDisplayTitle, '合集');
    });
  });
}
