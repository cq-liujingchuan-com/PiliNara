import 'dart:io' show File;
import 'dart:math' as math;
import 'dart:typed_data' show Uint8List;

import 'package:PiliPlus/grpc/bilibili/community/service/dm/v1.pb.dart';
import 'package:PiliPlus/grpc/dm.dart';
import 'package:PiliPlus/http/browser_ua.dart';
import 'package:PiliPlus/http/init.dart';
import 'package:PiliPlus/http/loading_state.dart';
import 'package:PiliPlus/models_new/video/video_pbp/data.dart';
import 'package:characters/characters.dart';
import 'package:dio/dio.dart' show Options;
import 'package:flutter/foundation.dart' show kDebugMode, debugPrint, compute;

abstract final class DanmakuDensityTrend {
  static const int segmentLengthMs = 60 * 6 * 1000;
  static const int _targetPointCount = 400;
  static const int _minStepMs = 1000;
  static const int _defaultFontSize = 25;
  static const int _maxConcurrentRequests = 2;
  static const double _densityPower = 0.8;

  static const double _baseWindowMs = 8000.0;
  static const double _baseDensityPerMin = 10.0;
  static const double _minWindowMs = 2000.0;
  static const double _maxWindowMs = 20000.0;

  /// 只读取原始缓存弹幕，文件不可用时不转为网络请求。
  static Future<List<double>?> buildFromFile({
    required String filePath,
    required int cid,
    required int durationMs,
    bool Function()? shouldCancel,
  }) async {
    if (durationMs <= 0 || shouldCancel?.call() == true) return null;
    try {
      final file = File(filePath);
      if (!file.existsSync()) return null;
      final bytes = await file.readAsBytes();
      if (bytes.isEmpty || shouldCancel?.call() == true) return null;
      final trend = await compute(
        _buildFromBytes,
        (bytes: bytes, cid: cid, durationMs: durationMs),
      );
      return shouldCancel?.call() == true ? null : trend;
    } catch (e) {
      if (kDebugMode) debugPrint('DanmakuDensityTrend file: $e');
      return null;
    }
  }

  static Future<List<double>?> _buildFromBytes(
    ({Uint8List bytes, int cid, int durationMs}) data,
  ) => build(
    cid: data.cid,
    durationMs: data.durationMs,
    elems: DmSegMobileReply.fromBuffer(data.bytes).elems,
  );

  /// B 站官方高能进度条数据（bvc pbp/data）；拿不到时返回 null，
  /// 调用方可以再退回本地弹幕密度。
  static Future<List<double>?> buildOfficial({
    required int? aid,
    required String? bvid,
    required int cid,
  }) async {
    if (cid <= 0 || bvid == null || bvid.isEmpty) return null;
    try {
      final res = await Request().get(
        'https://bvc.bilivideo.com/pbp/data',
        queryParameters: {
          'aid': aid,
          'bvid': bvid,
          'cid': cid,
          'r': 'loader',
        },
        options: Options(
          headers: {
            'user-agent': BrowserUa.pc,
            'origin': 'https://www.bilibili.com',
            'referer': 'https://www.bilibili.com/video/$bvid',
          },
        ),
      );
      dynamic json;
      try {
        json = (res.data['modules'] as List).first['params']['data'];
      } catch (_) {
        json = res.data;
      }
      final data = PbpData.fromJson(json);
      if ((data.stepSec ?? 0) != 0 &&
          data.events?.eDefault?.isNotEmpty == true) {
        return data.events!.eDefault!;
      }
    } catch (e) {
      if (kDebugMode) debugPrint('DanmakuDensityTrend official: $e');
    }
    return null;
  }

  /// 拉取指定分P(cid)的全部分段弹幕，失败或取消返回 null。
  ///
  /// [build] 可复用该结果以避免重复请求。
  static Future<List<DanmakuElem>?> fetchAll({
    required int cid,
    required int durationMs,
    bool Function()? shouldCancel,
  }) async {
    if (durationMs <= 0 || cid <= 0) return null;

    final segmentCount = (durationMs / segmentLengthMs).ceil();
    var successCount = 0;
    final allElems = <DanmakuElem>[];

    Future<void> requestSegment(int segmentIndex) async {
      if (shouldCancel?.call() == true) return;
      try {
        final res = await DmGrpc.dmSegMobile(
          cid: cid,
          segmentIndex: segmentIndex,
        );
        if (shouldCancel?.call() == true) return;
        if (res case Success(:final response)) {
          successCount++;
          allElems.addAll(response.elems);
        }
      } catch (e) {
        if (kDebugMode) {
          debugPrint('DanmakuDensityTrend segment=$segmentIndex: $e');
        }
      }
    }

    var nextSegment = 1;
    Future<void> worker() async {
      while (true) {
        if (shouldCancel?.call() == true) return;
        final segmentIndex = nextSegment++;
        if (segmentIndex > segmentCount) return;
        await requestSegment(segmentIndex);
      }
    }

    final workerCount = math.min(_maxConcurrentRequests, segmentCount);
    await Future.wait(List.generate(workerCount, (_) => worker()));

    if (shouldCancel?.call() == true) return null;
    if (successCount == 0 || allElems.isEmpty) return null;
    return allElems;
  }

  static Future<List<double>?> build({
    required int cid,
    required int durationMs,
    bool Function()? shouldCancel,
    List<DanmakuElem>? elems,
  }) async {
    if (durationMs <= 0) return null;

    final allElems =
        elems ??
        await fetchAll(
          cid: cid,
          durationMs: durationMs,
          shouldCancel: shouldCancel,
        );
    if (allElems == null) return null;

    final int stepMs = math.max(
      _minStepMs,
      durationMs ~/ _targetPointCount,
    ).toInt();
    final pointCount = (durationMs / stepMs).ceil() + 1;
    if (pointCount <= 1) return null;

    final validElems = allElems.where(_isDensityElem).toList();
    if (validElems.isEmpty) return null;

    final densityWindowMs = _calculateDynamicWindow(
      validElems.length,
      durationMs,
    );

    final result = _buildGaussian(
      validElems,
      pointCount: pointCount,
      stepMs: stepMs,
      durationMs: durationMs,
      densityWindowMs: densityWindowMs,
    );

    if (result == null) return null;

    final density = validElems.length / (durationMs / 60000);
    final smoothCount = density > 50 ? 3 : (density > 20 ? 1 : 0);

    var smoothed = result;
    for (var pass = 0; pass < smoothCount; pass++) {
      smoothed = _smoothGaussian(smoothed);
    }

    return smoothed;
  }

  static double _calculateDynamicWindow(int elemCount, int durationMs) {
    if (durationMs <= 0 || elemCount <= 0) return _minWindowMs;

    final durationMinutes = durationMs / 1000 / 60;
    final density = elemCount / durationMinutes;

    final densityFactor = math.sqrt(math.max(1.0, density / _baseDensityPerMin));
    final calculatedWindow = _baseWindowMs / densityFactor;

    final maxAllowedWindow = durationMs * 0.12;
    return calculatedWindow.clamp(_minWindowMs, _maxWindowMs).clamp(0, maxAllowedWindow);
  }

  static List<double>? _buildGaussian(
    List<DanmakuElem> elems, {
    required int pointCount,
    required int stepMs,
    required int durationMs,
    required double densityWindowMs,
  }) {
    // 必须可增长：调用方会把结果塞进 RxList 再 clear()/重赋值，
    // 定长列表 clear() 会抛「Cannot change the length of a fixed-length list」。
    final result = List<double>.filled(pointCount, 0.0, growable: true);
    final sigma = densityWindowMs / 3.0;
    final range = 3.0 * sigma;
    final twoSigmaSq = 2.0 * sigma * sigma;

    for (final elem in elems) {
      final progress = elem.progress;
      if (progress < 0 || progress > durationMs) continue;

      final weight = _dispval(elem);
      if (weight <= 0) continue;

      final startIdx = ((progress - range) / stepMs).floor().clamp(0, pointCount - 1);
      final endIdx = ((progress + range) / stepMs).ceil().clamp(0, pointCount - 1);

      for (var i = startIdx; i <= endIdx; i++) {
        final ti = i * stepMs;
        final dt = ti - progress;
        final gauss = math.exp(-(dt * dt) / twoSigmaSq);
        result[i] += weight * gauss;
      }
    }

    for (var i = 0; i < result.length; i++) {
      result[i] = math.pow(result[i], _densityPower).toDouble();
    }

    final maxVal = result.reduce(math.max);
    return maxVal > 0 ? result : null;
  }

  static List<double> _smoothGaussian(List<double> data) {
    final smoothed = List<double>.filled(data.length, 0.0, growable: true);
    smoothed[0] = data[0];
    smoothed[data.length - 1] = data[data.length - 1];
    for (var i = 1; i < data.length - 1; i++) {
      smoothed[i] = data[i - 1] * 0.25 + data[i] * 0.5 + data[i + 1] * 0.25;
    }
    return smoothed;
  }

  static bool _isDensityElem(DanmakuElem elem) {
    if (elem.content.isEmpty) return false;
    // Code/BAS danmaku are not normal on-screen text density.
    if (elem.mode == 8 || elem.mode == 9) return false;
    return true;
  }

  /// Weighted density contribution inspired by pakku.js `dispval()`.
  static double _dispval(DanmakuElem elem) {
    final textLength = elem.content.characters.length;
    if (textLength <= 0) return 0;

    final fontSize = elem.fontsize > 0 ? elem.fontsize : _defaultFontSize;
    final sizeFactor = (fontSize / _defaultFontSize).clamp(0.7, 2.5);
    return math.sqrt(textLength) * math.pow(sizeFactor, 1.5).toDouble();
  }
}
