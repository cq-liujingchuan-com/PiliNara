import 'package:PiliPlus/pages/vertical_feed/controller.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 竖屏设置：只放竖屏流里真的用得上的两项——弹幕开关和画质。
/// 面板跟着竖屏流走深色，避免弹出一块亮色底晃眼。
class VerticalFeedSettingsSheet extends StatelessWidget {
  const VerticalFeedSettingsSheet({super.key, required this.controller});

  final VerticalFeedController controller;

  static final _theme = ThemeData(
    brightness: Brightness.dark,
    colorScheme: const ColorScheme.dark(
      primary: Color(0xFFFB7299),
      secondary: Color(0xFFFB7299),
    ),
  );

  @override
  Widget build(BuildContext context) {
    return Theme(
      data: _theme,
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
              _danmakuTile(),
              const Divider(height: 1, indent: 20, endIndent: 20),
              const Padding(
                padding: EdgeInsets.fromLTRB(20, 12, 20, 2),
                child: Text(
                  '画质',
                  style: TextStyle(fontSize: 12, color: Colors.white54),
                ),
              ),
              _qualityList(),
              ListTile(
                dense: true,
                contentPadding: const EdgeInsets.symmetric(horizontal: 20),
                leading: const Icon(Icons.refresh_rounded, size: 20),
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

  Widget _danmakuTile() {
    final player = controller.plPlayerController;
    return Obx(
      () => SwitchListTile(
        dense: true,
        contentPadding: const EdgeInsets.symmetric(horizontal: 20),
        title: const Text('弹幕', style: TextStyle(fontSize: 14)),
        value: player.enableShowDanmaku.value,
        onChanged: (_) => controller.toggleDanmaku(),
      ),
    );
  }

  Widget _qualityList() {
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
                      ? const Color(0xFFFB7299)
                      : enabled
                      ? Colors.white
                      : Colors.white24,
                ),
              ),
              trailing: isCurrent
                  ? const Icon(
                      Icons.check_rounded,
                      size: 18,
                      color: Color(0xFFFB7299),
                    )
                  : null,
            );
          },
        ),
      );
    });
  }
}
