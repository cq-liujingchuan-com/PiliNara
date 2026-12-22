import 'dart:async';
import 'dart:typed_data';

import 'package:PiliPlus/http/browser_ua.dart';
import 'package:PiliPlus/http/constants.dart';
import 'package:PiliPlus/http/video.dart';
import 'package:PiliPlus/models/common/video/base_quality.dart';
import 'package:PiliPlus/models/common/video/video_type.dart';
import 'package:PiliPlus/models/video/play/url.dart';
import 'package:dio/dio.dart';

/// 单次测速结果：[mbps] 为到首包后限定字节的下载速度（MB/s，失败为 null），
/// [label] 为给用户看的展示文本。
final class CdnSpeedResult {
  const CdnSpeedResult(this.mbps, this.label);

  final double? mbps;
  final String label;

  static const CdnSpeedResult fail = CdnSpeedResult(null, '测速失败');
}

/// 下载测速：内置枚举全量测速、节点点按测速、自动 CDN 切换共用。
///
/// 默认 2MB / 5s；自动 CDN 会用更小的 [maxBytes]/[maxDuration] 与更短的
/// [timeout]，把一轮全量测速的耗时和流量压到可接受范围。
class CdnSpeedTester {
  CdnSpeedTester({
    this.sample,
    this.maxBytes = 2 * 1024 * 1024,
    this.maxDuration = const Duration(seconds: 5),
    this.timeout = const Duration(seconds: 15),
  });

  BaseItem? sample;
  final int maxBytes;
  final Duration maxDuration;
  final Duration timeout;
  Dio? _dio;
  final List<CancelToken> _tokens = [];

  Dio get dio => _dio ??= Dio(
    BaseOptions(
      connectTimeout: timeout,
      receiveTimeout: timeout,
      sendTimeout: timeout,
      headers: {
        'user-agent': BrowserUa.pc,
        'referer': HttpString.baseUrl,
        'accept-encoding': 'identity',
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

  /// 从首包到达开始计时（剔除建连与首字节耗时），下载 [maxBytes] 或
  /// [maxDuration] 即出结果。用流式读取，读够即断开，不把整个响应放进内存。
  Future<CdnSpeedResult> _run(String url) async {
    final token = CancelToken();
    _tokens.add(token);
    int received = 0;
    int? dataStart;
    var result = CdnSpeedResult.fail;
    final requestStart = DateTime.now().microsecondsSinceEpoch;
    String format(int bytes, int duration) =>
        '${(bytes / duration).toStringAsPrecision(3)}MB/s';
    // 首包后无增量（如单包完成）时退回全程计时
    CdnSpeedResult? snapshot() {
      final now = DateTime.now().microsecondsSinceEpoch;
      if (received > 0 && dataStart != null && now > dataStart!) {
        return CdnSpeedResult(
          received / (now - dataStart!),
          format(received, now - dataStart!),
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

    StreamSubscription<Uint8List>? sub;
    Timer? timer;
    try {
      final response = await dio.get<ResponseBody>(
        url,
        cancelToken: token,
        options: Options(
          responseType: ResponseType.stream,
          headers: const {'accept-encoding': 'identity'},
        ),
      );
      final contentType = response.headers
          .value(Headers.contentTypeHeader)
          ?.toLowerCase();
      // CDN 返回错误页/广告页时不能当成测速成功
      if (contentType != null &&
          (contentType.startsWith('text/') || contentType.contains('json'))) {
        return CdnSpeedResult.fail;
      }
      final body = response.data;
      if (body == null) {
        return CdnSpeedResult.fail;
      }
      final completer = Completer<CdnSpeedResult>();
      var headChecked = false;
      void finish(CdnSpeedResult? value) {
        if (completer.isCompleted) return;
        timer?.cancel();
        timer = null;
        final current = sub;
        sub = null;
        if (current != null) unawaited(current.cancel());
        completer.complete(value ?? CdnSpeedResult.fail);
      }

      timer = Timer(maxDuration, () {
        finish(snapshot() ?? const CdnSpeedResult(null, '测速超时'));
      });
      sub = body.stream.listen(
        (chunk) {
          if (!headChecked) {
            headChecked = true;
            // 服务端没带 content-type 时兜底：首个非空白字节是 '<' 说明是
            // HTML/错误页，不能按二进制视频流计入速度
            for (final c in chunk) {
              if (c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D) continue;
              if (c == 0x3C) {
                finish(CdnSpeedResult.fail);
                return;
              }
              break;
            }
          }
          final now = DateTime.now().microsecondsSinceEpoch;
          dataStart ??= now;
          received += chunk.length;
          if (received >= maxBytes ||
              now - dataStart! >= maxDuration.inMicroseconds) {
            finish(snapshot());
          }
        },
        onError: (Object error) {
          finish(
            snapshot() ??
                CdnSpeedResult(
                  null,
                  error is DioException
                      ? _describeError(error)
                      : error.toString(),
                ),
          );
        },
        onDone: () => finish(snapshot()),
        cancelOnError: true,
      );
      result = await completer.future;
    } on DioException catch (e) {
      if (e.type == DioExceptionType.cancel) {
        result = snapshot() ?? const CdnSpeedResult(null, '测速超时');
      } else {
        result = CdnSpeedResult(null, _describeError(e));
      }
    } catch (e) {
      result = CdnSpeedResult(null, e.toString());
    } finally {
      timer?.cancel();
      timer = null;
      await sub?.cancel();
      if (!token.isCancelled) token.cancel();
      _tokens.remove(token);
    }
    return result;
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
