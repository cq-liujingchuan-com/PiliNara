import 'dart:async';

import 'package:PiliPlus/models/common/video/cdn_type.dart';
import 'package:PiliPlus/models/video/play/url.dart';
import 'package:PiliPlus/utils/cdn_node_store.dart';
import 'package:PiliPlus/utils/cdn_speed_tester.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:PiliPlus/utils/video_utils.dart';
import 'package:flutter/foundation.dart' show kDebugMode, debugPrint;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';

/// 自动 CDN：在「应用启动」与「播放卡顿/链接打开失败」两种场景下测速，
/// 自动选中当前网络下最快的可用节点并持久化。
///
/// 触发条件：
/// - 启动：开启自动 CDN 后，启动完成延迟 [startupDelay] 在后台静默测速一次；
/// - 卡顿：连续缓冲达到 [stallThreshold]，或 [stallWindow] 内出现
///   [stallCountThreshold] 次不短于 [minStallForCount] 的缓冲；
/// - 打不开：播放器报告链接打开失败时立即测速（最短间隔 [openFailedRetry]）；
/// - 卡顿触发受 [cooldown] 限制，避免反复测速消耗流量。
///
/// 测速与选择：
/// - 候选为内置点播 CDN 节点 + 当前节点，并发小流量探测（每节点最多
///   [autoSampleBytes]、[autoSampleDuration]，首包后计时）；
/// - 取速度最高的可用节点；当前节点仍可用且新节点优势不足
///   （[switchRatio]/[strongSwitchRatio]）时保持当前节点，避免无谓切换；
/// - 切换后写回设置；卡顿场景下仅在播放器仍处于缓冲时按原进度重拉流，
///   播放已自行恢复则不打断，新节点在后续取流时生效。
abstract final class AutoCdn {
  /// 连续缓冲多久算「该换个节点了」
  static const Duration stallThreshold = Duration(seconds: 3);

  /// 短缓冲计数：单次不短于该时长才计入
  static const Duration minStallForCount = Duration(seconds: 1);

  /// 短缓冲计数窗口
  static const Duration stallWindow = Duration(seconds: 30);

  /// 窗口内累计次数达到该值触发测速
  static const int stallCountThreshold = 2;

  /// 启动后延迟多久开始后台测速，避开启动阶段的请求与首屏渲染
  static const Duration startupDelay = Duration(seconds: 5);

  /// 卡顿触发后的冷却期
  static const Duration cooldown = Duration(minutes: 5);

  /// 链接打开失败后的最短重试间隔
  static const Duration openFailedRetry = Duration(seconds: 30);

  /// 自动测速单节点样本大小与时长
  static const int autoSampleBytes = 512 * 1024;
  static const Duration autoSampleDuration = Duration(seconds: 2);
  static const Duration autoTimeout = Duration(seconds: 3);

  /// 启动/卡顿场景并发数（卡顿场景降低并发，避免测速进一步抢占播放带宽）
  static const int startupConcurrency = 4;
  static const int stallConcurrency = 2;

  /// 速度阈值与切换迟滞（MB/s）
  static const double minUsefulSpeed = 0.5;
  static const double fastEnough = 2;
  static const double switchRatio = 1.3;
  static const double strongSwitchRatio = 1.5;

  static Timer? _startupTimer;
  static Timer? _stallTimer;
  static DateTime? _stallStart;
  static final List<DateTime> _stallEnds = [];
  static DateTime? _lastAttempt;
  static bool _running = false;
  static Object? _owner;
  static void Function()? _reload;

  /// 定向流量模式开启时停用自动测速与自动切节点，避免把流量切回普通 CDN。
  static bool get enabled => Pref.autoCDN && !VideoUtils.directedTraffic;

  /// 应用启动时调用：开启自动 CDN 则延迟后台测速一次（静默、不打断播放）。
  static void onAppStart() {
    if (!enabled) {
      return;
    }
    _startupTimer?.cancel();
    _startupTimer = Timer(startupDelay, () {
      _startupTimer = null;
      unawaited(
        _runTest(
          trigger: _Trigger.startup,
          notify: false,
          reload: false,
        ),
      );
    });
  }

  /// 播放器缓冲状态回调：记录卡顿并按阈值触发测速。
  /// [owner] 用于播放器释放时解绑；[reload] 在切换成功后按需重新拉流。
  static void onBufferingChanged(
    bool buffering, {
    Object? owner,
    void Function()? reload,
  }) {
    if (owner != null) {
      _owner = owner;
    }
    if (reload != null) {
      _reload = reload;
    }
    if (!enabled) {
      _owner = null;
      _reload = null;
      _resetStallState();
      return;
    }
    if (!buffering) {
      final start = _stallStart;
      _stallStart = null;
      _stallTimer?.cancel();
      _stallTimer = null;
      if (start != null) {
        final duration = DateTime.now().difference(start);
        if (duration >= minStallForCount) {
          _recordShortStall();
        }
      }
      return;
    }
    if (_stallStart != null) {
      return;
    }
    _stallStart = DateTime.now();
    _stallTimer?.cancel();
    _stallTimer = Timer(stallThreshold, () {
      _stallTimer = null;
      _stallStart = null;
      unawaited(
        _runTest(
          trigger: _Trigger.stall,
          notify: true,
          reload: true,
        ),
      );
    });
  }

  /// 播放器报「链接打开失败」：不用等满阈值，直接测速
  static void onOpenFailed() {
    if (!enabled || _running) {
      return;
    }
    unawaited(
      _runTest(
        trigger: _Trigger.openFailed,
        notify: true,
        reload: true,
      ),
    );
  }

  /// 播放器实例释放时调用，避免静态回调继续指向已释放的控制器
  static void detach(Object owner) {
    if (!identical(_owner, owner)) {
      return;
    }
    _owner = null;
    _reload = null;
    _resetStallState();
  }

  static void _resetStallState() {
    _stallTimer?.cancel();
    _stallTimer = null;
    _stallStart = null;
    _stallEnds.clear();
  }

  static void _recordShortStall() {
    final now = DateTime.now();
    _stallEnds.removeWhere((time) => now.difference(time) > stallWindow);
    _stallEnds.add(now);
    if (_stallEnds.length >= stallCountThreshold) {
      _stallEnds.clear();
      unawaited(
        _runTest(
          trigger: _Trigger.stall,
          notify: true,
          reload: true,
        ),
      );
    }
  }

  static bool _canTrigger(_Trigger trigger, DateTime now) {
    if (trigger == _Trigger.startup) {
      return true;
    }
    final last = _lastAttempt;
    if (last == null) {
      return true;
    }
    final elapsed = now.difference(last);
    return switch (trigger) {
      _Trigger.stall => elapsed >= cooldown,
      _Trigger.openFailed => elapsed >= openFailedRetry,
      _Trigger.startup => true,
    };
  }

  static Future<void> _runTest({
    required _Trigger trigger,
    required bool notify,
    required bool reload,
  }) async {
    if (!enabled || _running) {
      return;
    }
    final now = DateTime.now();
    if (!_canTrigger(trigger, now)) {
      return;
    }
    _running = true;
    // 启动测速只是预热选节点，不能占用卡顿/打开失败场景的冷却时间：
    // 否则刚启动测过一次，几秒后播放卡顿会被 5 分钟冷却挡住
    if (trigger != _Trigger.startup) {
      _lastAttempt = now;
    }
    CdnSpeedTester? tester;
    try {
      tester = CdnSpeedTester(
        maxBytes: autoSampleBytes,
        maxDuration: autoSampleDuration,
        timeout: autoTimeout,
      );
      final sample = await tester.getSample();
      if (!enabled) {
        return;
      }
      final currentHost = VideoUtils.autoCdnHost;
      final candidates = _buildCandidates(sample, currentHost);
      if (candidates.isEmpty) {
        return;
      }
      final results = await _measureAll(
        tester,
        candidates,
        concurrency: trigger == _Trigger.startup
            ? startupConcurrency
            : stallConcurrency,
      );
      if (!enabled) {
        return;
      }
      final pick = _select(results, currentHost);
      if (pick == null || pick.host == currentHost) {
        return;
      }
      await _apply(
        pick,
        notify: notify,
        reload: reload,
      );
    } catch (e) {
      if (kDebugMode) {
        debugPrint('auto cdn switch failed: $e');
      }
    } finally {
      tester?.dispose();
      _running = false;
    }
  }

  static List<_Candidate> _buildCandidates(BaseItem sample, String? currentHost) {
    final seen = <String>{};
    final candidates = <_Candidate>[];
    for (final service in CDNService.values) {
      final host = service.host;
      if (host == null || host.isEmpty || !seen.add(host)) {
        continue;
      }
      final url = VideoUtils.getCdnUrl(
        sample.playUrls,
        defaultCDNService: service,
        applyCustomCDN: false,
      );
      if (Uri.tryParse(url)?.host != host) {
        // 例如 akamai 需要原始签名 URL，样本里没有对应节点时跳过
        continue;
      }
      candidates.add(_Candidate(host, url, service.desc));
    }
    if (currentHost != null &&
        currentHost.isNotEmpty &&
        seen.add(currentHost)) {
      final url = VideoUtils.getCdnUrl(
        sample.playUrls,
        customHost: currentHost,
        applyCustomCDN: false,
      );
      if (Uri.tryParse(url)?.host == currentHost) {
        candidates.add(_Candidate(currentHost, url, currentHost));
      }
    }
    return candidates;
  }

  static Future<List<_NodeResult>> _measureAll(
    CdnSpeedTester tester,
    List<_Candidate> candidates, {
    required int concurrency,
  }) async {
    final results = <_NodeResult>[];
    var next = 0;
    Future<void> worker() async {
      while (true) {
        final index = next++;
        if (index >= candidates.length) {
          return;
        }
        final candidate = candidates[index];
        final speed = await tester.measureMbps(candidate.url);
        results.add(
          _NodeResult(candidate.host, candidate.label, speed),
        );
      }
    }

    await Future.wait([
      for (var i = 0; i < concurrency && i < candidates.length; i++) worker(),
    ]);
    return results;
  }

  static _NodeResult? _select(List<_NodeResult> results, String? currentHost) {
    final valid = results.where((result) {
      final speed = result.speed;
      return speed != null && speed.isFinite && speed > 0;
    }).toList()..sort((a, b) => b.speed!.compareTo(a.speed!));
    if (valid.isEmpty) {
      return null;
    }
    final best = valid.first;
    if (currentHost == null || currentHost.isEmpty) {
      return best;
    }
    if (best.host == currentHost) {
      return null;
    }
    final current = valid.where((r) => r.host == currentHost).firstOrNull;
    if (current == null) {
      // 当前节点测速失败/不可用，直接换到可用的最快节点
      return best;
    }
    final currentSpeed = current.speed!;
    final bestSpeed = best.speed!;
    // 当前节点仍然很快时要求更大的提升才切，避免来回切换打断播放
    if (currentSpeed >= fastEnough &&
        bestSpeed < currentSpeed * strongSwitchRatio) {
      return null;
    }
    if (currentSpeed >= minUsefulSpeed &&
        bestSpeed < currentSpeed * switchRatio) {
      return null;
    }
    if (bestSpeed < minUsefulSpeed) {
      return null;
    }
    return best;
  }

  static Future<void> _apply(
    _NodeResult pick, {
    required bool notify,
    required bool reload,
  }) async {
    final host = pick.host;
    VideoUtils.autoCDN = true;
    VideoUtils.autoCdnHost = host;
    await GStorage.setting.put(SettingBoxKey.autoCDN, true);
    await GStorage.setting.put(SettingBoxKey.autoCdnHost, host);
    if (notify) {
      final label = CdnNodeStore.labelOf(host) ?? pick.label;
      SmartDialog.showToast(
        '网络卡顿，已自动切换到 $label'
        '（${pick.speed!.toStringAsPrecision(3)}MB/s）',
      );
    }
    if (reload) {
      // 调用方会在播放器仍缓冲时才真正重拉，已恢复播放则不打断
      _reload?.call();
    }
  }
}

enum _Trigger { startup, stall, openFailed }

final class _Candidate {
  const _Candidate(this.host, this.url, this.label);

  final String host;
  final String url;
  final String label;
}

final class _NodeResult {
  const _NodeResult(this.host, this.label, this.speed);

  final String host;
  final String label;
  final double? speed;
}
