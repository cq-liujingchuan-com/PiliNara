import 'dart:async';

import 'package:PiliPlus/models/common/video/cdn_type.dart';
import 'package:PiliPlus/utils/cdn_node_store.dart';
import 'package:PiliPlus/utils/cdn_speed_tester.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:PiliPlus/utils/video_utils.dart';
import 'package:flutter/foundation.dart' show kDebugMode, debugPrint;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';

/// 自动 CDN：播放卡顿（或链接直接打开失败）达到阈值后，快速测速一轮，
/// 切到最快的节点。只测一轮——测到足够快就停止后续测速；
/// 切换后进入冷却期，避免反复测速吃流量。
abstract final class AutoCdn {
  /// 连续卡顿多久算「该换个节点了」
  static const Duration stallThreshold = Duration(seconds: 5);

  /// 切换后的冷却期，期间不再自动测速
  static const Duration cooldown = Duration(minutes: 10);

  /// 测到这么快的节点就不再测后面的（MB/s）
  static const double fastEnough = 5;

  static Timer? _stallTimer;
  static DateTime? _lastSwitch;
  static bool _running = false;
  static void Function()? _reload;

  static bool get enabled => Pref.autoCDN;

  /// 播放器缓冲状态回调：卡顿开始计时，恢复播放取消计时。
  /// [reload] 在切换成功后用来重新拉流。
  static void onBufferingChanged(
    bool buffering, {
    void Function()? reload,
  }) {
    _reload = reload ?? _reload;
    if (!enabled) {
      _cancelStallTimer();
      return;
    }
    if (!buffering) {
      _cancelStallTimer();
      return;
    }
    _stallTimer ??= Timer(stallThreshold, () {
      _stallTimer = null;
      unawaited(_switchToFastest());
    });
  }

  /// 播放器报「链接打开失败」：不用等满阈值，直接测速
  static void onOpenFailed() {
    if (!enabled || _running) {
      return;
    }
    unawaited(_switchToFastest());
  }

  static void _cancelStallTimer() {
    _stallTimer?.cancel();
    _stallTimer = null;
  }

  static Future<void> _switchToFastest() async {
    if (_running) {
      return;
    }
    final last = _lastSwitch;
    if (last != null && DateTime.now().difference(last) < cooldown) {
      return;
    }
    _running = true;
    CdnSpeedTester? tester;
    try {
      tester = CdnSpeedTester();
      final sample = await tester.getSample();
      CDNService? best;
      double bestSpeed = 0;
      for (final service in CDNService.values) {
        final host = service.host;
        // baseUrl / backupUrl 没有固定 host，测不出可切换的节点
        if (host == null || host.isEmpty) {
          continue;
        }
        final url = VideoUtils.getCdnUrl(
          sample.playUrls,
          defaultCDNService: service,
          applyCustomCDN: false,
        );
        final speed = await tester.measureMbps(url);
        if (speed != null && speed > bestSpeed) {
          bestSpeed = speed;
          best = service;
        }
        // 已经够快了，后面的节点不再测
        if (bestSpeed >= fastEnough) {
          break;
        }
      }
      final host = best?.host;
      if (best == null || host == null) {
        return;
      }
      _lastSwitch = DateTime.now();
      VideoUtils.autoCDN = true;
      VideoUtils.autoCdnHost = host;
      await GStorage.setting.put(SettingBoxKey.autoCDN, true);
      await GStorage.setting.put(SettingBoxKey.autoCdnHost, host);
      SmartDialog.showToast(
        '网络卡顿，已自动切换到 ${CdnNodeStore.labelOf(host) ?? best.desc}'
        '（${bestSpeed.toStringAsPrecision(3)}MB/s）',
      );
      _reload?.call();
    } catch (e) {
      if (kDebugMode) {
        debugPrint('auto cdn switch failed: $e');
      }
    } finally {
      tester?.dispose();
      _running = false;
    }
  }
}
