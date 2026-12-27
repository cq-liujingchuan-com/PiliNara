import 'package:PiliPlus/pages/vertical_feed/controller.dart';
import 'package:PiliPlus/pages/vertical_feed/models/feed_video.dart';
import 'package:PiliPlus/utils/feed_back.dart';
import 'package:material_ui/material_ui.dart';

/// 竖屏合集剧集选择面板：默认推荐流里点「合集」才弹出，选一集后才进入
/// 合集播放列表。面板跟着竖屏流走深色，避免弹出一块亮底晃眼。
class VerticalFeedSeasonSheet extends StatelessWidget {
  const VerticalFeedSeasonSheet({
    super.key,
    required this.controller,
    required this.title,
    required this.episodes,
    required this.selectedIndex,
    this.showBackToRecommend = false,
  });

  final VerticalFeedController controller;
  final String title;
  final List<FeedVideo> episodes;

  /// 当前正在播的那一集在列表里的下标，用来标记「正在播放」
  final int selectedIndex;

  /// 已经在合集模式里时，面板底部给一个返回推荐流的出口
  final bool showBackToRecommend;

  static final _theme = ThemeData(
    brightness: Brightness.dark,
    colorScheme: const ColorScheme.dark(
      primary: Color(0xFFFB7299),
      secondary: Color(0xFFFB7299),
    ),
  );

  static const _pink = Color(0xFFFB7299);
  static const _panel = Color(0xFF1C1C1F);

  @override
  Widget build(BuildContext context) {
    final screenHeight = MediaQuery.sizeOf(context).height;
    return Theme(
      data: _theme,
      child: Container(
        decoration: const BoxDecoration(
          color: _panel,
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
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 16, 12, 4),
                child: Row(
                  children: [
                    const Icon(
                      Icons.video_collection_outlined,
                      size: 20,
                      color: _pink,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w600,
                          color: Colors.white,
                        ),
                      ),
                    ),
                    IconButton(
                      tooltip: '关闭',
                      visualDensity: VisualDensity.compact,
                      onPressed: () => Navigator.of(context).pop(),
                      icon: const Icon(
                        Icons.close_rounded,
                        size: 20,
                        color: Colors.white70,
                      ),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 10),
                child: Text(
                  '共 ${episodes.length} 集 · 选择一集后进入合集播放列表',
                  style: const TextStyle(fontSize: 12, color: Colors.white54),
                ),
              ),
              const Divider(height: 1, indent: 20, endIndent: 20),
              ConstrainedBox(
                constraints: BoxConstraints(maxHeight: screenHeight * 0.52),
                child: ListView.builder(
                  shrinkWrap: true,
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  itemCount: episodes.length,
                  itemBuilder: (context, index) {
                    final episode = episodes[index];
                    final isCurrent = index == selectedIndex;
                    return _EpisodeTile(
                      episode: episode,
                      index: index,
                      isCurrent: isCurrent,
                      onTap: () {
                        feedBack();
                        Navigator.of(context).pop();
                        controller.selectSeasonEpisode(
                          title: title,
                          episodes: episodes,
                          index: index,
                        );
                      },
                    );
                  },
                ),
              ),
              if (showBackToRecommend) ...[
                const Divider(height: 1, indent: 20, endIndent: 20),
                ListTile(
                  dense: true,
                  contentPadding: const EdgeInsets.symmetric(horizontal: 20),
                  leading: const Icon(
                    Icons.swap_vert_rounded,
                    size: 20,
                    color: Colors.white70,
                  ),
                  title: const Text(
                    '退出合集，继续刷推荐',
                    style: TextStyle(fontSize: 14, color: Colors.white),
                  ),
                  onTap: () {
                    feedBack();
                    Navigator.of(context).pop();
                    controller.exitSeason();
                  },
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _EpisodeTile extends StatelessWidget {
  const _EpisodeTile({
    required this.episode,
    required this.index,
    required this.isCurrent,
    required this.onTap,
  });

  final FeedVideo episode;
  final int index;
  final bool isCurrent;
  final VoidCallback onTap;

  static const _pink = Color(0xFFFB7299);

  String get _durationLabel {
    final seconds = episode.duration;
    if (seconds <= 0) return '';
    final minutes = seconds ~/ 60;
    final rest = seconds % 60;
    final hours = minutes ~/ 60;
    final mm = hours > 0
        ? (minutes % 60).toString().padLeft(2, '0')
        : '$minutes';
    return '${hours > 0 ? '$hours:' : ''}$mm:${rest.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final duration = _durationLabel;
    return ListTile(
      dense: true,
      contentPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 2),
      leading: SizedBox(
        width: 30,
        child: Center(
          child: isCurrent
              ? const Icon(Icons.play_arrow_rounded, size: 20, color: _pink)
              : Text(
                  '${index + 1}',
                  style: const TextStyle(fontSize: 13, color: Colors.white38),
                ),
        ),
      ),
      title: Text(
        episode.title ?? '第 ${index + 1} 集',
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: 14,
          height: 1.3,
          fontWeight: isCurrent ? FontWeight.w600 : FontWeight.w400,
          color: isCurrent ? _pink : Colors.white,
        ),
      ),
      trailing: duration.isEmpty
          ? null
          : Text(
              duration,
              style: const TextStyle(fontSize: 11, color: Colors.white38),
            ),
      onTap: onTap,
    );
  }
}
