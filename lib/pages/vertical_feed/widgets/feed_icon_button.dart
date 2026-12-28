import 'package:PiliPlus/plugin/pl_player/widgets/player_control_metrics.dart';
import 'package:PiliPlus/utils/feed_back.dart';
import 'package:material_ui/material_ui.dart';

/// 竖屏顶栏按钮：占位和图标大小取横屏顶栏同一组常量。
class FeedTopIconButton extends StatelessWidget {
  const FeedTopIconButton({
    super.key,
    required this.icon,
    required this.tooltip,
    required this.onTap,
    this.iconSize = PlayerControlMetrics.headerIcon,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;
  final double iconSize;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: PlayerControlMetrics.headerButtonWidth,
      height: PlayerControlMetrics.headerButtonHeight,
      child: IconButton(
        tooltip: tooltip,
        onPressed: onTap,
        style: const ButtonStyle(
          padding: WidgetStatePropertyAll(EdgeInsets.zero),
        ),
        icon: Icon(
          icon,
          size: iconSize,
          color: Colors.white,
        ),
      ),
    );
  }
}

/// 竖屏右侧操作栏按钮：固定槽位，计数行始终占位，纯图标项与带计数项等距。
class FeedRailIconButton extends StatelessWidget {
  const FeedRailIconButton({
    super.key,
    required this.icon,
    required this.onTap,
    this.label,
    this.semanticLabel,
    this.onLongPress,
    this.color = Colors.white,
  });

  final IconData icon;

  /// 图标下方的计数/文字；收藏、分享等纯图标项不传。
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
      child: SizedBox(
        width: PlayerControlMetrics.railButtonWidth,
        height: PlayerControlMetrics.railItemHeight,
        child: Column(
          mainAxisAlignment: MainAxisAlignment.start,
          children: [
            SizedBox.square(
              dimension: PlayerControlMetrics.actionIconBox,
              child: Icon(
                icon,
                size: PlayerControlMetrics.actionIcon,
                color: color,
                semanticLabel: semanticLabel,
                shadows: const [
                  Shadow(blurRadius: 6, color: Colors.black54),
                ],
              ),
            ),
            const SizedBox(height: PlayerControlMetrics.railLabelGap),
            SizedBox(
              height: PlayerControlMetrics.railLabelLineHeight,
              child: label == null
                  ? null
                  : Center(
                      child: Text(
                        label!,
                        maxLines: 1,
                        overflow: TextOverflow.clip,
                        style: const TextStyle(
                          fontSize: 11,
                          height: 1,
                          color: Colors.white,
                          shadows: [
                            Shadow(blurRadius: 4, color: Colors.black54),
                          ],
                        ),
                      ),
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 竖屏底部图标按钮：占位和图标大小取横屏底部控制栏同一组常量。
class FeedBottomIconButton extends StatelessWidget {
  const FeedBottomIconButton({
    super.key,
    required this.icon,
    required this.semanticLabel,
    required this.onTap,
    this.iconSize = PlayerControlMetrics.bottomIcon,
    this.color = Colors.white,
  });

  final IconData icon;
  final String semanticLabel;
  final VoidCallback onTap;
  final double iconSize;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () {
        feedBack();
        onTap();
      },
      child: SizedBox(
        width: PlayerControlMetrics.bottomButtonWidth,
        height: PlayerControlMetrics.bottomButtonHeight,
        child: Icon(
          icon,
          size: iconSize,
          color: color,
          semanticLabel: semanticLabel,
        ),
      ),
    );
  }
}