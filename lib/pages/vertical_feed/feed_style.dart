import 'package:PiliPlus/utils/extension/theme_ext.dart';
import 'package:material_ui/material_ui.dart';

/// 竖屏画面上的强调色，口径与横屏播放器控件保持一致：
/// 底部控制栏 / ActionItem 在亮色主题取 inversePrimary，暗色主题取 primary。
/// 点赞、投币、收藏、关注、进度条、弹幕开关、面板选中态都用这一份，
/// 不再写死 B 站粉，换主题色时竖屏和横屏一起变。
Color verticalFeedAccent(BuildContext context) {
  final colorScheme = Theme.of(context).colorScheme;
  return colorScheme.isLight ? colorScheme.inversePrimary : colorScheme.primary;
}

/// 竖屏底部面板（合集 / 设置）沿用深色底，避免亮底晃眼；
/// 主色跟随当前主题的竖屏强调色。
ThemeData verticalFeedSheetTheme(BuildContext context) {
  final accent = verticalFeedAccent(context);
  return ThemeData(
    brightness: Brightness.dark,
    colorScheme: ColorScheme.dark(primary: accent, secondary: accent),
  );
}

/// 强调色填充块上的前景色：按背景亮度选黑/白，
/// 亮色主题下 inversePrimary 偏浅时文字仍然清楚。
Color verticalFeedOnAccent(Color accent) =>
    accent.computeLuminance() > 0.5 ? Colors.black : Colors.white;
