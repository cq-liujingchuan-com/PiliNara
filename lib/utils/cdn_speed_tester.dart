import 'dart:async';
import 'dart:typed_data';

import 'package:PiliPlus/http/browser_ua.dart';
import 'package:PiliPlus/http/constants.dart';
import 'package:PiliPlus/http/video.dart';
import 'package:PiliPlus/models/common/video/base_quality.dart';
import 'package:PiliPlus/models/common/video/video_type.dart';
import 'package:PiliPlus/models/video/play/url.dart';
import 'package:dio/dio.dart';

/// 单次测速结果。
///
/// [mbps] 是含建连/TTFB 的有效吞吐（MB/s），[label] 是展示文本。
/// [score] 是自动选路用的综合分：有效吞吐再按中途卡顿扣分，未测完或失败为
/// null；[ttfbMs] 是首字节延迟，[stallMs] 是分块之间累计停顿，[maxGapMs]
/// 是最长一次停顿。
final class CdnSpeedResult {
  const CdnSpeedResult(
    this.mbps,
    this.label, {
    this.score,
    this.ttfbMs,
    this.stallMs = 0,
    this.maxGapMs = 0,
    this.completed = false,
  });

  final double? mbps;
  final String label;
  final double? score;
  final int? ttfbMs;
  final int stallMs;
  final int maxGapMs;
  final bool completed;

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
  static const int _stallGapUs = 250 * 1000;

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

  /// 下载 [maxBytes] 或持续 [maxDuration] 即完成一轮；只有完整采样完的结果
  /// 才参与自动选路，避免「首包很快、随后卡住」的节点靠超时残片获胜。
  /// 吞吐从发起请求时计时（含建连/TTFB）；相邻分块间隔超过 250ms 记为停顿，
  /// 综合分按停顿占比额外扣分。用流式读取，读够即断开，不缓存整段响应。
  Future<CdnSpeedResult> _run(String url) async {
    final token = CancelToken();
    _tokens.add(token);
    int received = 0;
    int? dataStart;
    int? lastChunkAt;
    var maxGapUs = 0;
    var stallUs = 0;
    var result = CdnSpeedResult.fail;
    final requestStart = DateTime.now().microsecondsSinceEpoch;
    String format(int bytes, int duration) =>
        '${(bytes / duration).toStringAsPrecision(3)}MB/s';
    CdnSpeedResult? snapshot({required bool completed}) {
      final now = DateTime.now().microsecondsSinceEpoch;
      final elapsed = now - requestStart;
      if (received <= 0 || dataStart == null || elapsed <= 0) return null;
      final speed = received / elapsed;
      // 停顿已经包含在 elapsed 里，这里再按停顿占比扣一次分：同样吞吐下，
      // 中途冻住 1 秒的节点排在持续平稳供流的节点之后。
      final score = completed ? speed / (1 + stallUs / elapsed) : null;
      final text = format(received, elapsed);
      return CdnSpeedResult(
        speed,
        completed ? text : '$text（未测完）',
        score: score,
        ttfbMs: (dataStart! - requestStart) ~/ 1000,
        stallMs: stallUs ~/ 1000,
        maxGapMs: maxGapUs ~/ 1000,
        completed: completed,
      );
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
      final contentLength = int.tryParse(
        response.headers.value(Headers.contentLengthHeader) ?? '',
      );
      final expectedBytes = contentLength == null
          ? null
          : (contentLength < maxBytes ? contentLength : maxBytes);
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
        finish(snapshot(completed: false) ?? const CdnSpeedResult(null, '测速超时'));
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
          if (lastChunkAt != null) {
            final gap = now - lastChunkAt!;
            if (gap > maxGapUs) maxGapUs = gap;
            if (gap > _stallGapUs) stallUs += gap;
          }
          lastChunkAt = now;
          received += chunk.length;
          if (received >= maxBytes ||
              now - dataStart! >= maxDuration.inMicroseconds) {
            finish(snapshot(completed: true));
          }
        },
        onError: (Object error) {
          finish(
            snapshot(completed: false) ??
                CdnSpeedResult(
                  null,
                  error is DioException
                      ? _describeError(error)
                      : error.toString(),
                ),
          );
        },
        // 已知总长度却提前断开：按未测完处理，不能把截断响应当成高速节点。
        onDone: () => finish(
          snapshot(
            completed: expectedBytes == null || received >= expectedBytes,
          ),
        ),
        cancelOnError: true,
      );
      result = await completer.future;
    } on DioException catch (e) {
      if (e.type == DioExceptionType.cancel) {
        result = snapshot(completed: false) ?? const CdnSpeedResult(null, '测速超时');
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

  /// 只取含首字节延迟的有效吞吐（MB/s）；自动选路请用 [measureResult] 的 score。
  Future<double?> measureMbps(String url) async => (await _run(url)).mbps;

  /// 完整测速结果：自动选路按 [CdnSpeedResult.score] 排序。
  Future<CdnSpeedResult> measureResult(String url) => _run(url);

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
