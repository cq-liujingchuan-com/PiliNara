import 'package:PiliPlus/models/common/avatar_badge_type.dart';
import 'package:PiliPlus/models/model_rec_video_item.dart';
import 'package:PiliPlus/models_new/video/video_detail/data.dart';
import 'package:PiliPlus/models_new/video/video_detail/episode.dart';
import 'package:PiliPlus/utils/num_utils.dart';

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
    this.coinCount,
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

  /// 当前 UP 主的粉丝数与认证类型（memberCardInfo 回填）。
  /// 认证类型：0=个人认证（黄闪电），1=机构认证（蓝闪电），其它/为空=无闪电。
  int? upFollower;
  int? upOfficialType;

  /// 视频的投币总数（详情接口 stat.coin 回填，本地点投后同步增加）。
  /// 为空表示还没拿到数据；和 [coinNum]（自己已投的币数）是两回事。
  int? coinCount;

  /// 初次拿到接口的投币总数之前，自己已经投出的币先记在这里，
  /// 等接口数据回来再叠加，避免迟到的响应把本地点投的增量覆盖掉。
  int _pendingCoinDelta = 0;

  /// 评论数：评论按钮上显示的就是它，和点开的评论列表同一个来源
  /// （详情接口的 stat.reply）。推荐流卡片不一定带，取详情后回填。
  int? replyCount;

  int duration;

  bool isFollowed;
  bool liked = false;

  /// 是否已加入「稍后再看」：从详情页带进来的首条沿用其状态，
  /// 其余条目从本次竖屏里的操作开始记录，按条目各自保留。
  bool isLater = false;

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

  /// 当前视频所属的 UP 合集（剧集）标题与完整剧集列表。
  /// 只用于在竖屏里展示「合集」入口、点了再弹出列表；
  /// 为空表示这条视频没有可进入的合集，竖屏默认仍然刷推荐流。
  String? seasonTitle;
  List<FeedVideo> seasonEpisodes = const <FeedVideo>[];

  /// 当前视频在所属合集里的下标；不在合集里或还没拿到合集信息时为 -1。
  int get seasonPosition => findSeasonIndex(
    seasonEpisodes,
    bvid: bvid,
    cid: cid,
    aid: aid,
  );

  /// 是否展示「合集」入口：必须确认当前视频确实在这个合集里。
  bool get hasSeason => seasonPosition >= 0;

  String get seasonDisplayTitle {
    final raw = seasonTitle?.trim();
    return raw == null || raw.isEmpty ? '合集' : raw;
  }

  /// 从详情响应里提取合集信息并挂到当前视频上；当前视频不在合集里、或详情
  /// 没带合集时保持原状并返回 false。只记录归属，不会因此自动进入合集播放。
  bool attachSeason(VideoDetailData detail) {
    final episodes = fromUgcSeason(detail);
    if (episodes.isEmpty) return false;
    final index = findSeasonIndex(episodes, bvid: bvid, cid: cid, aid: aid);
    if (index < 0) return false;
    final rawTitle = detail.ugcSeason?.title?.trim();
    seasonTitle = rawTitle == null || rawTitle.isEmpty ? '合集' : rawTitle;
    seasonEpisodes = List<FeedVideo>.unmodifiable(episodes);
    return true;
  }

  /// UP 主认证徽章：仅个人/机构认证显示闪电，其余不显示。
  BadgeType get upBadgeType {
    if (upOfficialType == 0) return BadgeType.person;
    if (upOfficialType == 1) return BadgeType.institution;
    return BadgeType.none;
  }

  /// 粉丝数文案，与横屏视频页同一种格式（不足一万显示原数，过万显示 x.x万）。
  String get followerLabel => '${NumUtils.numFormat(upFollower)}粉丝';

  /// 投币总数展示：不足一万用「个」，达到一万用「万」；数据未到时按 0 个显示。
  String get coinLabel => _formatCoinTotal(coinCount ?? _pendingCoinDelta);

  static String _formatCoinTotal(int count) {
    if (count < 0) count = 0;
    if (count >= 10000) return NumUtils.numFormat(count);
    return '$count个';
  }

  /// 用详情接口返回的投币总数初始化；已经本地投过币的增量会叠加上去。
  void initCoinCount(int count) {
    if (coinCount != null) return;
    coinCount = (count < 0 ? 0 : count) + _pendingCoinDelta;
    _pendingCoinDelta = 0;
  }

  /// 自己成功投币后同步总数：接口总数已知就直接加，否则先记账等初始化时叠加。
  void addCoinCount(int count) {
    if (count <= 0) return;
    if (coinCount != null) {
      coinCount = coinCount! + count;
    } else {
      _pendingCoinDelta += count;
    }
  }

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
    coinCount: detail.stat?.coin.toInt() ?? 0,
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
            coinCount: stat?.coin.toInt() ?? 0,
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
