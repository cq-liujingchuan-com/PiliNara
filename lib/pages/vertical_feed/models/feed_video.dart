import 'package:PiliPlus/models/model_rec_video_item.dart';
import 'package:PiliPlus/models/model_video.dart';

/// 竖屏流单条视频的轻量视图模型：
/// 只保留渲染与播放所需字段，避免把推荐流原始 JSON 模型带进 UI 层。
class FeedVideo {
  FeedVideo({
    this.aid,
    this.bvid,
    this.cid,
    this.cover,
    this.title,
    this.owner,
    this.stat,
    this.duration = 0,
    this.isFollowed = false,
  });

  final int? aid;
  final String? bvid;
  final String? cover;
  final String? title;
  final BaseOwner? owner;
  final BaseStat? stat;
  final int duration;

  /// 播放地址请求后才知道，取到后回填，避免重复请求 intro
  int? cid;

  bool isFollowed;
  bool liked = false;

  /// 拿到播放地址后才能确定：高大于宽即竖屏视频。
  /// 横屏是默认形态，不额外标记，只有竖屏才在 UI 上标出来。
  bool? isVertical;

  String? get upName => owner?.name;
  int? get upMid => owner?.mid;
  int? get viewCount => stat?.view;
  int? get danmakuCount => stat?.danmu;

  static FeedVideo fromRcmd(BaseRcmdVideoItemModel item) => FeedVideo(
    aid: item.aid,
    bvid: item.bvid,
    cid: item.cid,
    cover: item.cover,
    title: item.title,
    owner: item.owner,
    stat: item.stat,
    duration: item.duration < 0 ? 0 : item.duration,
    isFollowed: item.isFollowed,
  );

  /// 从既有视频页进入时的首条数据（args 由 VideoDetailPage 传入）
  static FeedVideo? fromArgs(Object? args) {
    if (args is! Map) return null;
    final bvid = args['bvid'];
    if (bvid is! String || bvid.isEmpty) return null;
    return FeedVideo(
      aid: args['aid'] is int ? args['aid'] as int : null,
      bvid: bvid,
      cid: args['cid'] is int ? args['cid'] as int : null,
      cover: args['cover'] is String ? args['cover'] as String : null,
      title: args['title'] is String ? args['title'] as String : null,
    );
  }

  String get shareUrl => 'https://www.bilibili.com/video/${bvid ?? ''}';
}
