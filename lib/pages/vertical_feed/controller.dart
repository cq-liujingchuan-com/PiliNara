import 'dart:async';

import 'package:PiliPlus/http/loading_state.dart';
import 'package:PiliPlus/http/member.dart';
import 'package:PiliPlus/http/user.dart';
import 'package:PiliPlus/http/video.dart';
import 'package:PiliPlus/models_new/member_card_info/data.dart';
import 'package:PiliPlus/models/common/video/video_type.dart';
import 'package:PiliPlus/models/video/play/url.dart';
import 'package:PiliPlus/pages/sponsor_block/block_mixin.dart';
import 'package:PiliPlus/pages/vertical_feed/engage.dart';
import 'package:PiliPlus/pages/common/publish/publish_route.dart';
import 'package:PiliPlus/pages/vertical_feed/models/feed_video.dart';
import 'package:PiliPlus/pages/vertical_feed/widgets/season_sheet.dart';
import 'package:PiliPlus/pages/vertical_feed/widgets/settings_sheet.dart';
import 'package:PiliPlus/pages/video/controller.dart';
import 'package:PiliPlus/pages/video/send_danmaku/view.dart';
import 'package:PiliPlus/plugin/pl_player/controller.dart';
import 'package:PiliPlus/plugin/pl_player/models/data_source.dart';
import 'package:PiliPlus/plugin/pl_player/models/play_status.dart';
import 'package:PiliPlus/plugin/pl_player/utils/fullscreen.dart';
import 'package:PiliPlus/utils/accounts.dart';
import 'package:PiliPlus/utils/danmaku_density_trend.dart';
import 'package:PiliPlus/utils/id_utils.dart';
import 'package:PiliPlus/utils/page_utils.dart';
import 'package:PiliPlus/utils/share_utils.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:PiliPlus/utils/video_utils.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart' show Player;

/// 竖屏模式：B 站首页竖屏那样的全屏推荐流控制器。
///
/// 复用全局单例 [PlPlayerController]：进入时接管 `onNeedsPlayerInit`，
/// 退出时还原并交还播放器引用计数，让下面的常规视频页能重新拿回自己的播放。
class VerticalFeedController extends GetxController with BlockMixin {
  final PlPlayerController plPlayerController =
      PlPlayerController.getInstance();

  /// 点赞/投币/收藏复用横屏视频页那一套 mixin 和面板
  final FeedEngageController engage = FeedEngageController();

  late PageController pageController;
  final RxList<FeedVideo> videos = <FeedVideo>[].obs;
  final RxInt currentIndex = RxInt(0);

  /// 每次整体替换上下滑列表（进/出合集）自增，作为 PageView 的 key。
  /// 只换 controller 时 PageView 会复用旧的 ScrollPosition，新 controller 的
  /// initialPage 不生效，页面仍停在旧列表的页码；换 key 强制重建 ScrollPosition。
  int feedGeneration = 0;
  final RxBool loading = RxBool(false);
  final RxBool end = RxBool(false);
  final RxnString listError = RxnString();
  final RxnString itemError = RxnString();

  /// 长按快进手势状态：false＝还在长按倍速，true＝已切成「水平拖动快进」。
  /// _FeedItemPage 是 StatelessWidget，手势回调之间靠这两个字段共享状态；
  /// 同一时刻只有 active 页响应长按，多页共用控制器不会串。
  bool isLongPressSeeking = false;

  /// 切入快进那一刻的手指横向位置（offsetFromOrigin.dx），作为位移零点。
  double longPressSeekBaseDx = 0;

  /// 切入快进那一刻的播放进度（毫秒）：之后每帧都由它加上相对切入点的
  /// 总位移换算结果，绝不在上一次的目标进度上累加。
  int longPressSeekBaseMs = 0;

  /// 当前页正在换源（滑到新视频到播放器就绪之间），给 UI 一个加载态
  final RxBool switching = RxBool(false);

  /// 界面（下方信息栏 + 右侧互动栏）是否可见：单击画面切换
  final RxBool overlayVisible = RxBool(true);

  /// 双指按住时临时关掉 PageView 的翻页手势。
  /// 缩放和上下翻页同处一个手势竞技场，不锁的话两指稍微往一个方向偏，
  /// 翻页会先抢到判定，直接把放大吃掉。
  final RxBool multiTouchLock = RxBool(false);

  /// 双指放大倍率：1.0＝原样，画面缩放不带动进度条和信息栏
  final RxDouble zoomScale = 1.0.obs;
  static const double maxZoom = 3;
  double _zoomBase = 1;

  /// 竖屏设置面板里的画质数据：取到播放地址后回填
  final RxList<FormatItem> formats = <FormatItem>[].obs;
  final Rx<List<int>> availableQa = Rx<List<int>>(<int>[]);
  final RxnInt currentQa = RxnInt();

  /// 从视频页直接进竖屏时，首条视频沿用播放器里正在播的源，不经过
  /// [_startPlay]；画质数据由视频页在进入时快照进来，否则设置面板会一直
  /// 停在「画质信息尚未就绪」。这里只做类型校验，便于单测。
  static ({List<FormatItem> formats, List<int> availableQa, int? currentQa})?
  qualitySeedFromArgs(Map<dynamic, dynamic>? args) {
    if (args == null) return null;
    final rawFormats = args['initialFormats'];
    final rawAvailable = args['initialAvailableQa'];
    final rawCurrent = args['initialQa'];
    final formats = rawFormats is Iterable
        ? rawFormats.whereType<FormatItem>().toList(growable: false)
        : const <FormatItem>[];
    final available = rawAvailable is Iterable
        ? rawAvailable.whereType<int>().toList(growable: false)
        : const <int>[];
    final current = rawCurrent is int ? rawCurrent : null;
    if (formats.isEmpty && available.isEmpty && current == null) return null;
    return (formats: formats, availableQa: available, currentQa: current);
  }

  void _applyQualitySeed(Map<dynamic, dynamic>? args) {
    final seed = qualitySeedFromArgs(args);
    if (seed == null) return;
    if (seed.formats.isNotEmpty) formats.assignAll(seed.formats);
    if (seed.availableQa.isNotEmpty) {
      availableQa.value = List<int>.of(seed.availableQa);
    }
    final qa = seed.currentQa;
    if (qa != null) currentQa.value = qa;
  }

  /// 本次竖屏流里手动选的画质：换条视频也沿用
  int? manualQa;

  /// 当前视频的高能进度条数据：与常规视频页同一套弹幕密度算法
  final RxList<double> dmTrend = <double>[].obs;
  int _dmTrendToken = 0;

  /// 推荐流分页游标（fresh_idx）
  int _page = 0;

  /// 连续几页没拿到新卡片：攒够才判定到底，避免一页重复就卡死
  int _emptyStreak = 0;

  /// 当前页之后至少还要留着几条，才够一直往下滑
  static const int prefetchAhead = 3;

  /// 切页会打断上一次的取流，用令牌丢弃过期结果
  int _playToken = 0;

  /// 推荐列表刷新令牌：换一批后，在途的 loadMore / 预取结果一律作废，
  /// 避免旧分页把内容追加进新列表，或旧的 loading 状态卡住刷新
  int _listToken = 0;

  /// 下一条视频的取流结果缓存：滑过去就不用再等「详情 + 取流」两次往返
  final Map<String, ({int cid, PlayUrlModel data, DateTime at})> _urlCache = {};
  final Set<String> _prefetchingUrl = <String>{};
  static const Duration _urlCacheTtl = Duration(minutes: 3);

  /// 正在补 UP 主信息/详情元数据的视频，避免同一页并发重复请求
  final Set<String> _upInfoLoading = <String>{};

  bool _closed = false;

  /// 起播看门狗：TLS 握手或首包卡住时 mpv 会一直转圈，
  /// 用户体感就是「点一下暂停再播才动」；超时这里自动重拉一次流
  Timer? _stallTimer;
  int _stallIndex = -1;
  int _stallRetries = 0;
  static const Duration _stallTimeout = Duration(seconds: 8);
  int? _cacheQa;
  Future<void> Function()? _prevOnNeedsPlayerInit;

  /// 从常规视频页「竖屏」按钮进来：播放器里正在播的就是首条视频，
  /// 不重新取流、不换源，退出时也不接管/释放它。
  bool _fromPlayer = false;

  /// 进入竖屏时播放器里那条视频在推荐列表中的位置（默认在第 0 页）。
  int _initialIndex = 0;

  /// 非空表示当前处于 UP 合集（剧集）模式：上下滑只走合集剧集，
  /// 不再加载推荐流，也不会被「换一批推荐」打断。
  /// 默认推荐流下为 null；只有用户点「合集」并选了某一集才设置。
  final RxnString _seasonTitle = RxnString();
  bool get isSeasonMode => _seasonTitle.value != null;
  String? get seasonTitle => _seasonTitle.value;

  /// 合集模式下正在播放的完整剧集列表；推荐流下为空。
  List<FeedVideo> _seasonEpisodes = const <FeedVideo>[];

  /// 进入合集前保存的推荐流列表、当前位置与首条位置，退出合集时原样恢复。
  List<FeedVideo>? _savedRecommendVideos;
  int _savedRecommendIndex = 0;
  int _savedRecommendInitialIndex = 0;

  /// 赞助跳过请求代次：换视频后旧请求的结果一律丢弃
  int _blockToken = 0;

  /// 进来后是否滑到过别的视频；滑过就得把播放器换回视频页自己那条
  bool _switchedAway = false;

  /// 从视频页进来且第一次滑到别的视频时通知下层：退出时别恢复旧源。
  VoidCallback? _onSwitchedAway;

  /// 从视频页进来时由下层登记：竖屏每起播成功一条就汇报给视频页，
  /// 退出时若播放器里仍是这条，视频页就能原地接管活源而不重建页面。
  void Function(VerticalExitTarget)? _onPlaybackStarted;
  bool Function()? _tryAdoptLiveSource;

  /// 竖屏点「画中画」：退场交还下层视频页后，由下层走既有的应用内小窗流程。
  Future<void> Function()? _requestInAppPipAfterExit;
  bool _pipRequested = false;

  /// 播完自动切下一个：completed 只开一次门，回到非 completed（自动下一条/
  /// 重播/手动续播）再重新上膛，防止旧视频残留的 completed 误触发
  bool _autoNextArmed = false;
  bool _autoNextHookInstalled = false;
  Timer? _autoNextDebounce;

  FeedVideo? get currentVideo {
    final index = currentIndex.value;
    return index >= 0 && index < videos.length ? videos[index] : null;
  }

  /// 当前页之后还能滑几条
  int get aheadCount => videos.length - currentIndex.value - 1;

  // ---------------------------------------------------------------------------
  // 赞助跳过（SponsorBlock）：直接复用横屏视频页的 BlockMixin 与同一份配置，
  // 查询、自动跳过、跳过提示、片段进度条全部与横屏同一套逻辑。
  // ---------------------------------------------------------------------------

  @override
  BlockConfigMixin get blockConfig => plPlayerController;

  @override
  Player? get player => plPlayerController.videoPlayerController;

  /// 竖屏里只要有片段数据就应该挂上位置监听（暂停时也要挂，恢复播放后才能跳）。
  /// BlockMixin 同时用它在自动跳过成功后展示「已跳过 xx 片段」提示。
  @override
  bool get autoPlay => !_closed;

  @override
  int? get timeLength => plPlayerController.durationInMilliseconds > 0
      ? plPlayerController.durationInMilliseconds
      : (currentVideo?.duration ?? 0) * 1000;

  @override
  bool get preInitPlayer => plPlayerController.preInitPlayer;

  @override
  int get currPosInMilliseconds => plPlayerController.positionInMilliseconds;

  @override
  bool get isFullScreen => true;

  @override
  bool get isUgc => true;

  @override
  bool get canAutoSkip =>
      !_closed && !switching.value && !plPlayerController.processing;

  @override
  Future<void> seekTo(Duration duration, {bool userInitiated = true}) =>
      plPlayerController.seekTo(duration, userInitiated: userInitiated);

  /// 为当前这一条视频拉取赞助片段。换源/强制重载都会换一个令牌，
  /// 旧视频迟到的响应交给 [querySponsorBlock] 的 isCurrent 守卫丢弃。
  Future<void> _loadSponsorBlock(FeedVideo video, int cid) async {
    final token = ++_blockToken;
    resetBlock();
    if (!plPlayerController.enableSponsorBlock) return;
    final bvid = video.bvid;
    if (cid <= 0 || bvid == null || bvid.isEmpty) return;
    await querySponsorBlock(
      bvid: bvid,
      cid: cid,
      isCurrent: () => !_closed && token == _blockToken,
    );
  }

  @override
  void onInit() {
    super.onInit();
    _seedFromArgs();
    pageController = PageController(initialPage: currentIndex.value);
    // 投币/收藏/点赞后让当前页跟着刷新（右侧栏文字要变）
    engage.onChanged = () {
      if (!_closed) videos.refresh();
    };
    // 从视频页直接进来时首条不经过 play()，这里先把互动控制器绑到当前这条：
    // 否则 engage.video 一直是 null，点赞静默失败、投币/收藏提示「视频信息尚未就绪」。
    engage.bind(currentVideo);
    // 竖屏流固定竖屏 + 沉浸式
    portraitUpMode();
    hideSystemBar();
    _prevOnNeedsPlayerInit = plPlayerController.onNeedsPlayerInit;
    // 两种入口都接管 onNeedsPlayerInit：竖屏流期间后台自动只听恢复等
    // 重初始化请求应该重拉「当前正在看的这条」，而不是底下视频页那条
    plPlayerController.onNeedsPlayerInit = _onPlayerNeedsInit;
    // 播完自动切下一条：从播放器进来时首条不经过 _startPlay，
    // 这里也要挂上监听，否则第一条播完不会自动翻页
    _installAutoNextHook();
    if (_fromPlayer) {
      // 播放器里已经是这条视频：只接管画面，进度一个字节都不动。
      // 视频页被覆盖时会自己暂停（didPushNext），这里按进入前的状态续上。
      final args = Get.arguments;
      final resume = args is Map && args['resume'] == true;
      if (resume) {
        Future<void>.delayed(const Duration(milliseconds: 80), () {
          // 80ms 内用户已经滑走/退出的话就别再拉起旧源了
          if (!_closed &&
              currentIndex.value == _initialIndex &&
              !_switchedAway &&
              !plPlayerController.playerStatus.isPlaying) {
            unawaited(plPlayerController.play());
          }
        });
      }
      // 首条已经在播放器里：立即按这条视频拉取赞助片段
      final current = currentVideo;
      final cid = current?.cid;
      if (current != null) unawaited(_loadUpInfo(current));
      if (current != null && cid != null && cid > 0) {
        unawaited(_loadSponsorBlock(current, cid));
      }
      // 首条沿用播放器里的源，后面的推荐仍按喜好流继续加载
      if (!isSeasonMode) unawaited(loadMore());
      return;
    }
    unawaited(loadMore(initial: true));
  }

  @override
  void onClose() {
    // 预览窗是竖屏流的临时浮层，路由关闭时无论手势是否正常结束都要收掉。
    plPlayerController.hidePreview();
    _closed = true;
    _playToken++;
    _blockToken++;
    _dmTrendToken++;
    _cancelStallWatchdog();
    _autoNextDebounce?.cancel();
    _autoNextDebounce = null;
    plPlayerController.removeStatusLister(_onPlayerStatus);
    final requestPipAfterExit = _pipRequested;
    _pipRequested = false;
    // 恢复下层页面挂的回调（两种入口都改过它，必须都还原）
    plPlayerController.onNeedsPlayerInit = _prevOnNeedsPlayerInit;
    if (_fromPlayer) {
      // 播放器本来属于常规视频页：正常退出时什么都不动，
      // 不暂停、不 dispose，进度和播放状态原样留在播放器里。
      var canReuseUnderlyingPage = !_switchedAway;
      if (_switchedAway) {
        // 下滑看过别的视频：优先让下层原视频页原地接管播放器里这条活源。
        // 接管成功时画面、声音、进度都留在同一个播放器里，不 pause、
        // 不新建详情页，因此退出过程不会出现「旧页切到新页」的换页动画。
        final adopted = _tryAdoptLiveSource?.call() ?? false;
        canReuseUnderlyingPage = adopted;
        if (!adopted) {
          // 兜底：下层不是可原地换数据的普通详情页（如番剧、连播或本地源），
          // 仍记下当前视频与进度，等路由完全退场后重建详情页续播。
          final current = currentVideo;
          final cid = current?.cid ?? plPlayerController.cid;
          final bvid = current?.bvid;
          final aid = current?.aid;
          final progress = plPlayerController.positionInMilliseconds;
          unawaited(plPlayerController.pause());
          if (cid != null && cid > 0 && (bvid != null || aid != null)) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              PageUtils.toVideoPage(
                aid: aid,
                bvid: bvid,
                cid: cid,
                cover: current?.cover,
                title: current?.title,
                progress: progress > 0 ? progress : null,
                isVertical: current?.isVertical ?? false,
                off: true,
              );
            });
          } else {
            // 极端情况拿不到当前条目标识：退回原有行为，至少不把播放器晾着。
            final prev = _prevOnNeedsPlayerInit;
            if (prev != null) unawaited(prev());
          }
        }
      }
      final requestPip = _requestInAppPipAfterExit;
      if (requestPipAfterExit && canReuseUnderlyingPage && requestPip != null) {
        // 等本路由彻底退场、下层页面收到 didPopNext 后再请求小窗。
        WidgetsBinding.instance.addPostFrameCallback((_) {
          unawaited(requestPip());
        });
      }
      _restoreSystemUi();
      // 构造时 getInstance() 加过一次引用，这里必须还回去：
      // 以前 fromPlayer 分支直接 return，引用计数只增不减，退出视频页时
      // 播放器永远等不到归零，mpv 实例和音频会话就一直泄漏着
      PlPlayerController.updatePlayCount();
      engage.onClose();
      pageController.dispose();
      super.onClose();
      return;
    }
    unawaited(plPlayerController.pause());
    final prev = _prevOnNeedsPlayerInit;
    if (prev != null) {
      // 让下层（可能存在的）常规视频页把播放恢复到自己的视频
      unawaited(prev());
    }
    PlPlayerController.updatePlayCount();
    _restoreSystemUi();
    engage.onClose();
    pageController.dispose();
    super.onClose();
  }

  void _restoreSystemUi() {
    showSystemBar();
    if (Pref.horizontalScreen) {
      fullMode();
    } else {
      portraitUpMode();
    }
  }

  void _seedFromArgs() {
    final args = Get.arguments;
    final seed = FeedVideo.fromArgs(args);
    if (seed == null) return;
    if (args is Map) _applyQualitySeed(args);
    _fromPlayer = args is Map && args['fromPlayer'] == true;
    // 横屏详情页已经知道首条是否在稍后再看里：带进来，避免重复添加
    if (args is Map && args['initialLater'] == true) seed.isLater = true;
    final onSwitchedAway = args is Map ? args['onSwitchedAway'] : null;
    if (onSwitchedAway is VoidCallback) {
      _onSwitchedAway = onSwitchedAway;
    }
    final onPlaybackStarted = args is Map ? args['onPlaybackStarted'] : null;
    if (onPlaybackStarted is void Function(VerticalExitTarget)) {
      _onPlaybackStarted = onPlaybackStarted;
    }
    final adoptOnExit = args is Map ? args['adoptLiveSourceOnExit'] : null;
    if (adoptOnExit is bool Function()) {
      _tryAdoptLiveSource = adoptOnExit;
    }
    final requestPip = args is Map ? args['requestInAppPipAfterExit'] : null;
    if (requestPip is Future<void> Function()) {
      _requestInAppPipAfterExit = requestPip;
    }
    // 默认永远先进推荐流：当前视频就算属于某个合集，也只是把合集信息挂在
    // seed 上展示入口，等用户点了「合集」并选了某一集才进入合集播放列表。
    if (args is Map) {
      final episodes = args['seasonEpisodes'];
      if (episodes is List<FeedVideo> && episodes.isNotEmpty) {
        final index = FeedVideo.findSeasonIndex(
          episodes,
          bvid: seed.bvid,
          cid: seed.cid,
          aid: seed.aid,
        );
        if (index >= 0) {
          final rawTitle = args['seasonTitle'];
          final title = rawTitle is String ? rawTitle.trim() : '';
          seed.seasonTitle = title.isEmpty ? '合集' : title;
          seed.seasonEpisodes = List<FeedVideo>.unmodifiable(episodes);
        }
      }
    }
    videos.add(seed);
  }

  Future<void> _onPlayerNeedsInit() async {
    final index = currentIndex.value;
    if (_closed || index >= videos.length) return;
    if (_fromPlayer && !_switchedAway && index == _initialIndex) {
      // 首条仍是常规视频页自己的视频：播放器要重初始化时得交还给视频页，
      // 竖屏流直接 play(0) 会命中「不重新取流」的提前返回，导致恢复流程卡住
      await _prevOnNeedsPlayerInit?.call();
      return;
    }
    await play(index);
  }

  Future<void> loadMore({bool initial = false}) async {
    // 合集模式是封闭列表：上下滑只走剧集，绝不追加推荐视频
    if (_seasonTitle.value != null) return;
    if (_closed) return;
    if (loading.value) return;
    if (end.value) return;
    final token = _listToken;
    loading.value = true;
    var attempts = 0;
    String? lastError;
    try {
      // 竖屏要「一直往下都能滑」：只要当前页之后不足 [prefetchAhead] 条就继续翻，
      // 一次最多连翻 5 页；番剧/直播/拉黑/重复都会被过滤掉，所以不能只请求一页。
      while (!_closed &&
          token == _listToken &&
          !end.value &&
          attempts < 5 &&
          aheadCount < prefetchAhead) {
        attempts++;
        final res = await VideoHttp.rcmdVideoList(ps: 10, freshIdx: _page);
        if (_closed || token != _listToken) return;
        _page++;
        switch (res) {
          case Success(:final response):
            final seen = <String>{
              for (final item in videos)
                if (item.bvid != null) item.bvid!,
            };
            var added = 0;
            for (final item in response) {
              final bvid = item.bvid;
              // 只保留普通投稿；番剧/直播/专栏等卡片竖屏流不播
              if (bvid == null || seen.contains(bvid)) continue;
              final goto = item.goto;
              if (goto != null && goto != 'av') continue;
              seen.add(bvid);
              videos.add(FeedVideo.fromRcmd(item));
              added++;
            }
            listError.value = null;
            lastError = null;
            if (added == 0) {
              // 整页都是重复卡片或被过滤光：推荐流偶尔会回同一批，
              // 连续几页都没新内容才判定真的到底，别一页就把列表钉死。
              if (++_emptyStreak >= 3) end.value = true;
            } else {
              _emptyStreak = 0;
            }
          case Error(:final errMsg):
            lastError = errMsg ?? '推荐流加载失败';
          default:
            lastError ??= '推荐流加载失败';
        }
        if (lastError != null) break;
      }
    } finally {
      // 只有最后一次加载负责清 loading：换一批后旧请求的 finally 不能把
      // 新请求的 loading 状态提前清掉
      if (token == _listToken) loading.value = false;
    }
    if (_closed || token != _listToken) return;
    if (lastError != null) {
      if (videos.isEmpty) {
        listError.value = lastError;
      } else {
        SmartDialog.showToast(lastError);
      }
    }
    if (initial && videos.isNotEmpty) {
      await play(currentIndex.value);
    }
  }

  /// 当前页之后不足 [prefetchAhead] 条就续拉，翻页/换源/重试后都调一次
  void _maybePrefetch() {
    if (_closed || _seasonTitle.value != null || end.value || loading.value) {
      return;
    }
    if (aheadCount >= prefetchAhead) return;
    unawaited(loadMore());
  }

  /// 播放指定页：补齐 cid -> 取播放地址 -> 交给播放器单例。
  /// [force] 为 true 时即使当前是「从视频页带进来的首条」也重新取流，
  /// 用于换画质、卡顿重试等需要真正重拉源的场景。
  Future<void> play(int index, {bool force = false}) async {
    if (_closed || index < 0 || index >= videos.length) return;
    final video = videos[index];
    // 互动状态跟着当前这条走：投币/收藏面板弹的就是这一条
    engage.bind(video);
    // 头像、粉丝数、认证闪电、投币总数：缺哪样补哪样，不阻塞起播
    unawaited(_loadUpInfo(video));
    final keepFromPlayer =
        _fromPlayer && !_switchedAway && index == _initialIndex;
    if (keepFromPlayer && !force) {
      // 首条就是常规视频页正在播的那条，播放器不用重新初始化
      return;
    }
    if (_fromPlayer && !keepFromPlayer && !_switchedAway) {
      _switchedAway = true;
      _onSwitchedAway?.call();
    }
    final bvid = video.bvid;
    if (bvid == null) return;
    // 离开上一条（或强制重取源）前先撤掉旧的赞助片段与位置监听，
    // 免得上一条的片段在加载新视频期间把进度跳走。
    _blockToken++;
    resetBlock();
    final token = ++_playToken;
    itemError.value = null;
    switching.value = true;
    _cancelStallWatchdog();
    if (_stallIndex != index) {
      _stallIndex = index;
      _stallRetries = 0;
    }
    // 手动换过画质就别用旧地址了
    if (_cacheQa != manualQa) {
      _cacheQa = manualQa;
      _urlCache.clear();
    }
    try {
      var cid = video.cid;
      // 预取命中：地址已经在手，省掉详情与取流两次往返，滑过去就能起播
      final cached = _takeCachedUrl(bvid);
      if (cached != null) {
        video.cid = cached.cid;
        await _startPlay(cached.data, video, cached.cid, token);
        if (token == _playToken && !_closed) {
          _maybePrefetch();
          unawaited(_prefetchNextUrl());
        }
        return;
      }
      // 推荐流卡片带的 cid 不一定是真实分P（可能是 0 或只剩预览值），
      // 只认 > 0 的，否则一定要拿详情确认，不然取流必然失败。
      if (cid == null || cid <= 0) {
        final intro = await VideoHttp.videoIntro(bvid: bvid);
        if (token != _playToken || _closed) return;
        switch (intro) {
          case Success(:final response):
            final pages = response.pages;
            cid =
                response.cid ??
                (pages != null && pages.isNotEmpty ? pages.first.cid : null);
            video.cid = cid;
            video.upAvatar = response.owner?.face ?? video.upAvatar;
            video.upMid ??= response.owner?.mid;
            video.aid ??= response.aid;
            final coin = response.stat?.coin;
            if (coin != null) video.initCoinCount(coin.toInt());
            // 投币上限要看自制/转载，详情里带了就用上
            video.copyright = response.copyright ?? video.copyright;
            // 评论数只有详情接口给（评论区头部用的同一个 stat.reply）
            if (response.stat?.reply != null) {
              video.replyCount = response.stat?.reply;
            }
            // 详情里才知道这条在不在某个 UP 合集里：只挂上归属供展示入口
            video.attachSeason(response);
            videos.refresh();
            // 详情里可能才拿到 upMid，补一次 UP 主粉丝/认证
            unawaited(_loadUpInfo(video));
            if (video.duration <= 0) {
              video.duration = response.duration ?? 0;
            }
          case Error(:final errMsg):
            itemError.value = errMsg ?? '视频信息获取失败';
            return;
          default:
            return;
        }
      }
      if (cid == null || cid <= 0) {
        itemError.value = '视频信息不完整，无法播放';
        return;
      }
      final res = await VideoHttp.videoUrl(
        bvid: bvid,
        cid: cid,
        qn: manualQa ?? Pref.defaultVideoQa,
        tryLook: !Accounts.main.isLogin,
        videoType: VideoType.ugc,
      );
      if (token != _playToken || _closed) return;
      switch (res) {
        case Success(:final response):
          await _startPlay(response, video, cid, token);
        case Error(:final errMsg):
          itemError.value = errMsg ?? '播放地址获取失败';
        default:
          break;
      }
      if (token == _playToken && !_closed) _maybePrefetch();
      if (token == _playToken && !_closed) unawaited(_prefetchNextUrl());
    } catch (e) {
      if (token == _playToken && !_closed) {
        itemError.value = e.toString();
      }
    } finally {
      if (token == _playToken) switching.value = false;
    }
  }

  Future<void> _startPlay(
    PlayUrlModel data,
    FeedVideo video,
    int cid,
    int token,
  ) async {
    final dash = data.dash;
    final videoList = dash?.video;
    if (videoList == null || videoList.isEmpty) {
      itemError.value = '视频资源不存在';
      return;
    }
    final preferQuality =
        manualQa ?? plPlayerController.cacheVideoQa ?? Pref.defaultVideoQa;
    final supportFormats = data.supportFormats;
    VideoItem target;
    if (supportFormats != null && supportFormats.isNotEmpty) {
      target = VideoUtils.findTargetVideo(
        videoList,
        preferQuality,
        data.acceptQuality,
        supportFormats,
        Pref.preferCodecs,
      ).$4;
    } else {
      // 缺少 supportFormats 时按画质降级兜底
      target = videoList.first;
      for (final item in videoList) {
        if (item.id <= preferQuality) {
          target = item;
          break;
        }
      }
    }
    final audioList = dash!.audio;
    String? audioUrl;
    List<String>? audioUrls;
    if (audioList != null && audioList.isNotEmpty) {
      final audio = VideoUtils.findTargetAudio(
        audioList,
        plPlayerController.cacheAudioQa,
      );
      audioUrls = List<String>.of(audio.playUrls);
      audioUrl = VideoUtils.getCdnUrl(audioUrls, isAudio: true);
    }
    if (token != _playToken || _closed) return;
    video.isVertical = (target.height ?? 0) > (target.width ?? 0);
    // 设置面板要用：可选画质、当前画质，取到播放地址才算数
    formats.value = List<FormatItem>.of(data.supportFormats ?? const []);
    availableQa.value =
        data.dash?.video?.availableVideoQualities.toList() ?? const <int>[];
    currentQa.value = target.id;
    if (data.timeLength != null && data.timeLength! > 0) {
      video.duration = (data.timeLength! / 1000).round();
    }
    await plPlayerController.setDataSource(
      NetworkSource(
        videoSource: VideoUtils.getCdnUrl(target.playUrls),
        audioSource: audioUrl,
        videoCandidates: VideoUtils.getCdnCandidates(target.playUrls),
        audioCandidates: VideoUtils.getCdnCandidates(
          audioUrls ?? const [],
          isAudio: true,
        ),
      ),
      autoplay: true,
      duration: data.timeLength == null
          ? null
          : Duration(milliseconds: data.timeLength!),
      isVertical: true,
      aid: video.aid,
      bvid: video.bvid,
      cid: cid,
      videoType: VideoType.ugc,
      width: target.width,
      height: target.height,
    );
    // setDataSource 是异步的：等它期间用户可能已经滑走/换源，
    // 这里再核对一次，避免旧视频的弹幕趋势覆盖新视频
    if (token != _playToken || _closed) return;
    // 播放器此刻装的确实是这一条：登记给下层视频页，退出时原地接管活源
    final playedBvid = video.bvid;
    if (playedBvid != null && playedBvid.isNotEmpty) {
      _onPlaybackStarted?.call(
        VerticalExitTarget(
          bvid: playedBvid,
          cid: cid,
          aid: video.aid,
          cover: video.cover,
          preferredQa: target.id,
        ),
      );
    }
    _installAutoNextHook();
    unawaited(_loadDmTrend(video, data.timeLength ?? 0));
    unawaited(_loadSponsorBlock(video, cid));
    _armStallWatchdog(token);
  }

  /// 播完自动切下一个：监听播放器状态，completed 后停 300ms（留个完成瞬间）
  /// 再平滑翻到下一页；下一页走既有 onPageChanged -> play 流程，无需新起播逻辑
  void _installAutoNextHook() {
    if (_autoNextHookInstalled) return;
    _autoNextHookInstalled = true;
    plPlayerController.addStatusLister(_onPlayerStatus);
  }

  void _onPlayerStatus(PlayerStatus status) {
    if (_closed) return;
    if (status == PlayerStatus.completed) {
      if (_autoNextArmed) return;
      _autoNextArmed = true;
      // 记住是哪一条播完的：300ms 内用户可能已经手动滑到别处，
      // 到点必须核对，否则会按新页再 +1 把下一条直接跳过
      final completedIndex = currentIndex.value;
      _autoNextDebounce?.cancel();
      _autoNextDebounce = Timer(const Duration(milliseconds: 300), () {
        _autoNextDebounce = null;
        if (_closed || currentIndex.value != completedIndex) return;
        unawaited(_advanceAfterCompleted(completedIndex));
      });
      return;
    }
    // 回到非 completed：重新上膛，让下一条播完还能继续触发
    _autoNextArmed = false;
    // 用户已续播/重播（playing 回来）：取消还没执行的自动翻页。
    // 只认 playing：mpv 播完时会先发 paused 再发 completed，不能误取消
    if (status == PlayerStatus.playing) {
      _autoNextDebounce?.cancel();
      _autoNextDebounce = null;
    }
  }

  /// 自动切到下一条：已是最后一条时先续拉一批，拉到了再翻
  Future<void> _advanceAfterCompleted(int completedIndex) async {
    var next = completedIndex + 1;
    if (next >= videos.length) {
      // 合集最后一集播完就停在这里，不再续拉推荐
      if (_seasonTitle.value != null) return;
      await loadMore();
      if (_closed || currentIndex.value != completedIndex) return;
      next = completedIndex + 1;
      if (next >= videos.length) return;
    }
    if (!pageController.hasClients) return;
    await pageController.animateToPage(
      next,
      duration: const Duration(milliseconds: 260),
      curve: Curves.easeOut,
    );
  }

  /// 补齐详情元数据（头像、评论数、投币总数、自制/转载）：
  /// 推荐流卡片不一定带这些字段；失败就保住已有数据/首字母兜底。
  Future<void> _loadIntroMeta(FeedVideo video) async {
    final bvid = video.bvid;
    if (_closed || bvid == null || bvid.isEmpty) return;
    try {
      final res = await VideoHttp.videoIntro(bvid: bvid);
      if (_closed) return;
      if (res case Success(:final response)) {
        final reply = response.stat?.reply;
        final face = response.owner?.face;
        final coin = response.stat?.coin;
        video.copyright = response.copyright ?? video.copyright;
        video.upMid ??= response.owner?.mid;
        video.aid ??= response.aid;
        var changed = false;
        if (reply != null) {
          video.replyCount = reply;
          changed = true;
        }
        if (face != null && face.isNotEmpty) {
          video.upAvatar = face;
          changed = true;
        }
        if (coin != null) {
          video.initCoinCount(coin.toInt());
          changed = true;
        }
        // 推荐流卡片不带合集信息：详情回来后记下归属，「合集」入口据此展示
        if (video.attachSeason(response)) changed = true;
        if (changed) videos.refresh();
      }
    } catch (_) {}
  }

  /// 补当前 UP 主的粉丝数与认证类型：和横屏视频页同一个 memberCardInfo 来源。
  Future<void> _loadMemberInfo(FeedVideo video, int mid) async {
    try {
      final res = await MemberHttp.memberCardInfo(mid: mid);
      if (_closed || res is! Success<MemberCardInfoData>) return;
      final data = res.response;
      video
        ..upFollower = data.follower ?? 0
        ..upOfficialType = data.card?.official?.type ?? -1;
      videos.refresh();
    } catch (_) {}
  }

  /// 补齐当前这条的 UP 主资料与详情元数据：粉丝/闪电不阻塞播放，先到先显示。
  Future<void> _loadUpInfo(FeedVideo video) async {
    final bvid = video.bvid;
    if (_closed || bvid == null || bvid.isEmpty) return;
    final needIntro = video.upAvatar == null || video.coinCount == null;
    final needMember = video.upFollower == null;
    if (!needIntro && !needMember) return;
    if (!_upInfoLoading.add(bvid)) return;
    try {
      if (needIntro) await _loadIntroMeta(video);
      if (_closed) return;
      final mid = video.upMid;
      if (mid != null && mid > 0 && video.upFollower == null) {
        await _loadMemberInfo(video, mid);
      }
    } finally {
      _upInfoLoading.remove(bvid);
    }
  }

  /// 高能进度条：和视频页完全同一套数据来源（官方 bvc 优先，再退回弹幕密度）
  Future<void> _loadDmTrend(FeedVideo video, int durationMs) async {
    final token = ++_dmTrendToken;
    // 别用 clear()：上游若是定长列表，clear() 会直接抛异常；换一个新列表最稳
    dmTrend.value = <double>[];
    final cid = video.cid;
    if (_closed || cid == null || cid <= 0) return;
    final source = plPlayerController.dmChartSource;
    if (!source.isEnabled) return;
    final ms = durationMs > 0 ? durationMs : video.duration * 1000;
    try {
      if (source.enableOfficial) {
        final official = await DanmakuDensityTrend.buildOfficial(
          aid: video.aid,
          bvid: video.bvid,
          cid: cid,
        );
        if (token != _dmTrendToken || _closed) return;
        if (official != null && official.isNotEmpty) {
          dmTrend.value = official;
          return;
        }
      }
      if (!source.enableLocalDensity || ms <= 0) return;
      final trend = await DanmakuDensityTrend.build(
        cid: cid,
        durationMs: ms,
        shouldCancel: () => token != _dmTrendToken || _closed,
      );
      if (token != _dmTrendToken || _closed) return;
      if (trend == null || trend.isEmpty) return;
      dmTrend.value = trend;
    } catch (_) {}
  }

  /// 当前页取流失败时手动重试
  void retry() {
    itemError.value = null;
    unawaited(play(currentIndex.value, force: true));
  }

  /// 取走预取的播放地址（一次性：用过就丢，换过画质也不会吃旧地址）
  ({int cid, PlayUrlModel data})? _takeCachedUrl(String bvid) {
    final cached = _urlCache.remove(bvid);
    if (cached == null) return null;
    if (DateTime.now().difference(cached.at) > _urlCacheTtl) return null;
    return (cid: cached.cid, data: cached.data);
  }

  /// 预取下一条的播放地址：顺带补齐头像/评论数/时长。
  /// 滑到它时直接起播，不用再等「详情 + 取流」两次往返。
  Future<void> _prefetchNextUrl() async {
    final next = currentIndex.value + 1;
    if (_closed || next >= videos.length) return;
    final video = videos[next];
    final bvid = video.bvid;
    if (bvid == null || bvid.isEmpty) return;
    if (_urlCache.containsKey(bvid) || !_prefetchingUrl.add(bvid)) return;
    // 记下发起预取时的画质与列表代次：请求期间用户切了画质或换了一批，
    // 这份地址已经过期，不能再塞进缓存
    final qa = manualQa;
    final listToken = _listToken;
    try {
      var cid = video.cid;
      if (cid == null || cid <= 0) {
        final intro = await VideoHttp.videoIntro(bvid: bvid);
        if (_closed) return;
        if (intro case Success(:final response)) {
          final pages = response.pages;
          cid =
              response.cid ??
              (pages != null && pages.isNotEmpty ? pages.first.cid : null);
          video.cid = cid;
          video.upAvatar = response.owner?.face ?? video.upAvatar;
          video.upMid ??= response.owner?.mid;
          video.aid ??= response.aid;
          final coin = response.stat?.coin;
          if (coin != null) video.initCoinCount(coin.toInt());
          if (response.stat?.reply != null) {
            video.replyCount = response.stat?.reply;
          }
          video.attachSeason(response);
          if (video.duration <= 0) {
            video.duration = response.duration ?? 0;
          }
        }
      }
      if (cid == null || cid <= 0) return;
      final res = await VideoHttp.videoUrl(
        bvid: bvid,
        cid: cid,
        qn: qa ?? Pref.defaultVideoQa,
        tryLook: !Accounts.main.isLogin,
        videoType: VideoType.ugc,
      );
      if (_closed ||
          qa != manualQa ||
          listToken != _listToken ||
          _urlCache.length > 8) {
        return;
      }
      if (res case Success(:final response)) {
        _urlCache[bvid] = (cid: cid, data: response, at: DateTime.now());
      }
    } catch (_) {
      // 预取失败无所谓：真滑过去时还会按正常流程取一次
    } finally {
      _prefetchingUrl.remove(bvid);
    }
  }

  /// 起播看门狗：8 秒还没出画面（仍在缓冲、进度停在 0）就自动重拉一次流，
  /// 免得用户只能靠「点暂停再播」把卡住的连接踹开
  void _armStallWatchdog(int token) {
    _cancelStallWatchdog();
    _stallTimer = Timer(_stallTimeout, () {
      _stallTimer = null;
      if (_closed || token != _playToken) return;
      final player = plPlayerController;
      // 已经在播、或者用户自己按了暂停，都不插手
      if (player.playerStatus.isPlaying || player.position.value > 0) return;
      if (!player.isBuffering.value && !switching.value) return;
      if (_stallRetries >= 2) return;
      _stallRetries++;
      SmartDialog.showToast('加载超时，正在重新拉流');
      // 首条是从视频页带进来的情况也要能重拉，否则看门狗只会空转
      unawaited(play(currentIndex.value, force: true));
    });
  }

  void _cancelStallWatchdog() {
    _stallTimer?.cancel();
    _stallTimer = null;
  }

  /// 播放器里现在是不是这一页的视频：不是就先显示封面、
  /// 别让上一条的画面留在新的一页上冒充
  bool isPlayerOnVideo(int index) {
    if (index < 0 || index >= videos.length) return false;
    final video = videos[index];
    final bvid = video.bvid;
    final cid = video.cid;
    if (bvid == null || cid == null || cid <= 0) {
      // 首条来自视频页且还没拿到 cid：默认播放器里就是它
      return _fromPlayer && !_switchedAway && index == _initialIndex;
    }
    if (_fromPlayer && !_switchedAway && index == _initialIndex) {
      // 不能无条件返回 true：从详情页里又跳去别的视频再返回时，
      // 播放器可能已经停在别的源上，要按真实源判断
      return plPlayerController.isCurrentVideoSource(bvid: bvid, cid: cid);
    }
    return plPlayerController.isCurrentVideoSource(bvid: bvid, cid: cid);
  }

  void onPageChanged(int index) {
    if (index == currentIndex.value) return;
    currentIndex.value = index;
    itemError.value = null;
    dmTrend.value = <double>[];
    // 翻到新视频一律回到原大，别让上一条的放大倍率跟过来
    resetZoom();
    unawaited(play(index));
    // 后面不足 prefetchAhead 条就续拉，保持「一直能往下滑」
    _maybePrefetch();
  }

  /// 当前 PageView 停在第几页（拖动中取整）；拿不到就退回 currentIndex
  int get pageOfPageView {
    if (!pageController.hasClients) return currentIndex.value;
    final page = pageController.page;
    return page == null ? currentIndex.value : page.round();
  }

  /// 兜底翻页：竖向手势没被 PageView 接收到时，由页面自己翻一页
  void flingPage(int delta) {
    if (!pageController.hasClients) return;
    final target = pageOfPageView + delta;
    if (target < 0 || target >= videos.length) return;
    unawaited(
      pageController.animateToPage(
        target,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOut,
      ),
    );
  }

  /// 替换上下滑列表并定位到目标页：换一份 PageController 让新列表从目标页
  /// 开始，避免旧列表的滚动偏移落到新列表的错误位置。同时自增 feedGeneration
  /// 换掉 PageView 的 key，否则 Flutter 会把新 controller 挂到旧 ScrollPosition 上，
  /// initialPage 被忽略，页面内容停在旧页码，而 currentIndex/播放器已经是新页码。
  /// 旧 controller 等这一帧重建完、旧 PageView 卸载后再释放。
  void _replaceFeed(List<FeedVideo> next, int targetIndex) {
    if (next.isEmpty) return;
    final target = targetIndex < 0
        ? 0
        : (targetIndex >= next.length ? next.length - 1 : targetIndex);
    final old = pageController;
    feedGeneration++;
    pageController = PageController(initialPage: target);
    currentIndex.value = target;
    videos.assignAll(next);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      old.dispose();
    });
  }

  /// 判断两条列表项是不是同一个实际视频：bvid 相同；若两边 cid 都已知且不同，
  /// 说明是同一稿件的不同分P，不算同一条。
  static bool sameEpisode(FeedVideo a, FeedVideo b) {
    final ab = a.bvid;
    if (ab == null || ab.isEmpty || ab != b.bvid) return false;
    final ac = a.cid;
    final bc = b.cid;
    if (ac != null && ac > 0 && bc != null && bc > 0 && ac != bc) return false;
    return true;
  }

  /// 合集面板里点了某一集：推荐流下首次调用才进入合集模式并保存推荐列表，
  /// 已经在合集模式里再选就是切到对应剧集。
  void selectSeasonEpisode({
    required String title,
    required List<FeedVideo> episodes,
    required int index,
  }) {
    unawaited(_enterSeason(title: title, episodes: episodes, index: index));
  }

  Future<void> _enterSeason({
    required String title,
    required List<FeedVideo> episodes,
    required int index,
  }) async {
    if (_closed || episodes.isEmpty || index < 0 || index >= episodes.length) {
      return;
    }
    final current = currentVideo;
    final wasInSeason = isSeasonMode;
    if (!wasInSeason) {
      _savedRecommendVideos = List<FeedVideo>.of(videos);
      _savedRecommendIndex = currentIndex.value;
      _savedRecommendInitialIndex = _initialIndex;
    }
    // 作废在途的推荐分页/预取/起播：合集是封闭列表，旧结果不能再追加或起播
    _listToken++;
    loading.value = false;
    _playToken++;
    _cancelStallWatchdog();
    _autoNextDebounce?.cancel();
    _autoNextDebounce = null;
    final normalizedTitle = title.trim();
    _seasonTitle.value = normalizedTitle.isEmpty ? '合集' : normalizedTitle;
    _seasonEpisodes = List<FeedVideo>.unmodifiable(episodes);
    // 选中的就是当前正在播的这条（且播放器确实在它上面）：沿用同一个对象和
    // 活源，不重新起播；否则把播放器切到选中的剧集。
    final keepSource =
        current != null &&
        !switching.value &&
        isPlayerOnVideo(currentIndex.value) &&
        sameEpisode(current, episodes[index]);
    final next = List<FeedVideo>.of(episodes);
    if (keepSource) {
      next[index] = current;
      _initialIndex = index;
    } else if (_fromPlayer && !_switchedAway) {
      // 播放器源即将换成别的视频：退出竖屏时不能再按视频页首条处理
      _switchedAway = true;
      _onSwitchedAway?.call();
    }
    _replaceFeed(next, index);
    _seasonEpisodes = List<FeedVideo>.unmodifiable(next);
    if (keepSource) {
      engage.bind(current);
      unawaited(_loadUpInfo(current));
      return;
    }
    itemError.value = null;
    dmTrend.value = <double>[];
    resetZoom();
    await play(index, force: true);
  }

  /// 从合集返回推荐流：恢复进入合集前保存的推荐列表与位置。
  /// 播放器里若仍是原来源（比如选了当前这条、没真正换源）就继续播，不动进度。
  void exitSeason() {
    if (_closed || !isSeasonMode) return;
    final saved = _savedRecommendVideos;
    _seasonTitle.value = null;
    _seasonEpisodes = const <FeedVideo>[];
    _savedRecommendVideos = null;
    if (saved == null || saved.isEmpty) return;
    final idx = _savedRecommendIndex < 0
        ? 0
        : (_savedRecommendIndex >= saved.length
              ? saved.length - 1
              : _savedRecommendIndex);
    final current = currentVideo;
    final keepSource =
        current != null &&
        !switching.value &&
        isPlayerOnVideo(currentIndex.value) &&
        sameEpisode(current, saved[idx]);
    _listToken++;
    loading.value = false;
    _playToken++;
    _cancelStallWatchdog();
    _autoNextDebounce?.cancel();
    _autoNextDebounce = null;
    final savedInitial = _savedRecommendInitialIndex;
    _replaceFeed(List<FeedVideo>.of(saved), idx);
    // 回到推荐流后首条口径恢复为进入合集前的位置（通常是视频页那条在第 0 页）
    _initialIndex = savedInitial;
    if (keepSource) {
      // 原来源没换过：恢复原来的首条位置口径，继续由它接管退出/画中画
      final now = currentVideo;
      if (now != null) {
        engage.bind(now);
        unawaited(_loadUpInfo(now));
      }
      _maybePrefetch();
      return;
    }
    // 播放器里现在是合集剧集而不是推荐流这一条：按已换源处理
    if (_fromPlayer && !_switchedAway) {
      _switchedAway = true;
      _onSwitchedAway?.call();
    }
    itemError.value = null;
    dmTrend.value = <double>[];
    resetZoom();
    unawaited(play(idx, force: true));
  }

  /// 底部信息栏的「合集」入口：弹出当前视频所属合集的剧集列表。
  /// 推荐流下取当前视频详情带回来的归属；合集模式下取当前合集本身。
  void openSeasonSheet(BuildContext context) {
    overlayVisible.value = true;
    final current = currentVideo;
    if (current == null) return;
    final String title;
    final List<FeedVideo> episodes;
    final int selected;
    final bool inSeason = isSeasonMode;
    if (inSeason) {
      title = _seasonTitle.value ?? '合集';
      episodes = _seasonEpisodes;
      selected = currentIndex.value;
    } else {
      if (!current.hasSeason) return;
      title = current.seasonDisplayTitle;
      episodes = current.seasonEpisodes;
      selected = current.seasonPosition;
    }
    if (episodes.isEmpty) return;
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.transparent,
      barrierColor: Colors.black45,
      isScrollControlled: true,
      builder: (_) => VerticalFeedSeasonSheet(
        controller: this,
        title: title,
        episodes: episodes,
        selectedIndex: selected,
        showBackToRecommend: inSeason,
      ),
    );
  }

  void onRefresh() {
    // 合集模式没有「换一批推荐」，列表以 UP 合集为准
    if (_seasonTitle.value != null) return;
    // 作废在途的取流/列表加载/自动翻页：换一批之后旧请求回来不能再把旧视频
    // 起播，也不能把旧分页追加进新列表
    _playToken++;
    _listToken++;
    _blockToken++;
    resetBlock();
    loading.value = false;
    _cancelStallWatchdog();
    _stallRetries = 0;
    _autoNextDebounce?.cancel();
    _autoNextDebounce = null;
    _urlCache.clear();
    _prefetchingUrl.clear();
    switching.value = false;
    itemError.value = null;
    dmTrend.value = <double>[];
    _page = 0;
    _emptyStreak = 0;
    end.value = false;
    listError.value = null;
    currentIndex.value = 0;
    if (_fromPlayer && videos.isNotEmpty) {
      // 视频页那条始终留在第 0 页，只把后面的推荐换一批
      videos.removeRange(1, videos.length);
      if (pageController.hasClients) {
        pageController.jumpToPage(0);
      }
      if (_switchedAway) {
        // 播放器现在是别的视频，换回视频页自己这条；强制重取源，
        // 并把「已滑走」复位，退出时仍按视频页首条处理
        _switchedAway = false;
        unawaited(play(0, force: true));
      }
      unawaited(loadMore());
      return;
    }
    // 先归位再清空：PageView 会随列表清空被移除重建，不归位的话
    // 重建后还停在上一次的页码，currentIndex 却是 0，画面和播放对不上
    if (pageController.hasClients) {
      pageController.jumpToPage(0);
    }
    videos.clear();
    loadMore(initial: true);
  }

  void togglePlay() {
    final player = plPlayerController;
    if (player.playerStatus.isPlaying) {
      unawaited(player.pause());
    } else {
      unawaited(Future<void>.sync(player.play));
    }
  }

  void toggleDanmaku() {
    plPlayerController.enableShowDanmaku.toggle();
  }

  /// 长按倍速：借用横屏播放器那套状态机（长按 2 倍速，松手自动恢复）
  void setLongPressSpeed(bool pressed) {
    unawaited(plPlayerController.setLongPressStatus(pressed));
  }

  /// 双指放大：在按下时的倍率上乘缩放比，封顶 [maxZoom]，缩到 1 以下按原样
  void beginZoom() => _zoomBase = zoomScale.value;

  void updateZoom(double scale, {int pointerCount = 2}) {
    // 单指拖动留给 PageView 上下翻页，只有两指才认作缩放
    if (pointerCount < 2) return;
    zoomScale.value = (_zoomBase * scale).clamp(1.0, maxZoom);
  }

  /// 松手：已经缩回接近原大就直接归位，不留 1.02 这种别扭倍率
  void endZoom() {
    if (zoomScale.value < 1.05) resetZoom();
  }

  void resetZoom() => zoomScale.value = 1;

  /// 发弹幕：走视频页同一个弹幕发送页，发完直接进弹幕轨道
  void openDanmakuInput(BuildContext context) {
    final video = currentVideo;
    final cid = video?.cid;
    if (video == null || cid == null) {
      SmartDialog.showToast('视频信息尚未就绪');
      return;
    }
    final isPlaying = plPlayerController.playerStatus.isPlaying;
    if (isPlaying) unawaited(plPlayerController.pause());
    unawaited(
      Get.key.currentState!
          .push(
            PublishRoute(
              pageBuilder: (buildContext, animation, secondaryAnimation) {
                return SendDanmakuPanel(
                  cid: cid,
                  bvid: video.bvid,
                  progress: plPlayerController.positionInMilliseconds,
                  onSuccess: (danmaku) {
                    plPlayerController.danmakuController?.addDanmaku(danmaku);
                  },
                );
              },
            ),
          )
          .then((_) {
            if (isPlaying) {
              unawaited(Future<void>.sync(plPlayerController.play));
            }
          }),
    );
  }

  /// 点赞：与横屏视频页同一套接口，状态一并回填到当前这条
  Future<void> onLike() => engage.actionLikeVideo();

  /// 单击画面：下方信息栏 + 右侧互动栏一起淡出/淡入
  void toggleOverlay() => overlayVisible.toggle();

  /// 右上角「竖屏设置」：先让界面可见，再弹面板
  void openSettings(BuildContext context) {
    overlayVisible.value = true;
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.transparent,
      barrierColor: Colors.black45,
      isScrollControlled: true,
      builder: (_) => VerticalFeedSettingsSheet(controller: this),
    );
  }

  /// 换画质：这次的选择后面几条也沿用，重取播放地址后把进度还原回去
  void selectQuality(int qn) {
    if (switching.value || manualQa == qn) return;
    manualQa = qn;
    unawaited(_replayCurrent());
  }

  Future<void> _replayCurrent() async {
    final index = currentIndex.value;
    // position 是秒，seekTo 收毫秒
    final position = plPlayerController.position.value * 1000;
    // 强制重取：从视频页带进来的首条也要能换画质
    await play(index, force: true);
    if (_closed || index != currentIndex.value) return;
    if (itemError.value != null) return;
    if (position > 500) {
      unawaited(seekTo(Duration(milliseconds: position)));
    }
  }

  /// 投币：直接弹横屏那套硬币面板
  void actionCoin() {
    if (engage.bvid == null) {
      SmartDialog.showToast('视频信息尚未就绪');
      return;
    }
    engage.actionCoinVideo();
  }

  /// 收藏：点按走快速收藏/收藏夹面板，长按一定弹面板（与横屏一致）
  void actionFav(BuildContext context, {bool isLongPress = false}) {
    if (engage.bvid == null || engage.aid == null) {
      SmartDialog.showToast('视频信息尚未就绪');
      return;
    }
    engage.showFavBottomSheet(context, isLongPress: isLongPress);
  }

  Future<void> onFollow() async {
    final video = currentVideo;
    final mid = video?.upMid;
    if (video == null || mid == null || mid <= 0) {
      SmartDialog.showToast('UP 信息尚未就绪');
      return;
    }
    if (!Accounts.main.isLogin) {
      SmartDialog.showToast('账号未登录');
      return;
    }
    // 已关注再点就是取消关注（act: 2），不能重复调 act: 1 还提示「已关注」
    final unfollow = video.isFollowed;
    final res = await VideoHttp.relationMod(
      mid: mid,
      act: unfollow ? 2 : 1,
      reSrc: 11,
    );
    switch (res) {
      case Success():
        video.isFollowed = !unfollow;
        videos.refresh();
        SmartDialog.showToast(unfollow ? '已取消关注' : '已关注');
      case Error(:final errMsg):
        SmartDialog.showToast(errMsg ?? (unfollow ? '取消关注失败' : '关注失败'));
      default:
        break;
    }
  }

  /// 正在请求稍后再看的 bvid：同一集连点只发一次
  final Set<String> _laterBusy = <String>{};

  /// 稍后再看：和横屏视频页同一对接口（toViewLater / toViewDel）。
  /// 未加入就加入，已加入再点移出；状态按条目记在 [FeedVideo.isLater] 上，
  /// 滑走再滑回来仍然保留。接口内部已弹成功/失败提示。
  Future<void> toggleLater() async {
    final video = currentVideo;
    final bvid = video?.bvid;
    if (video == null || bvid == null || bvid.isEmpty) {
      SmartDialog.showToast('视频信息尚未就绪');
      return;
    }
    if (!Accounts.main.isLogin) {
      SmartDialog.showToast('账号未登录');
      return;
    }
    if (!_laterBusy.add(bvid)) return;
    try {
      final inLater = video.isLater;
      final res = inLater
          ? await UserHttp.toViewDel(aids: IdUtils.bv2av(bvid))
          : await UserHttp.toViewLater(bvid: bvid);
      if (_closed) return;
      if (res.isSuccess) {
        video.isLater = !inLater;
        videos.refresh();
      }
    } finally {
      _laterBusy.remove(bvid);
    }
  }

  void onShare() {
    final video = currentVideo;
    if (video == null) return;
    unawaited(
      ShareUtils.shareText('${video.title ?? ''} ${video.shareUrl}'),
    );
  }

  /// 收藏/评论等完整交互沿用常规视频页，避免在竖屏流里重造面板
  /// UP 头像/名字沿用全局做法：点了直接进 UP 空间
  void toUpSpace() {
    final mid = currentVideo?.upMid;
    if (mid == null || mid <= 0) {
      SmartDialog.showToast('UP 信息尚未就绪');
      return;
    }
    Get.toNamed('/member?mid=$mid');
  }

  /// 底部「退出竖屏」：回到视频详情页并按当前进度继续播放。
  /// 没滑走过时直接退场由下层的原视频页接着播；滑到过别的视频（含合集里
  /// 其它剧集）时，onClose 会用当前这条视频与当前进度替换下层视频页。
  void exitVertical() {
    if (_closed) return;
    Get.back();
  }

  /// 底部「画中画」：把当前这条收进应用内小窗继续播放。
  /// 竖屏自己不是小窗宿主：先走正常退场，让下层视频页原地接管当前视频，
  /// 再复用它的应用内画中画流程（保活标志、引用计数、小窗控制都只有一套）。
  void enterAppPip() {
    if (_closed || _pipRequested) return;
    if (_requestInAppPipAfterExit == null) {
      SmartDialog.showToast('当前无法进入小窗');
      return;
    }
    if (switching.value || plPlayerController.videoPlayerController == null) {
      SmartDialog.showToast('视频信息尚未就绪');
      return;
    }
    _pipRequested = true;
    Get.back();
  }
}
