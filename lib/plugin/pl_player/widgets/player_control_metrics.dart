/// 播放器控制图标的唯一尺寸源：横屏全屏控制层与竖屏流共用。
///
/// 这里只放布局尺寸，不放颜色、文案或业务行为。改图标大小时只改这里，
/// 横屏和竖屏一起生效，避免两边各写一套字面量再次漂移。
abstract final class PlayerControlMetrics {
  // 顶栏：返回、搜索、更多、弹幕开关。
  static const double headerButtonWidth = 42;
  static const double headerButtonHeight = 34;
  static const double headerBackIcon = 15;
  static const double headerIcon = 19;
  static const double headerDanmakuIcon = 20;

  // 互动操作栏：与 ActionItem 的图标盒和字号一致。
  static const double actionButtonWidth = 42;
  static const double actionButtonHeight = 34;
  static const double actionIconBox = 28;
  static const double actionIcon = 18;

  // 底部控制栏。非全屏横屏沿用原来的 35 宽，不跟着全屏变宽。
  static const double bottomButtonWidth = 42;
  static const double bottomCompactButtonWidth = 35;
  static const double bottomButtonHeight = 30;
  static const double bottomIcon = 22;
  static const double bottomFullscreenIcon = 24;

  // 播放/暂停：横屏 PlayOrPauseButton 的按钮格与图标。
  static const double playPauseButtonWidth = 42;
  static const double playPauseButtonHeight = 34;
  static const double playPauseIcon = 20;

  // 底部栏留白：与横屏 BottomControl 一致。
  static const double bottomBarHorizontalPadding = 10;
  static const double bottomBarVerticalPadding = 12;
  static const double progressGap = 7;

  // 竖屏右侧栏：保留点赞/评论/投币计数，所以用固定槽高容纳文字行。
  // 有文字和没文字都用同一个槽位，图标中心等距。
  static const double railButtonWidth = 42;
  static const double railItemHeight = 46;
  static const double railLabelGap = 2;
  static const double railLabelLineHeight = 14;
}