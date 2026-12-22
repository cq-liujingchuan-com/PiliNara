import 'package:PiliPlus/http/browser_ua.dart';
import 'package:PiliPlus/http/constants.dart';
import 'package:PiliPlus/http/video.dart';
import 'package:PiliPlus/models/common/video/base_quality.dart';
import 'package:PiliPlus/models/common/video/video_type.dart';
import 'package:PiliPlus/models/video/play/url.dart';
import 'package:dio/dio.dart';

/// 单次测速结果：[mbps] 为到首包后 2MB 的下载速度（MB/s，失败为 null），
/// [label] 为给用户看的展示文本。
final class CdnSpeedResult {
  const CdnSpeedResult(this.mbps, this.label);

  final double? mbps;
  final String label;

  static const CdnSpeedResult fail = CdnSpeedResult(null, '测速失败');
}

/// 下载测速：内置枚举全量测速、节点点按测速、自动 CDN 切换共用
class CdnSpeedTester {
  CdnSpeedTester({this.sample});

  BaseItem? sample;
  Dio? _dio;
  final List<CancelToken> _tokens = [];

  Dio get dio => _dio ??= Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 15),
      receiveTimeout: const Duration(seconds: 15),
      headers: {
        'user-agent': BrowserUa.pc,
        'referer': HttpString.baseUrl,
      },
    ),
  );

  Future<BaseItem> getSample() async {
    if (sample case final sample?) {
      return sample;
    }
    final result = await VideoHttp.videoUrl(
      cid: 196018899,
      bvid: 'BV1fK4y1t7hj',
      qn: VideoQuality.high1080.code,
      tryLook: false,
      videoType: VideoType.ugc,
    );
    final item = result.dataOrNull?.dash?.video?.first;
    if (item == null) throw Exception('无法获取视频流');
    return sample = item;
  }

  /// 从首包到达开始计时（剔除建连与首字节耗时），下载 2MB 或 5s 即出结果
  Future<CdnSpeedResult> _run(String url) async {
    const maxSize = 2 * 1024 * 1024;
    const maxDuration = 5000000;
    final token = CancelToken();
    _tokens.add(token);
    int received = 0;
    int baseline = 0;
    int? dataStart;
    CdnSpeedResult? result;
    final requestStart = DateTime.now().microsecondsSinceEpoch;
    String format(int bytes, int duration) =>
        '${(bytes / duration).toStringAsPrecision(3)}MB/s';
    // 首包后无增量（如单包完成）时退回全程计时
    CdnSpeedResult? snapshot() {
      final now = DateTime.now().microsecondsSinceEpoch;
      final bytes = received - baseline;
      if (bytes > 0 && dataStart != null && now > dataStart!) {
        return CdnSpeedResult(
          bytes / (now - dataStart!),
          format(bytes, now - dataStart!),
        );
      }
      if (received > 0 && now > requestStart) {
        return CdnSpeedResult(
          received / (now - requestStart),
          format(received, now - requestStart),
        );
      }
      return null;
    }

    try {
      await dio.get(
        url,
        cancelToken: token,
        onReceiveProgress: (count, total) {
          if (dataStart == null) {
            dataStart = DateTime.now().microsecondsSinceEpoch;
            baseline = count;
            received = count;
            return;
          }
          received = count;
          if (count - baseline >= maxSize ||
              DateTime.now().microsecondsSinceEpoch - dataStart! >
                  maxDuration) {
            result ??= snapshot();
            token.cancel();
          }
        },
      );
      result ??= snapshot() ?? CdnSpeedResult.fail;
    } on DioException catch (e) {
      if (e.type == DioExceptionType.cancel) {
        result ??= const CdnSpeedResult(null, '测速超时');
      } else {
        result ??= CdnSpeedResult(null, _describeError(e));
      }
    } catch (e) {
      result ??= CdnSpeedResult(null, e.toString());
    } finally {
      _tokens.remove(token);
    }
    return result!;
  }

  /// 展示文本（对话框里每行显示）
  Future<String> measure(String url) async => (await _run(url)).label;

  /// 只要数值（MB/s），自动切换时用来比大小
  Future<double?> measureMbps(String url) async => (await _run(url)).mbps;

  String _describeError(DioException error) {
    final statusCode = error.response?.statusCode;
    if (statusCode != null && 400 <= statusCode && statusCode < 500) {
      return '此视频可能无法替换为该CDN';
    }
    final message = error.toString();
    return message.isEmpty ? '测速失败' : message;
  }

  void dispose() {
    for (final token in List.of(_tokens)) {
      token.cancel();
    }
    _tokens.clear();
    _dio?.close(force: true);
  }
}
