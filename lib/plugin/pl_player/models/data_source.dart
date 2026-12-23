import 'package:PiliPlus/utils/path_utils.dart';
import 'package:path/path.dart' as path;

sealed class DataSource {
  final String videoSource;
  final String? audioSource;

  DataSource({
    required this.videoSource,
    required this.audioSource,
  });
}

class NetworkSource extends DataSource {
  NetworkSource({
    required super.videoSource,
    required super.audioSource,
    List<String>? videoUrls,
    List<String>? audioUrls,
  }) : videoUrls = videoUrls == null ? null : List.unmodifiable(videoUrls),
       audioUrls = audioUrls == null ? null : List.unmodifiable(audioUrls);

  /// 服务端下发的原始候选地址（换 CDN 时重新按当前设置取址，不能拿已改写
  /// 过的地址再套一层，否则基础 URL/备用 URL 无法还原）。
  final List<String>? videoUrls;
  final List<String>? audioUrls;
}

class FileSource extends DataSource {
  final String dir;
  final bool isMp4;

  FileSource({
    required this.dir,
    required this.isMp4,
    required bool hasDashAudio,
    required String typeTag,
  }) : super(
         videoSource: path.join(
           dir,
           typeTag,
           isMp4 ? PathUtils.videoNameType1 : PathUtils.videoNameType2,
         ),
         audioSource: isMp4 || !hasDashAudio
             ? null
             : path.join(dir, typeTag, PathUtils.audioNameType2),
       );
}
