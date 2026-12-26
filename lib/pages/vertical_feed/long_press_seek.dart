// 长按横滑快进的进度换算。
//
// 关键点：每帧的目标进度都从「切入快进那一刻的基准进度 + 相对基准点的位移」
// 一次算出来，而不是拿已经累加过的目标进度再加一次相对基准的偏移；
// 后者会让位移被反复累加，手指动一点点进度就飞出去。

/// 竖屏全屏宽度比横屏进度条宽得多，按宽度等比换算后再乘阻尼，
/// 同样滑动距离只走横屏默认换算的 40%。
const double kLongPressSeekDamping = 0.4;

/// [baseMs] 切入快进时的播放进度（毫秒）；[dragDx] 相对切入点的横向位移；
/// [viewportWidth] 竖屏全屏宽度；[sliderScale] 播放器既有的换算系数
/// （相对模式按视频时长、绝对模式按设置的滑动时长）；[durationMs] 视频总时长。
/// 返回值夹在 0 到视频总时长之间。
int resolveLongPressSeekMs({
  required int baseMs,
  required double dragDx,
  required double viewportWidth,
  required num sliderScale,
  required int durationMs,
}) {
  if (durationMs <= 0) return 0;
  if (viewportWidth <= 0) return baseMs.clamp(0, durationMs).toInt();
  final delta = (sliderScale * kLongPressSeekDamping * dragDx / viewportWidth)
      .round();
  return (baseMs + delta).clamp(0, durationMs).toInt();
}
