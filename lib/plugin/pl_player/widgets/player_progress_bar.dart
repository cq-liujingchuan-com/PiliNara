import 'package:PiliPlus/common/widgets/progress_bar/audio_video_progress_bar.dart';
import 'package:PiliPlus/common/widgets/progress_bar/segment_progress_bar.dart';
import 'package:PiliPlus/pages/video/controller.dart';
import 'package:PiliPlus/plugin/pl_player/controller.dart';
import 'package:PiliPlus/plugin/pl_player/view/view.dart' show buildDmChartRaw;
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 播放器进度条：进度 + 缓冲 + 分段 + 看点 + 高能进度条。
///
/// 常规视频页（PlPlayerView）与竖屏流共用这一份绘制，避免两边各画一条、
/// 竖屏流少了高能条/分段条。参数只决定能不能点拖 seek，以及数据从哪来：
/// 有 [videoDetailController] 时用它的分段/看点/高能数据；竖屏流自己按
/// 当前分P算出 [dmTrend] 传进来。
class PlPlayerProgressBar extends StatelessWidget {
  const PlPlayerProgressBar({
    super.key,
    required this.controller,
    this.videoDetailController,
    this.segments,
    this.dmTrend,
    this.interactive = false,
    this.barHeight = 3.5,
    this.thumbRadius = 2.5,
    this.baseBarColor = const Color(0x33FFFFFF),
    this.overlayOffset = 0,
    this.color,
    this.showDmChart = true,
  });

  final PlPlayerController controller;

  /// 常规视频页传入：提供分段进度、看点、高能条与它们的开关状态
  final VideoDetailController? videoDetailController;

  /// 不依赖视频详情页的分段数据（如竖屏流复用 BlockMixin 算出的赞助片段）。
  /// 传了它就不再从 [videoDetailController] 取分段，看点/高能条逻辑不变。
  final List<Segment>? segments;

  /// 拿不到 [videoDetailController] 的页面（竖屏流）自己算的高能数据
  final List<double>? dmTrend;

  /// 是否允许点按/拖动 seek；视频页的常驻细条不接管手势，保持 false
  final bool interactive;

  final double barHeight;
  final double thumbRadius;
  final Color baseBarColor;

  /// 叠加元素（分段/看点/高能条）相对进度条底部的额外偏移
  final double overlayOffset;

  final Color? color;
  final bool showDmChart;

  void _onDragStart(ThumbDragDetails details) {
    controller.onSeekStart(details.seconds);
  }

  void _onDragUpdate(ThumbDragDetails details) {
    controller.seekPosition.value = details.seconds;
  }

  void _onSeek(int milliseconds) {
    controller
      ..position.value = milliseconds ~/ 1000
      ..onSeekEnd()
      ..seekTo(Duration(milliseconds: milliseconds));
  }

  @override
  Widget build(BuildContext context) {
    final primary = color ?? ColorScheme.of(context).primary;
    final overlayBottom = barHeight / 2 + overlayOffset;
    return Obx(() {
      final detail = videoDetailController;
      final segments = this.segments ?? detail?.segmentProgressList;
      final viewPoints = detail?.viewPointList;
      final expandViewPoints = detail?.showVP.value ?? false;
      final trend = dmTrend ?? detail?.dmTrend.value?.dataOrNull;
      final showChart =
          showDmChart &&
          controller.showDmChart &&
          trend != null &&
          trend.isNotEmpty &&
          (detail == null || detail.showDmTrendChart.value);
      final duration = controller.duration.value;
      return Stack(
        clipBehavior: Clip.none,
        alignment: Alignment.bottomCenter,
        children: [
          ProgressBar(
            progress: controller.progress,
            buffered: controller.buffered.value,
            total: duration,
            progressBarColor: primary,
            baseBarColor: baseBarColor,
            bufferedBarColor: primary.withValues(alpha: 0.4),
            thumbColor: primary,
            thumbGlowColor: primary.withAlpha(80),
            barHeight: barHeight,
            thumbRadius: thumbRadius,
            onDragStart: interactive ? _onDragStart : null,
            onDragUpdate: interactive ? _onDragUpdate : null,
            onSeek: interactive ? _onSeek : null,
          ),
          if (controller.enableBlock &&
              segments != null &&
              segments.isNotEmpty)
            Positioned(
              left: 0,
              right: 0,
              bottom: overlayBottom,
              child: SegmentProgressBar(segments: segments),
            ),
          if (controller.showViewPoints &&
              viewPoints != null &&
              viewPoints.isNotEmpty)
            if (!expandViewPoints)
              Positioned(
                left: 0,
                right: 0,
                bottom: overlayBottom,
                child: ViewPointDividerBar(
                  segments: viewPoints,
                  progress: duration > 0
                      ? controller.position.value / duration
                      : 0.0,
                ),
              )
            else
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: ViewPointSegmentProgressBar(
                  segments: viewPoints,
                  onSeek: interactive ? controller.seekTo : null,
                ),
              ),
          if (showChart)
            buildDmChartRaw(
              color: primary,
              dmTrend: trend,
              offset: overlayOffset,
              fixedLayoutHeight: true,
              shiftForViewPoints:
                  expandViewPoints &&
                  viewPoints != null &&
                  viewPoints.isNotEmpty,
            ),
        ],
      );
    });
  }
}
