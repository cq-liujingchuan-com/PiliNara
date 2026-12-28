import 'package:PiliPlus/common/widgets/image/network_img_layer.dart';
import 'package:PiliPlus/pages/danmaku/view.dart';
import 'package:PiliPlus/pages/main_reply/view.dart';
import 'package:PiliPlus/common/widgets/custom_icon.dart';
import 'package:PiliPlus/pages/vertical_feed/feed_style.dart';
import 'package:PiliPlus/pages/vertical_feed/controller.dart';
import 'package:PiliPlus/pages/vertical_feed/long_press_seek.dart';
import 'package:PiliPlus/pages/vertical_feed/models/feed_video.dart';
import 'package:PiliPlus/models/common/avatar_badge_type.dart';
import 'package:PiliPlus/models/common/video/video_type.dart';
import 'package:PiliPlus/plugin/pl_player/controller.dart';
import 'package:PiliPlus/plugin/pl_player/models/video_fit_type.dart';
// buildSeekPreviewWidget 定义在 view.dart 的 part 文件 widgets.dart 里，
// part 文件不能被直接 import，这里引主库并用 show 限定取用。
import 'package:PiliPlus/plugin/pl_player/view/view.dart'
    show buildSeekPreviewWidget;
import 'package:PiliPlus/plugin/pl_player/widgets/player_progress_bar.dart';
import 'package:PiliPlus/utils/feed_back.dart';
import 'package:font_awesome_flutter/font_awesome_flutter.dart';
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
  DateTime? _downTime;

  /// 当前有几根手指按在屏幕上：到 2 就锁翻页
  int _pointerCount = 0;

  /// 这一轮手势里出现过双指：兜底翻页一律不认，全部松手才复位
  bool _multiTouch = false;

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
    _pointerCount++;
    if (_pointerCount > 1) {
      // 第二根手指一落下就断掉翻页手势。缩放和上下翻页在同一个手势竞技场
      // 里抢，等手指动了再判就晚了：两指只要稍微朝一个方向偏，翻页会先
      // 够到 slop 直接判赢，这次放大就整个被吃掉——表现就是「双指放大很
      // 大概率变成上滑/下滑」。
      if (!_multiTouch) {
        _multiTouch = true;
        _downPosition = null;
        _downTime = null;
        controller.multiTouchLock.value = true;
      }
      return;
    }
    _downPosition = event.position;
    _downTime = DateTime.now();
    _downPage = controller.pageOfPageView;
  }

  void _onPointerUp(PointerUpEvent event) {
    _pointerCount = _pointerCount > 0 ? _pointerCount - 1 : 0;
    // 还有手指按着就先不结算：双指抬起一根只是缩放手势的中间态
    if (_pointerCount > 0) return;
    _settleGesture(event.position);
  }

  void _onPointerCancel(PointerCancelEvent event) {
    _pointerCount = 0;
    _settleGesture(null);
  }

  /// 全部手指离开屏幕后结算兜底翻页
  void _settleGesture(Offset? up) {
    final multi = _multiTouch;
    _multiTouch = false;
    if (multi) controller.multiTouchLock.value = false;
    final down = _downPosition;
    final downTime = _downTime;
    _downPosition = null;
    _downTime = null;
    // 双指过的手势、被取消的手势，一律不翻页
    if (multi || up == null || down == null || downTime == null) return;
    // 只认「单指 + 快 + 明确竖直」的甩动。原来 48px 太松，手指落下去
    // 轻轻一蹭就够阈值，翻页看着就「太灵敏」；慢拖交给 PageView 自己跟手。
    if (DateTime.now().difference(downTime) >
        const Duration(milliseconds: 400)) {
      return;
    }
    final delta = up - down;
    if (delta.dy.abs() < 72 || delta.dy.abs() < delta.dx.abs() * 1.5) return;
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
              onPointerCancel: _onPointerCancel,
              // 单独包一层只订阅「双指锁」：别的状态变化不该重建 PageView，
              // 重建会把正在进行的拖拽一起丢掉
              child: Obx(
                () => PageView.builder(
                  // 进/出合集整体换列表时会自增，强制新建 PageView 状态，
                  // 让新 PageController 的 initialPage 真正生效
                  key: ValueKey<int>(controller.feedGeneration),
                  controller: controller.pageController,
                  scrollDirection: Axis.vertical,
                  // 双指按住期间禁止翻页，缩放才能稳稳拿到手势
                  physics: controller.multiTouchLock.value
                      ? const NeverScrollableScrollPhysics()
                      : const PageScrollPhysics(),
                  onPageChanged: controller.onPageChanged,
                  itemCount: controller.videos.length,
                  itemBuilder: (context, index) => _FeedItemPage(
                    controller: controller,
                    index: index,
                  ),
                ),
              ),
            ),
            // 顶栏跟信息栏一起显隐：单击后整屏只剩画面和进度条。
            // 单独订阅 overlayVisible，切换显隐时只重建顶栏，不带着 PageView 一起重建
            Obx(
              () => controller.overlayVisible.value
                  ? _TopBar(controller: controller)
                  : const SizedBox.shrink(),
            ),
            Obx(
              () => controller.videos.length < 2
                  ? _ShortListHint(controller: controller)
                  : const SizedBox.shrink(),
            ),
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
                  FontAwesomeIcons.arrowLeft,
                  color: Colors.white,
                  size: 15,
                ),
              ),
              // 和播放页顶栏同一套排法：左侧一行状态文字，右侧搜索 + 更多
              const Text(
                '竖屏模式',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 13,
                  shadows: [Shadow(blurRadius: 4, color: Colors.black54)],
                ),
              ),
              const Spacer(),
              IconButton(
                tooltip: '搜索',
                onPressed: () => Get.toNamed('/search'),
                icon: const Icon(
                  Icons.search,
                  color: Colors.white,
                  size: 22,
                ),
              ),
              // 竖屏设置放右上角：弹幕、画质、倍速、画面比例、换一批都在这
              IconButton(
                tooltip: '竖屏设置',
                onPressed: () => controller.openSettings(context),
                icon: const Icon(
                  Icons.more_vert_outlined,
                  color: Colors.white,
                  size: 19,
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
  const _ShortListHint({required this.controller});

  final VerticalFeedController controller;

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
          child: Text(
            controller.isSeasonMode
                ? '当前合集只有 1 个视频，暂时没得翻'
                : '推荐流只拿到 1 条视频，暂时没得翻 · 右上角设置里可换一批',
            textAlign: TextAlign.center,
            style: const TextStyle(color: Colors.white70, fontSize: 12),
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
      // 合集模式是封闭列表：滑到最后一集就是到底了，不再提示推荐流到底
      final isEnd = controller.isSeasonMode
          ? index == controller.videos.length - 1
          : controller.end.value;
      // 互动状态以 engage 的 Rx 为准（投币/收藏完右侧栏文字跟着变），但 Rx
      // 只代表台前这一条；非当前页不要订阅它，否则任何一页点赞都会带着
      // 相邻页一起重建。非当前页直接用模型里自己存的状态。
      final bool liked;
      final int coinNum;
      final bool hasFav;
      if (active) {
        final engage = controller.engage;
        liked = engage.hasLike.value;
        coinNum = engage.coinNum.value.toInt();
        hasFav = engage.hasFav.value;
      } else {
        liked = video.liked;
        coinNum = video.coinNum;
        hasFav = video.hasFav;
      }
      // 竖屏页铺满全屏：快进位移换算与预览窗都以全屏宽高为基准
      final Size feedSize = MediaQuery.sizeOf(context);
      // 预览窗底边距屏幕底 = 底部安全区 + 底部栏 50（上 4 + 内容 40 + 下 6）
      // + 整个进度条区 36（上 2 + 时间行 20 + 间距 4 + 进度条 10）+ 留白 10。
      // 要让出时间行和进度条；只按进度条本身的 10 算会压住左侧时间文字。
      final double previewBottom = MediaQuery.paddingOf(context).bottom + 96;
      // 比横屏预览大：约为屏宽的三分之一高（16:9 时宽约 60% 屏宽），
      // 小屏不低于 112，大屏不超过 168。
      final double previewHeight = (feedSize.width * 0.34)
          .clamp(112.0, 168.0)
          .toDouble();
      // 长按快进收尾：拖动过就按横屏 _onHorizontalDragEnd 落盘进度，
      // 没拖动就是普通长按倍速，松手恢复原速。Cancel 同 End，防止倍速卡住。
      void endLongPress() {
        final player = controller.plPlayerController;
        // 预览窗只属于这一轮长按：松手或手势取消都立刻收掉，不等 seek 落盘。
        if (controller.isLongPressSeeking) {
          controller.isLongPressSeeking = false;
          if (player.seekToPos case final seekToPos?) {
            feedBack();
            player
              ..hidePreview()
              ..position.value = seekToPos.inSeconds
              ..seekTo(seekToPos)
              ..seekToPos = null
              ..onSeekEnd();
          } else {
            player
              ..hidePreview()
              ..position.value =
                  player.videoPlayerController?.state.position.inSeconds ?? 0
              ..onSeekEnd();
          }
        } else {
          player.hidePreview();
          controller.setLongPressSpeed(false);
        }
      }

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
        // 长按倍速：直接借用横屏播放器那套状态机，松手自己恢复
        onLongPressStart: (_) {
          if (!active) return;
          feedBack();
          // 先清掉可能残留的上一轮预览，再开始这一轮。
          controller.plPlayerController.hidePreview();
          controller.isLongPressSeeking = false;
          controller.setLongPressSpeed(true);
          // 预热雪碧图：进长按就拉接口 + 解码子图，拖动时预览窗才有图可显
          controller.plPlayerController.prewarmSeekPreview();
        },
        // 按住后横向拖动＝快进（复用横屏 seek 状态机）；竖向或没动＝仍是倍速
        onLongPressMoveUpdate: (details) {
          if (!active) return;
          final Offset origin = details.offsetFromOrigin;
          final dx = origin.dx.abs();
          final dy = origin.dy.abs();
          final player = controller.plPlayerController;
          if (!controller.isLongPressSeeking) {
            // 未激活时先过阈值：48px 或横向位移达纵向 2 倍才进 seek，
            // 防止长按倍速时手指轻微漂移就误进快进（用户反馈太灵敏）
            if (dx < 48 || dx < 2 * dy) {
              return;
            }
            controller.isLongPressSeeking = true;
            // 记下切入这一刻的进度，之后每帧都只按「相对切入点的总位移」算一次。
            // 旧写法以 seekToPos（上一帧的目标进度）为基准反复累加同一段位移，
            // 手指动一点、帧数一多，进度就被积分成好几倍——这才是太灵敏的根因。
            final curPos = player.positionInMilliseconds > 0
                ? player.positionInMilliseconds
                : player.position.value * 1000;
            controller.longPressSeekBaseDx = origin.dx;
            controller.longPressSeekBaseMs = curPos;
            // 撤掉长按倍速，进入 seek 状态机
            controller.setLongPressSpeed(false);
            player.onSeekStart(curPos ~/ 1000);
          }
          final dragDx = origin.dx - controller.longPressSeekBaseDx;
          final newPos = resolveLongPressSeekMs(
            baseMs: controller.longPressSeekBaseMs,
            dragDx: dragDx,
            viewportWidth: feedSize.width,
            sliderScale: player.sliderScale,
            durationMs: player.durationInMilliseconds,
          );
          final seconds = newPos ~/ 1000;
          player
            ..seekToPos = Duration(milliseconds: newPos)
            ..seekPosition.value = seconds;
          if (!player.isFileSource && player.showSeekPreview) {
            player.updatePreviewIndex(seconds);
          }
        },
        onLongPressEnd: (_) => endLongPress(),
        onLongPressCancel: endLongPress,
        // 双指放大/缩小：单指留给 PageView 翻页，两指才缩放
        onScaleStart: (_) {
          if (!active) return;
          controller.beginZoom();
        },
        onScaleUpdate: (details) {
          if (!active) return;
          controller.updateZoom(
            details.scale,
            pointerCount: details.pointerCount,
          );
        },
        onScaleEnd: (_) {
          if (!active) return;
          controller.endZoom();
        },
        // 竖屏流是一整块画面：视频铺满全屏，进度条 / 信息栏 / 互动栏 /
        // 底部栏全部「浮」在画面上（平面叠），不是先把视频挤到上面去
        // （上下叠）。单击让这些浮层整体淡出，只剩画面本身。
        child: Stack(
          fit: StackFit.expand,
          children: [
            _videoLayer(video, active),
            // 浮层显隐单独订阅：单击切换时只重建遮罩和浮层，视频层/弹幕/播放器不重建
            Obx(() {
              final visible = controller.overlayVisible.value;
              return Stack(
                fit: StackFit.expand,
                children: [
                  // 上下两条渐变：白字压在亮画面上也看得清
                  if (visible) const IgnorePointer(child: _Scrim()),
                  AnimatedOpacity(
                    duration: const Duration(milliseconds: 180),
                    curve: Curves.easeOut,
                    opacity: visible ? 1 : 0,
                    child: IgnorePointer(
                      ignoring: !visible || !active,
                      child: Align(
                        alignment: Alignment.bottomCenter,
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Row(
                              crossAxisAlignment: CrossAxisAlignment.end,
                              children: [
                                Expanded(
                                  child: _BottomInfo(
                                    controller: controller,
                                    video: video,
                                    active: active,
                                    isEnd: isEnd,
                                    seasonMode: controller.isSeasonMode,
                                    seasonTitle: controller.isSeasonMode
                                        ? controller.seasonTitle
                                        : (video.hasSeason
                                              ? video.seasonDisplayTitle
                                              : null),
                                    seasonIndex: controller.isSeasonMode
                                        ? index + 1
                                        : (video.hasSeason
                                              ? video.seasonPosition + 1
                                              : 0),
                                    seasonCount: controller.isSeasonMode
                                        ? controller.videos.length
                                        : (video.hasSeason
                                              ? video.seasonEpisodes.length
                                              : 0),
                                  ),
                                ),
                                Padding(
                                  padding: const EdgeInsets.only(
                                    right: 6,
                                    bottom: 4,
                                  ),
                                  child: _ActionRail(
                                    controller: controller,
                                    video: video,
                                    active: active,
                                    liked: liked,
                                    coinNum: coinNum,
                                    hasFav: hasFav,
                                  ),
                                ),
                              ],
                            ),
                            // 进度条 / 高能条贴着发弹幕框上沿：在「xx播放 · xx弹幕」底下，
                            // 不再浮到信息栏上面去
                            _ControlBar(
                              controller: controller,
                              active: active,
                            ),
                            _BottomBar(
                              controller: controller,
                              video: video,
                              active: active,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ],
              );
            }),
            // 长按快进的帧预览小窗（复用横屏组件）：锚在底部进度条上方，
            // 高度由父级指定，不再沿用横屏的小尺寸。
            // 只有雪碧图与帧序号都就绪才出现：加载期间不显示转圈占位。
            // _FeedItemPage 是 StatelessWidget 没有 mounted，预览只在手势期间可见，
            // 传 () => true 安全。
            if (!controller.plPlayerController.isLive &&
                controller.plPlayerController.showSeekPreview)
              Positioned.fill(
                child: Padding(
                  padding: EdgeInsets.only(bottom: previewBottom),
                  child: Obx(() {
                    final player = controller.plPlayerController;
                    if (!player.showPreview.value ||
                        player.videoShot?.dataOrNull == null ||
                        player.previewIndex.value == null) {
                      return const SizedBox.shrink();
                    }
                    return buildSeekPreviewWidget(
                      player,
                      feedSize.width,
                      feedSize.height - previewBottom,
                      () => true,
                      previewHeight: previewHeight,
                      previewAlignment: Alignment.bottomCenter,
                    );
                  }),
                ),
              ),
            _zoomBadge(context),
          ],
        ),
      );
    });
  }

  /// 视频层：铺满整屏，画面自己居中留黑边（contain）。
  /// 双指放大只放大画面本身：弹幕和缓冲/暂停/错误浮层都留在缩放层外面，
  /// 否则弹幕会跟着一起放大、字号糊成一片。
  Widget _videoLayer(FeedVideo video, bool active) {
    return ClipRect(
      child: Stack(
        fit: StackFit.expand,
        children: [
          Obx(() {
            final zoom = controller.zoomScale.value;
            return Transform.scale(
              scale: zoom,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  _cover(video),
                  // 播放器还没切到这条视频时先留封面，
                  // 别让上一条的画面顶着
                  if (active && controller.isPlayerOnVideo(index))
                    _playerLayer(),
                ],
              ),
            );
          }),
          // 弹幕按整屏尺寸排轨道，但不吃缩放
          if (active)
            LayoutBuilder(
              builder: (context, box) {
                // 顶部让出状态栏（刘海/挖孔机型的 viewPadding.top），
                // 弹幕整体下移，不压在时间、信号这些系统图标底下
                final topInset = MediaQuery.viewPaddingOf(context).top;
                if (topInset <= 0) {
                  return _danmakuLayer(context, video, box.biggest);
                }
                return Padding(
                  padding: EdgeInsets.only(top: topInset),
                  child: _danmakuLayer(
                    context,
                    video,
                    Size(box.maxWidth, box.maxHeight - topInset),
                  ),
                );
              },
            ),
          if (active) _bufferingIndicator(),
          if (active) _pausedIndicator(),
          if (active) _errorOverlay(),
        ],
      ),
    );
  }

  /// 放大后的角标：贴左侧，避开顶部按钮和底部信息栏
  Widget _zoomBadge(BuildContext context) {
    return Obx(() {
      final zoom = controller.zoomScale.value;
      if (zoom <= 1.01) return const SizedBox.shrink();
      return Align(
        alignment: Alignment.topLeft,
        child: Padding(
          padding: EdgeInsets.only(
            left: 12,
            top: MediaQuery.viewPaddingOf(context).top + 52,
          ),
          child: GestureDetector(
            onTap: () {
              feedBack();
              controller.resetZoom();
            },
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              decoration: BoxDecoration(
                color: Colors.black54,
                borderRadius: BorderRadius.circular(10),
              ),
              child: Text(
                '×${zoom.toStringAsFixed(1)} · 点此恢复',
                style: const TextStyle(fontSize: 10, color: Colors.white70),
              ),
            ),
          ),
        ),
      );
    });
  }

  Widget _cover(FeedVideo video) {
    // 之前传 double.infinity，cacheSize 只能返回 null，整张原图按原始分辨率解码，
    // 全屏封面 + 相邻页常驻会吃掉大量内存和 GPU 带宽。按实际布局尺寸限制解码尺寸。
    return LayoutBuilder(
      builder: (context, constraints) {
        final media = MediaQuery.sizeOf(context);
        final width = constraints.maxWidth.isFinite && constraints.maxWidth > 0
            ? constraints.maxWidth
            : media.width;
        final height =
            constraints.maxHeight.isFinite && constraints.maxHeight > 0
            ? constraints.maxHeight
            : media.height;
        return ColoredBox(
          color: Colors.black,
          child: NetworkImgLayer(
            src: video.cover,
            width: width,
            height: height,
            // 视频层铺满整屏，横屏视频本来就会上下留黑边：cover 会切掉画面，
            // 用整幅显示，浮层压在黑边和画面上都好看
            fit: BoxFit.contain,
          ),
        );
      },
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

  Widget _danmakuLayer(BuildContext context, FeedVideo video, Size size) {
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
          // 视频层铺满整屏，弹幕轨道按整屏尺寸排
          size: size,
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
              Icons.play_arrow,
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
        // 往上挪一点：底部现在压着信息栏和互动栏
        alignment: const Alignment(0, 0.15),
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

/// 上下两条渐变遮罩：视频铺满整屏后，顶栏和底部信息栏直接压在画面上，
/// 靠它保证白字在亮画面上也看得清，同时不挡手势（整块忽略指针）。
class _Scrim extends StatelessWidget {
  const _Scrim();

  @override
  Widget build(BuildContext context) {
    return const DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          // 顶栏、中间透明、底部信息栏三段：中间留干净画面
          colors: [
            Color(0x8C000000),
            Color(0x00000000),
            Color(0x00000000),
            Color(0xB3000000),
          ],
          stops: [0, 0.16, 0.42, 1],
        ),
      ),
    );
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
          final ratio =
              videoFit.aspectRatio ?? (player.isVertical ? 9 / 16 : 16 / 9);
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
    // 和横屏播放器互动按钮同一套：FontAwesome 线性/实心图标 + 主题强调色
    final accent = verticalFeedAccent(context);
    return IgnorePointer(
      ignoring: !active,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          _RailButton(
            icon: liked
                ? FontAwesomeIcons.solidThumbsUp
                : FontAwesomeIcons.thumbsUp,
            color: liked ? accent : Colors.white,
            label: _formatCount(video.likeCount),
            onTap: controller.onLike,
          ),
          // 评论跟在点赞下面，和竖屏播放页的排法一致
          _RailButton(
            // 横屏「发弹幕」入口同款图标
            icon: Icons.comment_outlined,
            // 评论数跟点开的评论列表同源（详情 stat.reply），
            // 别再拿弹幕数顶上去，两边看着对不上
            label: video.replyCount == null
                ? '评论'
                : _formatCount(video.replyCount),
            onTap: () => _openReply(context, video),
          ),
          // 投币/收藏：弹的是横屏视频页同一个面板，不再跳回视频页
          _RailButton(
            icon: FontAwesomeIcons.b,
            color: coinNum > 0 ? accent : Colors.white,
            // 显示的是这条视频的投币总数（不足一万带「个」，过万折算成「万」）；
            // 自己投过币由图标高亮成主题强调色体现，和横屏 ActionItem 一致。
            label: video.coinLabel,
            onTap: controller.actionCoin,
          ),
          _RailButton(
            icon: hasFav ? FontAwesomeIcons.solidStar : FontAwesomeIcons.star,
            color: hasFav ? accent : Colors.white,
            semanticLabel: hasFav ? '已收藏' : '收藏',
            onTap: () => controller.actionFav(context),
            onLongPress: () => controller.actionFav(context, isLongPress: true),
          ),
          _RailButton(
            icon: FontAwesomeIcons.shareFromSquare,
            semanticLabel: '分享',
            onTap: controller.onShare,
          ),
          // 稍后再看：和横屏播放页同一个接口；已加入时实心图标 + 主题色高亮
          _RailButton(
            icon: video.isLater
                ? Icons.watch_later
                : Icons.watch_later_outlined,
            color: video.isLater ? accent : Colors.white,
            semanticLabel: video.isLater ? '移出稍后再看' : '稍后再看',
            onTap: controller.toggleLater,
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
}

class _RailButton extends StatelessWidget {
  const _RailButton({
    required this.icon,
    this.label,
    this.semanticLabel,
    required this.onTap,
    this.onLongPress,
    this.color = Colors.white,
  });

  final IconData icon;
  /// 图标下方的文字；收藏/分享/稍后再看只显示图标，不传即可。
  final String? label;

  /// 仅用于无障碍朗读，不显示在界面上。
  final String? semanticLabel;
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
              semanticLabel: semanticLabel,
              shadows: const [Shadow(blurRadius: 6, color: Colors.black54)],
            ),
            if (label != null) ...[
              const SizedBox(height: 2),
              Text(
                label!,
                style: const TextStyle(
                  fontSize: 11,
                  color: Colors.white,
                  shadows: [Shadow(blurRadius: 4, color: Colors.black54)],
                ),
              ),
            ],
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
    required this.seasonMode,
    this.seasonTitle,
    this.seasonIndex = 0,
    this.seasonCount = 0,
  });

  final VerticalFeedController controller;
  final FeedVideo video;
  final bool active;
  final bool isEnd;

  /// 是否已经进入合集播放列表模式（只有用户选了某一集后才是 true）
  final bool seasonMode;

  /// 非空表示正在 UP 合集（剧集）模式里上下滑
  final String? seasonTitle;
  final int seasonIndex;
  final int seasonCount;

  @override
  Widget build(BuildContext context) {
    final accent = verticalFeedAccent(context);
    return IgnorePointer(
      ignoring: !active,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 0, 8, 6),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // UP 行：头像 + 昵称 + 关注按钮，和播放页信息栏是同一套
            Row(
              children: [
                _upAvatar(),
                const SizedBox(width: 8),
                // 用 Flexible 而不是 Expanded：昵称占满剩余宽度会把关注按钮
                // 顶到最右边，这里让按钮紧挨昵称，昵称过长时自身省略
                Flexible(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        video.upName ?? 'UP主',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 13,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                      // 当前 UP 主的粉丝数：资料回来前不占位，避免先显示 0 再跳变
                      if (video.upFollower != null)
                        Padding(
                          padding: const EdgeInsets.only(top: 1),
                          child: Text(
                            video.followerLabel,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: Colors.white70,
                              fontSize: 11,
                              height: 1.2,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                GestureDetector(
                  onTap: () {
                    feedBack();
                    controller.onFollow();
                  },
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 5,
                    ),
                    decoration: BoxDecoration(
                      color: video.isFollowed
                          ? Colors.white24
                          : accent,
                      borderRadius: BorderRadius.circular(14),
                    ),
                    child: Text(
                      video.isFollowed ? '已关注' : '关注',
                      style: TextStyle(
                        color: video.isFollowed
                            ? Colors.white
                            : verticalFeedOnAccent(accent),
                        fontSize: 12,
                      ),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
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
            if (seasonTitle != null) ...[
              const SizedBox(height: 4),
              // 合集入口：推荐流里只有当前视频属于某个合集才出现；点开弹出
              // 剧集列表，选了某一集才真正进入合集播放列表。已在合集里时
              // 点它还能换集或退出合集回到推荐流。
              GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () {
                  feedBack();
                  controller.openSeasonSheet(context);
                },
                child: Container(
                  padding: const EdgeInsets.fromLTRB(8, 4, 4, 4),
                  decoration: BoxDecoration(
                    color: Colors.white12,
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.video_collection_outlined,
                        size: 13,
                        color: accent,
                      ),
                      const SizedBox(width: 4),
                      Flexible(
                        child: Text(
                          seasonMode
                              ? '合集 · $seasonTitle · $seasonIndex/$seasonCount'
                              : '合集 · $seasonTitle · 共$seasonCount集',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 11,
                            color: Colors.white70,
                          ),
                        ),
                      ),
                      const Icon(
                        Icons.chevron_right,
                        size: 15,
                        color: Colors.white54,
                      ),
                    ],
                  ),
                ),
              ),
            ],
            const SizedBox(height: 6),
            Row(
              children: [
                const Icon(
                  Icons.play_arrow,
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
                  CustomIcons.dm_on,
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
                if (video.isVertical == true) ...[
                  const SizedBox(width: 10),
                  const Text(
                    '竖屏 · 上下滑动切换',
                    style: TextStyle(fontSize: 10, color: Colors.white38),
                  ),
                ],
              ],
            ),
            if (isEnd) ...[
              const SizedBox(height: 6),
              Text(
                seasonMode ? '已到合集最后一个视频 · 可上下滑动回看' : '没有更多推荐了 · 右上角更多里可换一批',
                style: const TextStyle(fontSize: 11, color: Colors.white38),
              ),
            ],
          ],
        ),
      ),
    );
  }

  /// UP 头像：有真头像就显示，没有就退回首字母；点了进 UP 空间。
  /// 个人/机构认证在右下角叠闪电徽章，与横屏播放页的认证标记同一套颜色。
  Widget _upAvatar() {
    final badge = video.upBadgeType;
    return GestureDetector(
      onTap: () {
        feedBack();
        controller.toUpSpace();
      },
      child: SizedBox.square(
        dimension: 36,
        child: Stack(
          clipBehavior: Clip.none,
          children: [
            Container(
              width: 36,
              height: 36,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                border: Border.all(color: Colors.white70, width: 1),
              ),
              clipBehavior: Clip.antiAlias,
              child: video.upAvatar == null
                  ? ColoredBox(
                      color: const Color(0xFF555555),
                      child: Center(
                        child: Text(
                          _upInitial(video),
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 15,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    )
                  : NetworkImgLayer(
                      type: .avatar,
                      width: 36,
                      height: 36,
                      src: video.upAvatar,
                    ),
            ),
            if (badge != BadgeType.none)
              Positioned(
                right: -3,
                bottom: -3,
                child: Container(
                  width: 16,
                  height: 16,
                  decoration: BoxDecoration(
                    color: const Color(0xE6222222),
                    shape: BoxShape.circle,
                    border: Border.all(color: Colors.white54, width: 0.6),
                  ),
                  child: Icon(
                    Icons.offline_bolt,
                    size: 12,
                    color: badge.color,
                    semanticLabel: badge.desc,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// 视频下沿那条：播放/暂停 + 当前时间 / 总时长，下面是全宽细进度条
class _ControlBar extends StatelessWidget {
  const _ControlBar({required this.controller, required this.active});

  final VerticalFeedController controller;
  final bool active;

  @override
  Widget build(BuildContext context) {
    final player = controller.plPlayerController;
    final accent = verticalFeedAccent(context);
    return Obx(() {
      // position/duration 都是秒，统一换成毫秒再格式化
      final position = player.position.value * 1000;
      final duration = player.duration.value * 1000;
      final playing = player.playerStatus.isPlaying;
      final speeding = player.longPressStatus.value;
      return Padding(
        // 竖向只留一点空，水平不缩：进度条、高能条要通栏铺到屏幕两边
        padding: const EdgeInsets.only(top: 2),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                // 这一行（播放/暂停 + 时间）仍然内缩，只有进度条通栏
                const SizedBox(width: 12),
                GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () {
                    if (!active) return;
                    feedBack();
                    controller.togglePlay();
                  },
                  child: Icon(
                    playing ? Icons.pause : Icons.play_arrow,
                    size: 20,
                    color: Colors.white,
                  ),
                ),
                const SizedBox(width: 6),
                Text(
                  '${_formatDuration(position)} / ${_formatDuration(duration)}',
                  style: const TextStyle(fontSize: 12, color: Colors.white),
                ),
                if (speeding) ...[
                  const SizedBox(width: 6),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 1,
                    ),
                    decoration: BoxDecoration(
                      color: accent.withValues(alpha: 0.2),
                      borderRadius: BorderRadius.circular(4),
                    ),
                    child: Text(
                      '长按倍速中',
                      style: TextStyle(
                        fontSize: 10,
                        color: accent,
                      ),
                    ),
                  ),
                ],
                const Spacer(),
                const SizedBox(width: 12),
              ],
            ),
            const SizedBox(height: 4),
            if (active) _FeedProgressBar(controller: controller),
          ],
        ),
      );
    });
  }
}

/// 底部操作栏：发弹幕（输入框最右边带弹幕开关）+ 退出竖屏，动作全走控制器里现成的方法
class _BottomBar extends StatelessWidget {
  const _BottomBar({
    required this.controller,
    required this.video,
    required this.active,
  });

  final VerticalFeedController controller;
  final FeedVideo video;
  final bool active;

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 4, 6, 6),
        child: Row(
          children: [
            Expanded(
              // 整条输入框都可点：点哪都唤起发弹幕面板，
              // 只有最右边的弹幕开关把它拦下来自己处理
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () {
                  if (!active) return;
                  feedBack();
                  controller.openDanmakuInput(context);
                },
                child: Container(
                  height: 34,
                  decoration: BoxDecoration(
                    color: Colors.white12,
                    borderRadius: BorderRadius.circular(17),
                  ),
                  child: Row(
                    children: [
                      const SizedBox(width: 12),
                      const Icon(
                        Icons.comment_outlined,
                        size: 17,
                        color: Colors.white38,
                      ),
                      const SizedBox(width: 6),
                      const Expanded(
                        child: Text(
                          '发弹幕',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13,
                            color: Colors.white38,
                          ),
                        ),
                      ),
                      // 分隔线 + 弹幕开关一起贴在输入框最右边
                      Container(
                        width: 0.5,
                        height: 16,
                        color: Colors.white24,
                      ),
                      Obx(
                        () => _DanmakuToggle(
                          on: controller
                              .plPlayerController
                              .enableShowDanmaku
                              .value,
                          onTap: () {
                            feedBack();
                            controller.toggleDanmaku();
                          },
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            const SizedBox(width: 4),
            // 应用内画中画：当前这条收进可拖动的小窗，不打断播放
            _BottomIcon(
              icon: Icons.picture_in_picture_alt_outlined,
              semanticLabel: '画中画',
              onTap: () {
                feedBack();
                controller.enterAppPip();
              },
            ),
            // 最右下角：退出竖屏并回到视频详情页按当前进度继续播放
            _BottomIcon(
              icon: Icons.fullscreen_exit,
              semanticLabel: '退出竖屏',
              onTap: () {
                feedBack();
                controller.exitVertical();
              },
            ),
          ],
        ),
      ),
    );
  }
}

/// 发弹幕输入框最右边的弹幕开关：图标 + 底部小圆点表示当前开关状态
class _DanmakuToggle extends StatelessWidget {
  const _DanmakuToggle({required this.on, required this.onTap});

  final bool on;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    // 和横屏播放器右上角的弹幕开关同一套 CustomIcons：开/关看图标本身，
    // 不再另加粉色圆点。
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: SizedBox(
        height: 34,
        child: Padding(
          padding: const EdgeInsets.only(left: 8, right: 12),
          child: Center(
            child: Icon(
              on ? CustomIcons.dm_on : CustomIcons.dm_off,
              size: 20,
              color: Colors.white,
              semanticLabel: on ? '关闭弹幕' : '开启弹幕',
            ),
          ),
        ),
      ),
    );
  }
}

class _BottomIcon extends StatelessWidget {
  const _BottomIcon({
    required this.icon,
    required this.semanticLabel,
    required this.onTap,
  });

  final IconData icon;
  /// 仅用于无障碍朗读，不显示在界面上。
  final String semanticLabel;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    const color = Colors.white;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: SizedBox(
        width: 52,
        height: 40,
        child: Icon(icon, size: 20, color: color, semanticLabel: semanticLabel),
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
    // 复用播放页那条进度条：进度、缓冲、分段、看点、高能条同一份代码。
    // 它内部自己套了 Obx 读进度，外面再包一层就是每 250ms 重建一次整条，
    // 而且外面这层若一个 Rx 都不读，GetX 还会抛 improper use of a GetX。
    // 时间显示只在 _ControlBar 顶部那行，这里不要再重复一遍。
    return PlPlayerProgressBar(
      controller: player,
      dmTrend: controller.dmTrend,
      // 赞助片段进度条与横屏共用同一份分段数据源，由 BlockMixin 维护
      segments: controller.segmentProgressList,
      interactive: true,
      barHeight: 4,
      thumbRadius: 5,
      // 主色与横屏底部控制栏的进度条同源：亮色 inversePrimary / 暗色 primary
      color: verticalFeedAccent(context),
    );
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
