import 'dart:async';
import 'dart:io' show HttpHeaders, HttpStatus;
import 'dart:typed_data';

import 'package:PiliPlus/http/browser_ua.dart';
import 'package:PiliPlus/http/constants.dart';
import 'package:PiliPlus/http/video.dart';
import 'package:PiliPlus/models/common/video/base_quality.dart';
import 'package:PiliPlus/models/common/video/video_type.dart';
import 'package:PiliPlus/models/video/play/url.dart';
import 'package:PiliPlus/utils/download_budget.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;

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
    int? maxBytes,
    this.maxDuration = const Duration(seconds: 5),
    this.timeout = const Duration(seconds: 15),
    DownloadBudget? budget,
  }) : maxBytes = maxBytes ?? _defaultMaxBytes,
       budget = budget ??
           DownloadBudget((maxBytes ?? _defaultMaxBytes) * _defaultRuns) {
    if (this.maxBytes <= 0) throw ArgumentError.value(maxBytes, 'maxBytes');
  }

  static const int _defaultMaxBytes = 2 * 1024 * 1024;

  /// 不传共享预算时，一个测速器实例最多可测的运行次数；对话框逐节点测速
  /// 可远超这个数，调用方应自行复用预算或新建测速器。
  static const int _defaultRuns = 32;

  BaseItem? sample;
  final int maxBytes;
  final Duration maxDuration;
  final Duration timeout;

  /// 同一轮所有测速器共享的硬预算；自动选路会显式传入，预算耗尽后
  /// 即使还有并发工作线程也不会再发请求。
  final DownloadBudget budget;
  Dio? _dio;
  final List<CancelToken> _tokens = [];
  bool _disposed = false;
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
    if (_disposed || budget.exhausted) return CdnSpeedResult.fail;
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
      final score = scoreFor(
        speed: speed,
        elapsedUs: elapsed,
        stallUs: stallUs,
        maxGapUs: maxGapUs,
        completed: completed,
      );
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
          // 明确只要样本区间。只靠读到 maxBytes 后取消订阅并不可靠：部分
          // 移动端适配器无法及时中断底层传输，服务端会继续把整段视频推完。
          headers: {
            'accept-encoding': 'identity',
            HttpHeaders.rangeHeader:
                'bytes=0-${maxBytes - 1}',
          },
        ),
      );
      if (response.statusCode != HttpStatus.partialContent) {
        // 不支持 Range 的节点拒绝测速，否则口子一开就可能下载整段视频。
        return CdnSpeedResult.fail;
      }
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
        // 取消订阅在部分适配器上只是停收数据，底层 socket 仍可能继续收包。
        // 同时取消 Dio 请求，让传输层关闭连接，服务端才会停止推送。
        if (!token.isCancelled) token.cancel('测速样本已结束');
      }

      timer = Timer(maxDuration, () {
        finish(
          snapshot(completed: false) ?? const CdnSpeedResult(null, '测速超时'),
        );
      });
      sub = body.stream.listen(
        (chunk) {
          // 要在解析前记账：HTML 错页、超长数据同样是已消耗的移动流量。
          if (!budget.consume(chunk.length)) {
            finish(const CdnSpeedResult(null, '测速达到流量上限'));
            return;
          }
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
        result =
            snapshot(completed: false) ?? const CdnSpeedResult(null, '测速超时');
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

  /// 选路综合分（MB/s）：在含建连/TTFB 的有效吞吐上，对累计停顿和最长
  /// 一次冻住分别扣分。累计停顿惩罚“经常一顿一顿”，最长间隔额外惩罚
  /// “吞吐很高但中途突然冻住很久”；两项叠加后，平稳节点优先于忽快忽慢节点。
  /// 只有完整测完且速度为正的样本才返回分数，超时残片不参与排名。
  static double? scoreFor({
    required double speed,
    required int elapsedUs,
    required int stallUs,
    required int maxGapUs,
    required bool completed,
  }) {
    if (!completed || elapsedUs <= 0 || speed <= 0 || !speed.isFinite) {
      return null;
    }
    final freezeUs = maxGapUs > _stallGapUs ? maxGapUs : 0;
    return speed / (1 + stallUs / elapsedUs + freezeUs / elapsedUs);
  }

  /// 只取含首字节延迟的有效吞吐（MB/s）；自动选路请用 [measureResult] 的 score。
  Future<double?> measureMbps(String url) async => (await _run(url)).mbps;

  /// 完整测速结果：自动选路按 [CdnSpeedResult.score] 排序。
  Future<CdnSpeedResult> measureResult(String url) => _run(url);

  /// 同时实测当前视频和音频的真实地址：视频决定排名，音频作为准入门槛。
  /// 只测固定样本视频会被「样本能下、实际音频 403」的节点骗过，切过去后
  /// 播放器只能一直缓冲。音频任一地址不可用则整条候选淘汰。
  Future<CdnSpeedResult> measurePair({
    required String videoUrl,
    String? audioUrl,
  }) async {
    if (audioUrl == null || audioUrl.isEmpty) {
      return _run(videoUrl);
    }
    // 串行测视频和音频：并发两条只会互相抢带宽，把两者的速度都测低。
    final video = await _run(videoUrl);
    final videoScore = video.score;
    if (videoScore == null || !videoScore.isFinite || videoScore <= 0) {
      return CdnSpeedResult.fail;
    }
    final audio = await _run(audioUrl);
    return mergePairForTesting(video, audio);
  }

  /// 视频有效才保留；有音频时音频也必须完整测完且为正分。
  @visibleForTesting
  static CdnSpeedResult mergePairForTesting(
    CdnSpeedResult video,
    CdnSpeedResult? audio,
  ) {
    final videoScore = video.score;
    if (videoScore == null || !videoScore.isFinite || videoScore <= 0) {
      return CdnSpeedResult.fail;
    }
    if (audio != null) {
      final audioScore = audio.score;
      if (audioScore == null || !audioScore.isFinite || audioScore <= 0) {
        return CdnSpeedResult.fail;
      }
    }
    return video;
  }

  String _describeError(DioException error) {
    final statusCode = error.response?.statusCode;
    if (statusCode != null && 400 <= statusCode && statusCode < 500) {
      return '此视频可能无法替换为该CDN';
    }
    final message = error.toString();
    return message.isEmpty ? '测速失败' : message;
  }

  void dispose() {
    _disposed = true;
    for (final token in List.of(_tokens)) {
      token.cancel();
    }
    _tokens.clear();
    _dio?.close(force: true);
  }
}
