import 'dart:async';

import 'package:PiliPlus/http/loading_state.dart';
import 'package:PiliPlus/http/video.dart';
import 'package:PiliPlus/models/common/video/video_type.dart';
import 'package:PiliPlus/models/video/play/url.dart';
import 'package:PiliPlus/pages/vertical_feed/models/feed_video.dart';
import 'package:PiliPlus/plugin/pl_player/controller.dart';
import 'package:PiliPlus/plugin/pl_player/models/data_source.dart';
import 'package:PiliPlus/plugin/pl_player/utils/fullscreen.dart';
import 'package:PiliPlus/utils/accounts.dart';
import 'package:PiliPlus/utils/danmaku_density_trend.dart';
import 'package:PiliPlus/utils/page_utils.dart';
import 'package:PiliPlus/utils/share_utils.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:PiliPlus/utils/video_utils.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 竖屏模式：B 站首页竖屏那样的全屏推荐流控制器。
///
/// 复用全局单例 [PlPlayerController]：进入时接管 `onNeedsPlayerInit`，
/// 退出时还原并交还播放器引用计数，让下面的常规视频页能重新拿回自己的播放。
class VerticalFeedController extends GetxController {
  final PlPlayerController plPlayerController =
      PlPlayerController.getInstance();

  final PageController pageController = PageController();
  final RxList<FeedVideo> videos = <FeedVideo>[].obs;
  final RxInt currentIndex = RxInt(0);
  final RxBool loading = RxBool(false);
  final RxBool end = RxBool(false);
  final RxnString listError = RxnString();
  final RxnString itemError = RxnString();

  /// 当前页正在换源（滑到新视频到播放器就绪之间），给 UI 一个加载态
  final RxBool switching = RxBool(false);

  /// 当前视频的高能进度条数据：与常规视频页同一套弹幕密度算法
  final RxList<double> dmTrend = <double>[].obs;
  int _dmTrendToken = 0;

  /// 推荐流分页游标（fresh_idx）
  int _page = 0;

  /// 切页会打断上一次的取流，用令牌丢弃过期结果
  int _playToken = 0;

  bool _closed = false;
  Future<void> Function()? _prevOnNeedsPlayerInit;

  /// 从常规视频页「竖屏」按钮进来：播放器里正在播的就是首条视频，
  /// 不重新取流、不换源，退出时也不接管/释放它。
  bool _fromPlayer = false;

  /// 进来后是否滑到过别的视频；滑过就得把播放器换回视频页自己那条
  bool _switchedAway = false;

  FeedVideo? get currentVideo {
    final index = currentIndex.value;
    return index >= 0 && index < videos.length ? videos[index] : null;
  }

  @override
  void onInit() {
    super.onInit();
    _seedFromArgs();
    // 竖屏流固定竖屏 + 沉浸式
    portraitUpMode();
    hideSystemBar();
    _prevOnNeedsPlayerInit = plPlayerController.onNeedsPlayerInit;
    if (_fromPlayer) {
      // 播放器里已经是这条视频：只接管画面，进度一个字节都不动。
      // 视频页被覆盖时会自己暂停（didPushNext），这里按进入前的状态续上。
      final args = Get.arguments;
      final resume = args is Map && args['resume'] == true;
      if (resume) {
        Future<void>.delayed(const Duration(milliseconds: 80), () {
          if (!_closed) unawaited(plPlayerController.play());
        });
      }
      // 只补后续推荐用来继续下滑，当前这条不重新取流
      unawaited(loadMore());
      return;
    }
    plPlayerController.onNeedsPlayerInit = _onPlayerNeedsInit;
    unawaited(loadMore(initial: true));
  }

  @override
  void onClose() {
    _closed = true;
    _playToken++;
    if (_fromPlayer) {
      // 播放器本来属于常规视频页：正常退出时什么都不动，
      // 不暂停、不 dispose，进度和播放状态原样留在播放器里。
      if (_switchedAway) {
        // 下滑看过别的视频，把播放器换回视频页自己那条
        unawaited(plPlayerController.pause());
        final prev = _prevOnNeedsPlayerInit;
        if (prev != null) unawaited(prev());
      }
      _restoreSystemUi();
      pageController.dispose();
      super.onClose();
      return;
    }
    unawaited(plPlayerController.pause());
    plPlayerController.onNeedsPlayerInit = _prevOnNeedsPlayerInit;
    final prev = _prevOnNeedsPlayerInit;
    if (prev != null) {
      // 让下层（可能存在的）常规视频页把播放恢复到自己的视频
      unawaited(prev());
    }
    PlPlayerController.updatePlayCount();
    _restoreSystemUi();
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
    videos.add(seed);
    _fromPlayer = args is Map && args['fromPlayer'] == true;
  }

  Future<void> _onPlayerNeedsInit() async {
    final index = currentIndex.value;
    if (_closed || index >= videos.length) return;
    await play(index);
  }

  Future<void> loadMore({bool initial = false}) async {
    if (_closed) return;
    if (loading.value) return;
    if (end.value) return;
    loading.value = true;
    var attempts = 0;
    String? lastError;
    try {
      // 一页推荐里番剧/直播/拉黑/重复都会被过滤掉，只请求一次很容易只剩 1 条，
      // 那样上下滑看起来完全没反应。这里凑够能滑动的量再交出去，最多连翻 3 页。
      while (!_closed && !end.value && attempts < 3 && videos.length < 4) {
        attempts++;
        final res = await VideoHttp.rcmdVideoList(ps: 10, freshIdx: _page);
        if (_closed) return;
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
              // 整页都被过滤光了，再往后翻也是白翻
              end.value = true;
            }
          case Error(:final errMsg):
            lastError = errMsg ?? '推荐流加载失败';
          default:
            lastError ??= '推荐流加载失败';
        }
        if (lastError != null) break;
      }
    } finally {
      loading.value = false;
    }
    if (_closed) return;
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

  /// 播放指定页：补齐 cid -> 取播放地址 -> 交给播放器单例
  Future<void> play(int index) async {
    if (_closed || index < 0 || index >= videos.length) return;
    if (_fromPlayer && !_switchedAway && index == 0) {
      // 首条就是常规视频页正在播的那条，播放器不用重新初始化
      return;
    }
    if (_fromPlayer) _switchedAway = true;
    final video = videos[index];
    final bvid = video.bvid;
    if (bvid == null) return;
    if (video.upAvatar == null) unawaited(_loadUpAvatar(video));
    final token = ++_playToken;
    itemError.value = null;
    switching.value = true;
    try {
      var cid = video.cid;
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
        qn: Pref.defaultVideoQa,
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
        plPlayerController.cacheVideoQa ?? Pref.defaultVideoQa;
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
    if (audioList != null && audioList.isNotEmpty) {
      final audio = VideoUtils.findTargetAudio(
        audioList,
        plPlayerController.cacheAudioQa,
      );
      audioUrl = VideoUtils.getCdnUrl(audio.playUrls, isAudio: true);
    }
    if (token != _playToken || _closed) return;
    video.isVertical = (target.height ?? 0) > (target.width ?? 0);
    if (data.timeLength != null && data.timeLength! > 0) {
      video.duration = (data.timeLength! / 1000).round();
    }
    await plPlayerController.setDataSource(
      NetworkSource(
        videoSource: VideoUtils.getCdnUrl(target.playUrls),
        audioSource: audioUrl,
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
    unawaited(_loadDmTrend(video, data.timeLength ?? 0));
  }

  /// 推荐流卡片没有 UP 头像，补一次详情接口；失败就继续用首字母兜底
  Future<void> _loadUpAvatar(FeedVideo video) async {
    final bvid = video.bvid;
    if (_closed || bvid == null || bvid.isEmpty) return;
    try {
      final res = await VideoHttp.videoIntro(bvid: bvid);
      if (_closed) return;
      if (res case Success(:final response)) {
        final face = response.owner?.face;
        if (face != null && face.isNotEmpty) {
          video
            ..upAvatar = face
            ..upMid ??= response.owner?.mid;
          videos.refresh();
        }
      }
    } catch (_) {}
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
    unawaited(play(currentIndex.value));
  }

  /// 播放器里现在是不是这一页的视频：不是就先显示封面、
  /// 别让上一条的画面留在新的一页上冒充
  bool isPlayerOnVideo(int index) {
    if (index < 0 || index >= videos.length) return false;
    if (_fromPlayer && !_switchedAway && index == 0) return true;
    final video = videos[index];
    final bvid = video.bvid;
    final cid = video.cid;
    if (bvid == null || cid == null || cid <= 0) return false;
    return plPlayerController.isCurrentVideoSource(bvid: bvid, cid: cid);
  }

  void onPageChanged(int index) {
    if (index == currentIndex.value) return;
    currentIndex.value = index;
    itemError.value = null;
    dmTrend.value = <double>[];
    unawaited(play(index));
    // 快到底部时续拉，保持「一直能往下滑」
    if (index >= videos.length - 3 && !end.value) {
      unawaited(loadMore());
    }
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

  void onRefresh() {
    _page = 0;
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
        // 播放器现在是别的视频，换回视频页自己这条
        unawaited(play(0));
        _switchedAway = false;
      }
      unawaited(loadMore());
      return;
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

  Future<void> seekTo(int milliseconds) {
    return plPlayerController.seekTo(Duration(milliseconds: milliseconds));
  }

  Future<void> onLike() async {
    final video = currentVideo;
    final bvid = video?.bvid;
    if (video == null || bvid == null) return;
    if (!Accounts.main.isLogin) {
      SmartDialog.showToast('账号未登录');
      return;
    }
    final res = await VideoHttp.likeVideo(bvid: bvid, type: !video.liked);
    switch (res) {
      case Success(:final response):
        video.liked = !video.liked;
        videos.refresh();
        SmartDialog.showToast(response);
      case Error(:final errMsg):
        SmartDialog.showToast(errMsg ?? '操作失败');
      default:
        break;
    }
  }

  Future<void> onFollow() async {
    final video = currentVideo;
    final mid = video?.upMid;
    if (video == null || mid == null) return;
    if (!Accounts.main.isLogin) {
      SmartDialog.showToast('账号未登录');
      return;
    }
    final res = await VideoHttp.relationMod(mid: mid, act: 1, reSrc: 11);
    switch (res) {
      case Success():
        video.isFollowed = true;
        videos.refresh();
        SmartDialog.showToast('已关注');
      case Error(:final errMsg):
        SmartDialog.showToast(errMsg ?? '关注失败');
      default:
        break;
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

  void openVideoPage() {
    final video = currentVideo;
    final cid = video?.cid;
    if (video == null || cid == null) {
      SmartDialog.showToast('视频信息尚未就绪');
      return;
    }
    PageUtils.toVideoPage(
      aid: video.aid,
      bvid: video.bvid,
      cid: cid,
      cover: video.cover,
      title: video.title,
      isVertical: true,
    );
  }
}
