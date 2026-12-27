import 'package:PiliPlus/pages/vertical_feed/controller.dart';
import 'package:PiliPlus/pages/vertical_feed/feed_style.dart';
import 'package:PiliPlus/plugin/pl_player/models/video_fit_type.dart';
import 'package:PiliPlus/utils/feed_back.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 竖屏设置：画质、倍速、画面比例、换一批。
/// 弹幕开关不在这里——底部操作栏已经有一个常驻的，两处重复反而容易点错。
/// 面板跟着竖屏流走深色，避免弹出一块亮色底晃眼。
class VerticalFeedSettingsSheet extends StatelessWidget {
  const VerticalFeedSettingsSheet({super.key, required this.controller});

  final VerticalFeedController controller;

  @override
  Widget build(BuildContext context) {
    final theme = verticalFeedSheetTheme(context);
    final accent = theme.colorScheme.primary;
    return Theme(
      data: theme,
      child: Container(
        decoration: const BoxDecoration(
          color: Color(0xFF1C1C1F),
          borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
        ),
        padding: EdgeInsets.only(
          bottom: MediaQuery.viewPaddingOf(context).bottom + 8,
        ),
        child: SafeArea(
          top: false,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Padding(
                padding: EdgeInsets.fromLTRB(20, 16, 20, 4),
                child: Text(
                  '竖屏设置',
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                    color: Colors.white,
                  ),
                ),
              ),
              const Padding(
                padding: EdgeInsets.fromLTRB(20, 12, 20, 2),
                child: Text(
                  '画质',
                  style: TextStyle(fontSize: 12, color: Colors.white54),
                ),
              ),
              _qualityList(accent),
              _speedSection(accent),
              const Divider(height: 1, indent: 20, endIndent: 20),
              _fitSection(accent),
              // 合集剧集模式下列表是固定的，换一批推荐只属于推荐流
              if (!controller.isSeasonMode)
                ListTile(
                  dense: true,
                  contentPadding: const EdgeInsets.symmetric(horizontal: 20),
                  leading: const Icon(Icons.refresh, size: 20),
                  title: const Text('换一批推荐', style: TextStyle(fontSize: 14)),
                  onTap: () {
                    Get.back();
                    controller.onRefresh();
                  },
                ),
            ],
          ),
        ),
      ),
    );
  }

  /// 倍速：和横屏播放器同一个 speedList、同一个调速入口
  Widget _speedSection(Color accent) {
    final player = controller.plPlayerController;
    return Obx(() {
      final current = player.playbackSpeed;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Padding(
            padding: EdgeInsets.fromLTRB(20, 12, 20, 2),
            child: Text(
              '倍速',
              style: TextStyle(fontSize: 12, color: Colors.white54),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 4, 20, 4),
            child: Wrap(
              spacing: 8,
              runSpacing: 8,
              children: player.speedList.map((speed) {
                final isCurrent = (speed - current).abs() < 0.01;
                return _chip(
                  accent,
                  '${speed}X',
                  isCurrent,
                  () => player.setManualPlaybackSpeed(speed),
                );
              }).toList(),
            ),
          ),
        ],
      );
    });
  }

  /// 画面比例：照搬横屏那份 VideoFitType 列表和 toggleVideoFit
  Widget _fitSection(Color accent) {
    final player = controller.plPlayerController;
    return Obx(() {
      final current = player.videoFit.value;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Padding(
            padding: EdgeInsets.fromLTRB(20, 12, 20, 2),
            child: Text(
              '画面比例',
              style: TextStyle(fontSize: 12, color: Colors.white54),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 4, 20, 8),
            child: Wrap(
              spacing: 8,
              runSpacing: 8,
              children: VideoFitType.values
                  .map(
                    (fit) => _chip(
                      accent,
                      fit.desc,
                      fit == current,
                      () => player.toggleVideoFit(fit),
                    ),
                  )
                  .toList(),
            ),
          ),
        ],
      );
    });
  }

  Widget _chip(
    Color accent,
    String label,
    bool selected,
    VoidCallback onTap,
  ) {
    return GestureDetector(
      onTap: () {
        feedBack();
        onTap();
      },
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        decoration: BoxDecoration(
          color: selected ? accent.withValues(alpha: 0.2) : Colors.white10,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
            color: selected ? accent : Colors.transparent,
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 12,
            color: selected ? accent : Colors.white70,
          ),
        ),
      ),
    );
  }

  Widget _qualityList(Color accent) {
    return Obx(() {
      final formats = controller.formats;
      if (formats.isEmpty) {
        return const Padding(
          padding: EdgeInsets.fromLTRB(20, 4, 20, 8),
          child: Text(
            '画质信息尚未就绪',
            style: TextStyle(fontSize: 13, color: Colors.white38),
          ),
        );
      }
      final current = controller.currentQa.value;
      final available = controller.availableQa.value;
      return ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 264),
        child: ListView.builder(
          shrinkWrap: true,
          padding: EdgeInsets.zero,
          itemCount: formats.length,
          itemBuilder: (context, index) {
            final item = formats[index];
            final qn = item.quality ?? 0;
            final isCurrent = qn == current;
            final enabled = available.contains(qn) && !isCurrent;
            return ListTile(
              dense: true,
              contentPadding: const EdgeInsets.symmetric(horizontal: 20),
              onTap: enabled
                  ? () {
                      Get.back();
                      controller.selectQuality(qn);
                    }
                  : null,
              title: Text(
                item.newDesc ?? item.displayDesc ?? qn.toString(),
                style: TextStyle(
                  fontSize: 14,
                  color: isCurrent
                      ? accent
                      : enabled
                      ? Colors.white
                      : Colors.white24,
                ),
              ),
              trailing: isCurrent
                  ? Icon(
                      Icons.check,
                      size: 18,
                      color: accent,
                    )
                  : null,
            );
          },
        ),
      );
    });
  }
}
