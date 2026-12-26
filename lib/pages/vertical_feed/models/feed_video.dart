import 'package:PiliPlus/models/model_rec_video_item.dart';
import 'package:PiliPlus/models_new/video/video_detail/data.dart';
import 'package:PiliPlus/models_new/video/video_detail/episode.dart';

/// 竖屏流单条视频的轻量视图模型：
/// 只保留渲染与播放所需字段，避免把接口原始 JSON 模型带进 UI 层。
class FeedVideo {
  FeedVideo({
    this.aid,
    this.bvid,
    this.cid,
    this.cover,
    this.title,
    this.upName,
    this.upMid,
    this.upAvatar,
    this.viewCount,
    this.danmakuCount,
    this.likeCount,
    this.replyCount,
    this.duration = 0,
    this.isFollowed = false,
    this.copyright = 1,
    this.isVertical,
  });

  int? aid;
  String? bvid;
  String? cover;
  String? title;

  /// 播放地址请求后才知道，取到后回填，避免重复请求 intro
  int? cid;

  String? upName;
  int? upMid;

  /// UP 主头像：推荐流卡片不带，取到播放地址或详情后回填
  String? upAvatar;
  int? viewCount;
  int? danmakuCount;
  int? likeCount;

  /// 评论数：评论按钮上显示的就是它，和点开的评论列表同一个来源
  /// （详情接口的 stat.reply）。推荐流卡片不一定带，取详情后回填。
  int? replyCount;

  int duration;

  bool isFollowed;
  bool liked = false;

  /// 投币数量：竖屏流里就地投币，投过就记在这一条上
  int coinNum = 0;

  /// 是否已收藏、收藏总数
  bool hasFav = false;
  int favCount = 0;

  /// 1=自制（最多投 2 币）、2=转载（只能投 1 币）：
  /// 推荐流卡片不带这个字段，取详情/播放地址时再回填。
  int copyright;

  /// 拿到播放地址后才能确定：高大于宽即竖屏视频。
  /// 横屏是默认形态，不额外标记，只有竖屏才在 UI 上标出来。
  bool? isVertical;

  String get shareUrl => 'https://www.bilibili.com/video/${bvid ?? ''}';

  static FeedVideo fromRcmd(BaseRcmdVideoItemModel item) => FeedVideo(
    aid: item.aid,
    bvid: item.bvid,
    // 推荐流的 cid 不可靠（可能是 0），只认真正大于 0 的
    cid: (item.cid ?? 0) > 0 ? item.cid : null,
    cover: item.cover,
    title: item.title,
    upName: item.owner.name,
    upMid: item.owner.mid,
    viewCount: item.stat.view,
    danmakuCount: item.stat.danmu,
    likeCount: item.stat.like,
    duration: item.duration < 0 ? 0 : item.duration,
    isFollowed: item.isFollowed,
  );

  /// 常规视频页点「竖屏」时用已加载的详情直接构造首条：
  /// 不再请求接口，播放器也不用重新初始化，进度接着原来的播。
  static FeedVideo fromDetail(VideoDetailData detail, {int? cid}) => FeedVideo(
    aid: detail.aid,
    bvid: detail.bvid,
    cid: ((cid ?? detail.cid) ?? 0) > 0 ? (cid ?? detail.cid) : null,
    cover: detail.pic,
    title: detail.title,
    upName: detail.owner?.name,
    upMid: detail.owner?.mid,
    upAvatar: detail.owner?.face,
    viewCount: detail.stat?.view,
    danmakuCount: detail.stat?.danmaku,
    likeCount: detail.stat?.like,
    replyCount: detail.stat?.reply,
    duration: detail.duration ?? 0,
    copyright: detail.copyright ?? 1,
  );

  /// UP 主合集（ugc_season）里的全部剧集，按接口原有章节与顺序展开。
  ///
  /// 只有带有效 bvid 的剧集才进入竖屏播放列表；当前视频是否属于合集
  /// 由 [findSeasonIndex] 判断，找不到时调用方不应启用剧集模式。
  static List<FeedVideo> fromUgcSeason(VideoDetailData detail) {
    final season = detail.ugcSeason;
    final sections = season?.sections;
    if (season == null || sections == null || sections.isEmpty) {
      return const <FeedVideo>[];
    }
    final owner = detail.owner;
    final list = <FeedVideo>[];
    final seen = <String>{};
    for (final section in sections) {
      for (final episode in section.episodes ?? const <EpisodeItem>[]) {
        final bvid = episode.bvid;
        if (bvid == null || bvid.isEmpty || !seen.add(bvid)) continue;
        final arc = episode.arc;
        final stat = arc?.stat;
        final dimension = arc?.dimension ?? episode.page?.dimension;
        final pages = episode.pages;
        final cid =
            episode.cid ??
            episode.page?.cid ??
            (pages != null && pages.isNotEmpty ? pages.first.cid : null);
        final bool? isVertical =
            dimension != null &&
                dimension.width != null &&
                dimension.height != null
            ? dimension.isVertical
            : null;
        list.add(
          FeedVideo(
            aid: episode.aid ?? arc?.aid,
            bvid: bvid,
            cid: (cid ?? 0) > 0 ? cid : null,
            cover: episode.cover ?? episode.page?.firstFrame,
            title: episode.title ?? arc?.title ?? episode.page?.part,
            upName: owner?.name ?? arc?.author?.name,
            upMid: owner?.mid ?? arc?.author?.mid,
            upAvatar: owner?.face ?? arc?.author?.face,
            viewCount: stat?.view,
            danmakuCount: stat?.danmaku,
            likeCount: stat?.like,
            replyCount: stat?.reply,
            duration: arc?.duration ?? episode.page?.duration ?? 0,
            copyright: detail.copyright ?? 1,
            isVertical: isVertical,
          ),
        );
      }
    }
    return list;
  }

  /// 在合集剧集列表里定位当前视频：优先 bvid，其次 cid / aid。
  /// 返回 -1 表示当前视频不在这个合集里。
  static int findSeasonIndex(
    List<FeedVideo> episodes, {
    String? bvid,
    int? cid,
    int? aid,
  }) {
    if (episodes.isEmpty) return -1;
    if (bvid != null && bvid.isNotEmpty) {
      final index = episodes.indexWhere((e) => e.bvid == bvid);
      if (index >= 0) return index;
    }
    if (cid != null && cid > 0) {
      final index = episodes.indexWhere((e) => e.cid == cid);
      if (index >= 0) return index;
    }
    if (aid != null && aid > 0) {
      final index = episodes.indexWhere((e) => e.aid == aid);
      if (index >= 0) return index;
    }
    return -1;
  }

  /// 进入竖屏流时带过来的首条：优先用调用方构造好的对象
  static FeedVideo? fromArgs(Object? args) {
    if (args is! Map) return null;
    final seed = args['seed'];
    if (seed is FeedVideo) return seed;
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
}
