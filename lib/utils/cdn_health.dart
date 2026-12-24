import 'dart:async' show unawaited;
import 'dart:convert' show jsonDecode, jsonEncode;
import 'dart:io' show Platform;
import 'dart:math' show pow;

import 'package:PiliPlus/utils/storage.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;

/// 被动 CDN 健康评分：只消费真实播放产生的信号（起播耗时、打开失败、卡顿），
/// 绝不主动下载任何探测字节。按「网络类型 × CDN host」做 EWMA 并持久化。
abstract final class CdnHealth {
  static const _storageKey = 'cdnHealthV1';

  // —— 评分参数 ——
  static const double openNeutralMs = 1200;
  static const double okPrior = 0.5;
  static const double stallPrior = 0.05;
  static const double openAlpha = 0.3;
  static const double stallAlpha = 0.3;
  static const double failWeightMs = 6000;
  static const double stallWeightMs = 4000;
  static const double switchMarginMs = 400;
  static const double halfLifeHours = 12;

  /// 无任何证据时的中性分：官方 base 默认排第一，只有证据明显更差才会被换下。
  static double get neutralScore =>
      openNeutralMs + (1 - okPrior) * failWeightMs + stallPrior * stallWeightMs;

  static Map<String, Map<String, dynamic>>? _stats;
  static Future<void>? _loading;
  static String _network = 'unknown';

  static String get network => _network;

  static String normalizeResults(List<ConnectivityResult> results) {
    if (results.contains(ConnectivityResult.wifi)) return 'wifi';
    if (results.contains(ConnectivityResult.mobile)) return 'cell';
    if (results.contains(ConnectivityResult.ethernet) ||
        results.contains(ConnectivityResult.vpn)) {
      return 'other';
    }
    return 'unknown';
  }

  /// 刷新并返回当前网络类型（wifi / cell / other / unknown）。
  static Future<String> currentNetwork() async {
    // flutter_test 环境没有 connectivity_plus 平台实现，通道调用永不返回且会留下挂起定时器。
    if (Platform.environment['FLUTTER_TEST'] == 'true') return _network;
    try {
      // 平台通道无响应时绝不能阻塞播放器初始化：最多等 800ms，超时按旧值继续。
      _network = normalizeResults(
        await Connectivity().checkConnectivity().timeout(
          const Duration(milliseconds: 800),
        ),
      );
    } catch (_) {}
    return _network;
  }

  static String hostOf(String url) {
    final uri = Uri.tryParse(url);
    final host = uri?.host.toLowerCase() ?? '';
    return host.isEmpty ? url : host;
  }

  /// 同步从本地存储载入评分（纯内存读取，不碰平台通道，可在 setDataSource 热路径直接调用）。
  static void loadSync() {
    if (_stats != null) return;
    _loadSync();
  }

  /// 后台刷新当前网络类型，不阻塞调用方；结果通过 [network] 读取。
  static void refreshNetwork() {
    unawaited(currentNetwork());
  }

  /// 采用系统连接变化事件给出的类型（wifi / cell / other）。
  static void updateNetwork(String network) {
    _network = network;
  }

  static Future<void> ensureLoaded() {
    if (_stats != null) return Future.value();
    return _loading ??= _load();
  }

  static Future<void> _load() async => _loadSync();

  static void _loadSync() {
    try {
      final raw = GStorage.setting.get(_storageKey);
      if (raw is String && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          _stats = {
            for (final e in decoded.entries)
              if (e.value is Map)
                e.key.toString(): {
                  for (final s in (e.value as Map).entries)
                    s.key.toString(): Map<String, dynamic>.from(s.value as Map),
                },
          };
        }
      }
    } catch (_) {}
    _stats ??= <String, Map<String, dynamic>>{};
  }

  static void _save() {
    try {
      final data = _stats;
      if (data == null) return;
      unawaited(
        GStorage.setting.put(_storageKey, jsonEncode(data)).catchError((_) {}),
      );
    } catch (_) {}
  }

  static Map<String, dynamic> _entry(String network, String host, {bool create = false}) {
    final stats = _stats;
    if (stats == null) return <String, dynamic>{};
    final bucket = stats[network] ??= <String, dynamic>{};
    final existing = bucket[host];
    if (existing is Map<String, dynamic>) return existing;
    final fresh = <String, dynamic>{};
    if (create) bucket[host] = fresh;
    return fresh;
  }

  /// 记录一次成功起播（从 open 到真正开始播放的毫秒数）。
  static void recordOpenSuccess(String network, String host, double latencyMs) {
    final s = _entry(network, host, create: true);
    final prevLat = (s['lat'] as num?)?.toDouble();
    s['lat'] = prevLat == null
        ? latencyMs
        : prevLat + openAlpha * (latencyMs - prevLat);
    final ok = (s['ok'] as num?)?.toDouble() ?? okPrior;
    s['ok'] = ok + openAlpha * (1 - ok);
    s['ts'] = DateTime.now().millisecondsSinceEpoch;
    _save();
  }

  /// 记录一次打开失败 / 拉流错误。
  static void recordFailure(String network, String host) {
    final s = _entry(network, host, create: true);
    final ok = (s['ok'] as num?)?.toDouble() ?? okPrior;
    s['ok'] = ok + openAlpha * (0 - ok);
    s['ts'] = DateTime.now().millisecondsSinceEpoch;
    _save();
  }

  /// 记录一次播放中的持续卡顿。
  static void recordStall(String network, String host) {
    final s = _entry(network, host, create: true);
    final stall = (s['stall'] as num?)?.toDouble() ?? stallPrior;
    s['stall'] = stall + stallAlpha * (1 - stall);
    s['ts'] = DateTime.now().millisecondsSinceEpoch;
    _save();
  }

  /// 按时间衰减后的评分（毫秒当量，越低越好）。旧证据会随时间回落向中性，避免一次抖动永久拉黑。
  @visibleForTesting
  static double scoreOf(
    Map<String, dynamic>? raw, {
    DateTime? now,
  }) {
    if (raw == null) return neutralScore;
    final ts = (raw['ts'] as num?)?.toInt();
    var k = 1.0;
    if (ts != null) {
      final ageMs = (now ?? DateTime.now()).millisecondsSinceEpoch - ts;
      if (ageMs > 0) {
        k = pow(0.5, ageMs / 3600000 / halfLifeHours).toDouble();
      }
    }
    final latRaw = (raw['lat'] as num?)?.toDouble();
    final lat = latRaw == null
        ? openNeutralMs
        : openNeutralMs + (latRaw - openNeutralMs) * k;
    final okRaw = (raw['ok'] as num?)?.toDouble() ?? okPrior;
    final ok = okPrior + (okRaw - okPrior) * k;
    final stallRaw = (raw['stall'] as num?)?.toDouble() ?? stallPrior;
    final stall = stallPrior + (stallRaw - stallPrior) * k;
    return lat + (1 - ok) * failWeightMs + stall * stallWeightMs;
  }

  /// 对候选 URL 排序：默认保持官方顺序（base 第一）；仅当某个备选有证据明显更优时
  /// 才把它提到 base 前面。需要先 [ensureLoaded]。
  static List<String> rank(String network, List<String> urls) {
    final list = <String>[];
    for (final u in urls) {
      if (u.isNotEmpty && !list.contains(u)) list.add(u);
    }
    if (list.length < 2) return list;
    final bucket = _stats?[network];
    if (bucket == null || bucket.isEmpty) return list;
    double score(String url) {
      final raw = bucket[hostOf(url)];
      return raw is Map ? scoreOf(Map<String, dynamic>.from(raw)) : neutralScore;
    }

    final base = list.first;
    final baseScore = score(base);
    final rest = list.sublist(1);
    final scored = [
      for (var i = 0; i < rest.length; i++)
        (i, rest[i], score(rest[i])),
    ]..sort((a, b) {
        final c = a.$3.compareTo(b.$3);
        return c != 0 ? c : a.$1.compareTo(b.$1);
      });
    final best = scored.first;
    final ordered = <String>[];
    if (best.$3 + switchMarginMs < baseScore) {
      ordered
        ..add(best.$2)
        ..add(base);
      for (final e in scored) {
        if (e.$1 != best.$1) ordered.add(e.$2);
      }
    } else {
      ordered.add(base);
      for (final e in scored) {
        ordered.add(e.$2);
      }
    }
    return ordered;
  }

  @visibleForTesting
  static void debugReset() {
    _stats = <String, Map<String, dynamic>>{};
    _loading = null;
  }

  @visibleForTesting
  static Map<String, dynamic>? debugEntry(String network, String host) {
    final raw = _stats?[network]?[host];
    return raw is Map ? Map<String, dynamic>.from(raw) : null;
  }
}
