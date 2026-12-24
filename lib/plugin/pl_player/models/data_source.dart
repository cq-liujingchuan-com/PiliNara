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
  /// 官方返回的完整候选列表（baseUrl + backupUrl），第一位是官方首选。
  /// 为空时退化为只有 [videoSource] 一个候选。
  final List<String> videoCandidates;
  final List<String> audioCandidates;

  NetworkSource({
    required super.videoSource,
    required super.audioSource,
    List<String> videoCandidates = const [],
    List<String> audioCandidates = const [],
  }) : videoCandidates = List.unmodifiable(videoCandidates),
       audioCandidates = List.unmodifiable(audioCandidates);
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
