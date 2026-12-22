import 'package:PiliPlus/common/widgets/image/network_img_layer.dart';
import 'package:PiliPlus/pages/danmaku/view.dart';
import 'package:PiliPlus/pages/main_reply/view.dart';
import 'package:PiliPlus/pages/vertical_feed/controller.dart';
import 'package:PiliPlus/pages/vertical_feed/models/feed_video.dart';
import 'package:PiliPlus/models/common/video/video_type.dart';
import 'package:PiliPlus/plugin/pl_player/controller.dart';
import 'package:PiliPlus/plugin/pl_player/models/video_fit_type.dart';
import 'package:PiliPlus/plugin/pl_player/widgets/player_progress_bar.dart';
import 'package:PiliPlus/utils/feed_back.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 竖屏模式：全屏竖屏推荐流，上下滑动切换视频，和 B 站首页竖屏一样。
class VerticalFeedPage extends StatefulWidget {
  const VerticalFeedPage({super.key});

  @override
  State<VerticalFeedPage> createState() => _VerticalFeedPageState();
}

class _VerticalFeedPageState extends State<VerticalFeedPage> {
  late final VerticalFeedController controller;

  /// 兜底翻页用的按下点：PageView 没吃到竖滑手势时，由页面自己翻页
  Offset? _downPosition;
  int _downPage = 0;

  @override
  void initState() {
    super.initState();
    controller = Get.put(VerticalFeedController());
  }

  @override
  void dispose() {
    if (Get.isRegistered<VerticalFeedController>()) {
      Get.delete<VerticalFeedController>();
    }
    super.dispose();
  }

  void _onPointerDown(PointerDownEvent event) {
    _downPosition = event.position;
    _downPage = controller.pageOfPageView;
  }

  void _onPointerUp(PointerUpEvent event) {
    final down = _downPosition;
    _downPosition = null;
    if (down == null) return;
    final delta = event.position - down;
    // 只认明确的竖向滑动，避免和单击/双击、进度条拖动打架
    if (delta.dy.abs() < 48 || delta.dy.abs() < delta.dx.abs() * 1.5) return;
    // PageView 自己已经翻过页了就不再插手
    if (controller.pageOfPageView != _downPage) return;
    controller.flingPage(delta.dy < 0 ? 1 : -1);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: Obx(() {
        if (controller.videos.isEmpty) {
          if (controller.loading.value) {
            return const Center(
              child: CircularProgressIndicator(color: Colors.white70),
            );
          }
          return _ListViewPlaceholder(
            onRetry: controller.onRefresh,
            message: controller.listError.value ?? '暂无推荐内容',
          );
        }
        return Stack(
          children: [
            Listener(
              onPointerDown: _onPointerDown,
              onPointerUp: _onPointerUp,
              child: PageView.builder(
                controller: controller.pageController,
                scrollDirection: Axis.vertical,
                onPageChanged: controller.onPageChanged,
                itemCount: controller.videos.length,
                itemBuilder: (context, index) => _FeedItemPage(
                  controller: controller,
                  index: index,
                ),
              ),
            ),
            _TopBar(controller: controller),
            if (controller.videos.length < 2) const _ShortListHint(),
          ],
        );
      }),
    );
  }
}

class _TopBar extends StatelessWidget {
  const _TopBar({required this.controller});

  final VerticalFeedController controller;

  @override
  Widget build(BuildContext context) {
    return Positioned(
      left: 0,
      right: 0,
      top: 0,
      child: SafeArea(
        bottom: false,
        child: SizedBox(
          height: 44,
          child: Row(
            children: [
              IconButton(
                tooltip: '返回',
                onPressed: Get.back,
                icon: const Icon(
                  Icons.arrow_back_ios_new_rounded,
                  color: Colors.white,
                  size: 22,
                ),
              ),
              const Expanded(
                child: Text(
                  '竖屏模式',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 15,
                    fontWeight: FontWeight.w500,
                    shadows: [Shadow(blurRadius: 4, color: Colors.black54)],
                  ),
                ),
              ),
              IconButton(
                tooltip: '换一批',
                onPressed: controller.onRefresh,
                icon: const Icon(
                  Icons.refresh_rounded,
                  color: Colors.white,
                  size: 22,
                ),
              ),
              // 竖屏设置放右上角：弹幕、画质、换一批都在这里
              IconButton(
                tooltip: '竖屏设置',
                onPressed: () => controller.openSettings(context),
                icon: const Icon(
                  Icons.settings_outlined,
                  color: Colors.white,
                  size: 22,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ShortListHint extends StatelessWidget {
  const _ShortListHint();

  @override
  Widget build(BuildContext context) {
    return Positioned(
      left: 16,
      right: 16,
      top: 64,
      child: IgnorePointer(
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          decoration: BoxDecoration(
            color: Colors.black54,
            borderRadius: BorderRadius.circular(8),
          ),
          child: const Text(
            '推荐流只拿到 1 条视频，暂时没得翻 · 点右上角「换一批」',
            textAlign: TextAlign.center,
            style: TextStyle(color: Colors.white70, fontSize: 12),
          ),
        ),
      ),
    );
  }
}

class _FeedItemPage extends StatelessWidget {
  const _FeedItemPage({required this.controller, required this.index});

  final VerticalFeedController controller;
  final int index;

  @override
  Widget build(BuildContext context) {
    // 依赖列表刷新（点赞/关注）与当前页索引，两者都只影响本页
    return Obx(() {
      if (index >= controller.videos.length) {
        return const SizedBox.shrink();
      }
      final video = controller.videos[index];
      final active = controller.currentIndex.value == index;
      final visible = controller.overlayVisible.value;
      final isEnd = controller.end.value;
      // 互动状态以 engage 的 Rx 为准：投币/收藏完右侧栏文字跟着变
      final engage = controller.engage;
      final liked = engage.hasLike.value;
      final coinNum = engage.coinNum.value.toInt();
      final hasFav = engage.hasFav.value;
      return GestureDetector(
        behavior: HitTestBehavior.opaque,
        // 单击只切界面显隐：不打断播放，画面立刻干净
        onTap: () {
          if (!active) return;
          feedBack();
          controller.toggleOverlay();
        },
        // 双击＝播放/暂停（点赞改走右侧按钮）
        onDoubleTap: () {
          if (!active) return;
          feedBack();
          controller.togglePlay();
        },
        child: Stack(
          fit: StackFit.expand,
          children: [
            _cover(video),
            // 播放器还没切到这条视频时先留封面，别让上一条的画面顶着
            if (active && controller.isPlayerOnVideo(index)) _playerLayer(),
            const _Scrim(),
            if (active) _danmakuLayer(context, video),
            if (active) _bufferingIndicator(),
            if (active) _pausedIndicator(),
            if (active) _errorOverlay(),
            _bottomArea(
              context,
              video,
              active: active,
              visible: visible,
              isEnd: isEnd,
              liked: liked,
              coinNum: coinNum,
              hasFav: hasFav,
            ),
          ],
        ),
      );
    });
  }

  /// 底部整块（右侧互动栏 + 信息栏）：一起出现一起淡出，
  /// 信息栏因此能占满整行宽度，不再给右侧图标让位。
  Widget _bottomArea(
    BuildContext context,
    FeedVideo video, {
    required bool active,
    required bool visible,
    required bool isEnd,
    required bool liked,
    required int coinNum,
    required bool hasFav,
  }) {
    return Positioned(
      left: 0,
      right: 0,
      bottom: 0,
      child: SafeArea(
        top: false,
        child: IgnorePointer(
          ignoring: !visible,
          child: AnimatedOpacity(
            duration: const Duration(milliseconds: 180),
            curve: Curves.easeOut,
            opacity: visible ? 1 : 0,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Padding(
                  padding: const EdgeInsets.only(right: 8, bottom: 6),
                  child: _ActionRail(
                    controller: controller,
                    video: video,
                    active: active,
                    liked: liked,
                    coinNum: coinNum,
                    hasFav: hasFav,
                  ),
                ),
                _BottomInfo(
                  controller: controller,
                  video: video,
                  active: active,
                  isEnd: isEnd,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _cover(FeedVideo video) {
    return ColoredBox(
      color: Colors.black,
      child: NetworkImgLayer(
        src: video.cover,
        width: double.infinity,
        height: double.infinity,
        fit: BoxFit.cover,
      ),
    );
  }

  Widget _playerLayer() {
    return Obx(() {
      final player = controller.plPlayerController;
      final videoFit = player.videoFit.value;
      if (player.videoController == null) return const SizedBox.shrink();
      return Transform.flip(
        flipX: player.flipX.value,
        flipY: player.flipY.value,
        child: FittedBox(
          fit: videoFit.boxFit,
          clipBehavior: Clip.hardEdge,
          child: _VideoSurface(player: player, videoFit: videoFit),
        ),
      );
    });
  }

  Widget _danmakuLayer(BuildContext context, FeedVideo video) {
    return Obx(() {
      final player = controller.plPlayerController;
      final cid = video.cid;
      if (!player.enableShowDanmaku.value || cid == null) {
        return const SizedBox.shrink();
      }
      return IgnorePointer(
        child: PlDanmaku(
          key: ValueKey<int>(cid),
          cid: cid,
          playerController: player,
          isFullScreen: true,
          isFileSource: false,
          size: MediaQuery.sizeOf(context),
        ),
      );
    });
  }

  Widget _bufferingIndicator() {
    return Obx(() {
      if (!controller.plPlayerController.isBuffering.value &&
          !controller.switching.value) {
        return const SizedBox.shrink();
      }
      return const Center(
        child: SizedBox(
          width: 26,
          height: 26,
          child: CircularProgressIndicator(
            strokeWidth: 2.4,
            color: Colors.white70,
          ),
        ),
      );
    });
  }

  Widget _pausedIndicator() {
    return Obx(() {
      final player = controller.plPlayerController;
      if (player.playerStatus.isPlaying || player.isBuffering.value) {
        return const SizedBox.shrink();
      }
      return IgnorePointer(
        child: Center(
          child: Container(
            width: 64,
            height: 64,
            decoration: const BoxDecoration(
              shape: BoxShape.circle,
              color: Colors.black38,
            ),
            child: const Icon(
              Icons.play_arrow_rounded,
              color: Colors.white,
              size: 40,
            ),
          ),
        ),
      );
    });
  }

  Widget _errorOverlay() {
    return Obx(() {
      final message = controller.itemError.value;
      if (message == null || message.isEmpty) return const SizedBox.shrink();
      // 只是一条可点的提示，不再盖一块黑底方框糊住画面
      return Align(
        alignment: const Alignment(0, 0.62),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: controller.retry,
          child: Container(
            margin: const EdgeInsets.symmetric(horizontal: 44),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            decoration: BoxDecoration(
              color: Colors.black45,
              borderRadius: BorderRadius.circular(20),
            ),
            child: Text(
              '$message · 点击重试',
              textAlign: TextAlign.center,
              style: const TextStyle(color: Colors.white70, fontSize: 12),
            ),
          ),
        ),
      );
    });
  }
}

/// 播放器纹理层：和播放页一样按视频比例撑开盒子。
///
/// media_kit 的 SimpleVideo 在播放器还没报出宽高时返回零尺寸的 SizedBox，
/// 于是只剩声音；这里宽高未知时按画面比例兜底，不再依赖那一次性判断。
class _VideoSurface extends StatelessWidget {
  const _VideoSurface({required this.player, required this.videoFit});

  final PlPlayerController player;
  final VideoFitType videoFit;

  @override
  Widget build(BuildContext context) {
    final videoController = player.videoController;
    if (videoController == null) return const SizedBox.shrink();
    final devicePixelRatio = MediaQuery.devicePixelRatioOf(context);
    return ListenableBuilder(
      listenable: Listenable.merge([videoController.id, videoController.rect]),
      builder: (context, _) {
        final id = videoController.id.value;
        if (id == null) return const SizedBox.shrink();
        final rect = videoController.rect.value;
        final double height;
        final double width;
        if (rect == null || rect.width <= 1 || rect.height <= 1) {
          final ratio = videoFit.aspectRatio ??
              (player.isVertical ? 9 / 16 : 16 / 9);
          height = 1080;
          width = height * ratio;
        } else {
          height = rect.height / devicePixelRatio;
          width = videoFit.aspectRatio == null
              ? rect.width / devicePixelRatio
              : height * videoFit.aspectRatio!;
        }
        return SizedBox(
          width: width,
          height: height,
          child: Texture(textureId: id, filterQuality: FilterQuality.low),
        );
      },
    );
  }
}

class _Scrim extends StatelessWidget {
  const _Scrim();

  @override
  Widget build(BuildContext context) {
    return const IgnorePointer(
      child: DecoratedBox(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [
              Colors.black12,
              Colors.transparent,
              Colors.transparent,
              Colors.black54,
            ],
            stops: [0, 0.16, 0.6, 1],
          ),
        ),
      ),
    );
  }
}

class _ActionRail extends StatelessWidget {
  const _ActionRail({
    required this.controller,
    required this.video,
    required this.active,
    required this.liked,
    required this.coinNum,
    required this.hasFav,
  });

  final VerticalFeedController controller;
  final FeedVideo video;
  final bool active;
  final bool liked;
  final int coinNum;
  final bool hasFav;

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      ignoring: !active,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          _upAvatar(context),
          const SizedBox(height: 18),
          _RailButton(
            icon: liked ? Icons.thumb_up_rounded : Icons.thumb_up_outlined,
            color: liked ? const Color(0xFFFB7299) : Colors.white,
            label: _formatCount(video.likeCount),
            onTap: controller.onLike,
          ),
          // 投币/收藏：弹的是横屏视频页同一个面板，不再跳回视频页
          _RailButton(
            icon: coinNum > 0
                ? Icons.monetization_on_rounded
                : Icons.monetization_on_outlined,
            color: coinNum > 0 ? const Color(0xFFFB7299) : Colors.white,
            label: coinNum > 0 ? '已投币' : '投币',
            onTap: controller.actionCoin,
          ),
          _RailButton(
            icon: hasFav ? Icons.star_rounded : Icons.star_border_rounded,
            color: hasFav ? const Color(0xFFFB7299) : Colors.white,
            label: hasFav ? '已收藏' : '收藏',
            onTap: () => controller.actionFav(context),
            onLongPress: () => controller.actionFav(context, isLongPress: true),
          ),
          _RailButton(
            icon: Icons.share_outlined,
            label: '分享',
            onTap: controller.onShare,
          ),
          _RailButton(
            icon: Icons.mode_comment_outlined,
            label: _formatCount(video.danmakuCount),
            onTap: () => _openReply(context, video),
          ),
        ],
      ),
    );
  }

  /// 就地看评论：半屏抽屉直接复用视频页那套评论列表，
  /// 页面不跳走、播放不停，滑走关掉就回到画面。
  void _openReply(BuildContext context, FeedVideo video) {
    final aid = video.aid;
    if (aid == null || aid <= 0) {
      SmartDialog.showToast('视频信息尚未就绪');
      return;
    }
    final sheetHeight = MediaQuery.sizeOf(context).height * 0.72;
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Colors.transparent,
      barrierColor: Colors.black26,
      builder: (sheetContext) => SizedBox(
        height: sheetHeight,
        child: ClipRRect(
          borderRadius: const BorderRadius.vertical(top: Radius.circular(14)),
          child: MainReplyPage(
            oid: aid,
            replyType: VideoType.ugc.replyType,
          ),
        ),
      ),
    );
  }

  Widget _upAvatar(BuildContext context) {
    return SizedBox(
      width: 46,
      height: 60,
      child: Stack(
        clipBehavior: Clip.none,
        alignment: Alignment.topCenter,
        children: [
          GestureDetector(
            onTap: () {
              feedBack();
              controller.toUpSpace();
            },
            child: Container(
              width: 44,
              height: 44,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                border: Border.all(color: Colors.white, width: 1.4),
              ),
              clipBehavior: Clip.antiAlias,
              // 头像与点击都沿用全局做法：有真头像就显示，点了进 UP 空间
              child: video.upAvatar == null
                  ? DecoratedBox(
                      decoration: const BoxDecoration(
                        shape: BoxShape.circle,
                        color: Color(0xFF555555),
                      ),
                      child: Center(
                        child: Text(
                          _upInitial(video),
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 18,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    )
                  : NetworkImgLayer(
                      type: .avatar,
                      width: 44,
                      height: 44,
                      src: video.upAvatar,
                    ),
            ),
          ),
          if (!video.isFollowed)
            Positioned(
              bottom: 0,
              child: GestureDetector(
                onTap: controller.onFollow,
                child: Container(
                  width: 20,
                  height: 20,
                  decoration: const BoxDecoration(
                    shape: BoxShape.circle,
                    color: Color(0xFFFB7299),
                  ),
                  child: const Icon(
                    Icons.add_rounded,
                    size: 16,
                    color: Colors.white,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _RailButton extends StatelessWidget {
  const _RailButton({
    required this.icon,
    required this.label,
    required this.onTap,
    this.onLongPress,
    this.color = Colors.white,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () {
        feedBack();
        onTap();
      },
      onLongPress: onLongPress == null
          ? null
          : () {
              feedBack();
              onLongPress!();
            },
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 7),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              icon,
              size: 30,
              color: color,
              shadows: const [Shadow(blurRadius: 6, color: Colors.black54)],
            ),
            const SizedBox(height: 2),
            Text(
              label,
              style: const TextStyle(
                fontSize: 11,
                color: Colors.white,
                shadows: [Shadow(blurRadius: 4, color: Colors.black54)],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _BottomInfo extends StatelessWidget {
  const _BottomInfo({
    required this.controller,
    required this.video,
    required this.active,
    required this.isEnd,
  });

  final VerticalFeedController controller;
  final FeedVideo video;
  final bool active;
  final bool isEnd;

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      ignoring: !active,
      child: Padding(
        // 信息栏占满宽度：左右各留 14，不再给右侧互动栏让出 66
        padding: const EdgeInsets.fromLTRB(14, 0, 14, 8),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (video.isVertical == true) ...[
              Row(
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 5,
                      vertical: 1,
                    ),
                    decoration: BoxDecoration(
                      border: Border.all(color: Colors.white54, width: 0.8),
                      borderRadius: BorderRadius.circular(3),
                    ),
                    child: const Text(
                      '竖屏',
                      style: TextStyle(
                        fontSize: 10,
                        color: Colors.white70,
                        height: 1.2,
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  const Text(
                    '上下滑动切换',
                    style: TextStyle(fontSize: 10, color: Colors.white38),
                  ),
                ],
              ),
              const SizedBox(height: 5),
            ],
            Text(
              video.title ?? '',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 15,
                height: 1.3,
                fontWeight: FontWeight.w500,
              ),
            ),
            const SizedBox(height: 6),
            Row(
              children: [
                const Icon(
                  Icons.play_arrow_rounded,
                  size: 14,
                  color: Colors.white70,
                ),
                Text(
                  '${_formatCount(video.viewCount)} 播放',
                  style: const TextStyle(
                    fontSize: 12,
                    color: Colors.white70,
                  ),
                ),
                const SizedBox(width: 10),
                const Icon(
                  Icons.subtitles_outlined,
                  size: 13,
                  color: Colors.white70,
                ),
                Text(
                  '${_formatCount(video.danmakuCount)} 弹幕',
                  style: const TextStyle(
                    fontSize: 12,
                    color: Colors.white70,
                  ),
                ),
                const SizedBox(width: 10),
                Flexible(
                  child: Text(
                    video.upName == null ? '' : '@${video.upName}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 12,
                      color: Colors.white70,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            if (active) _FeedProgressBar(controller: controller),
            if (isEnd) ...[
              const SizedBox(height: 6),
              const Text(
                '没有更多推荐了 · 点右上角换一批',
                style: TextStyle(fontSize: 11, color: Colors.white38),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _FeedProgressBar extends StatelessWidget {
  const _FeedProgressBar({required this.controller});

  final VerticalFeedController controller;

  @override
  Widget build(BuildContext context) {
    final player = controller.plPlayerController;
    return Obx(() {
      final position = player.position.value;
      final duration = player.duration.value * 1000;
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // 复用播放页那条进度条：进度、缓冲、分段、看点、高能条同一份代码
          // 进度条内部自己就套了 Obx，外面再包一层不读任何 Rx 的 Obx，
          // GetX 会直接抛 improper use of a GetX，这里不要包。
          PlPlayerProgressBar(
            controller: player,
            dmTrend: controller.dmTrend,
            interactive: true,
            barHeight: 4,
            thumbRadius: 5,
            color: const Color(0xFFFB7299),
          ),
          const SizedBox(height: 4),
          Row(
            children: [
              Text(
                _formatDuration(position),
                style: const TextStyle(fontSize: 11, color: Colors.white70),
              ),
              const Spacer(),
              Text(
                _formatDuration(duration),
                style: const TextStyle(fontSize: 11, color: Colors.white70),
              ),
            ],
          ),
        ],
      );
    });
  }
}

class _ListViewPlaceholder extends StatelessWidget {
  const _ListViewPlaceholder({required this.message, required this.onRetry});

  final String message;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            message,
            style: const TextStyle(color: Colors.white70, fontSize: 14),
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 12),
          FilledButton.tonal(
            onPressed: onRetry,
            child: const Text('重试'),
          ),
        ],
      ),
    );
  }
}

String _formatDuration(int milliseconds) {
  if (milliseconds <= 0) return '00:00';
  final duration = Duration(milliseconds: milliseconds);
  final minutes = duration.inMinutes;
  final seconds = duration.inSeconds % 60;
  return '${minutes.toString().padLeft(2, '0')}:'
      '${seconds.toString().padLeft(2, '0')}';
}

String _upInitial(FeedVideo video) {
  final name = video.upName;
  if (name == null || name.isEmpty) return 'UP';
  return name.substring(0, 1).toUpperCase();
}

String _formatCount(int? count) {
  if (count == null || count <= 0) return '0';
  if (count >= 100000000) {
    return '${(count / 100000000).toStringAsFixed(1)}亿';
  }
  if (count >= 10000) {
    return '${(count / 10000).toStringAsFixed(1)}万';
  }
  return '$count';
}
