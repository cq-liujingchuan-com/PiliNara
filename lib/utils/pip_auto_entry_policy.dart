/// 自动应用内小窗的入口判断。
///
/// 竖屏流会接管视频详情页正在用的同一个播放器继续播放，进入它并不是把视频
/// 收进小窗。只有用户明确点「画中画」（manual）才允许在小窗里继续播放。
bool shouldSuppressAutoInAppPip({
  required String currentRoute,
  required bool manual,
  required bool enteringVerticalFeed,
}) {
  if (manual) return false;
  // 路由名兜底：即使页面观察者回调早于 GetX 更新 currentRoute，
  // 或者竖屏由别处进入，也不会误触发自动小窗。
  return enteringVerticalFeed || currentRoute == '/verticalFeed';
}
