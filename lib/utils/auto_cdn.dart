import 'dart:async';

import 'package:PiliPlus/models/common/video/cdn_type.dart';
import 'package:PiliPlus/models/video/play/url.dart';
import 'package:PiliPlus/utils/cdn_node_store.dart';
import 'package:PiliPlus/utils/cdn_speed_tester.dart';
import 'package:PiliPlus/utils/directed_cdn.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:PiliPlus/utils/video_utils.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart'
    show kDebugMode, debugPrint, visibleForTesting;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';

/// 自动 CDN：WiFi 与移动数据下都在可用节点里选最快的那个，并持久化。
///
/// 触发条件：
/// - 启动：开启自动 CDN 后，启动完成延迟 [startupDelay] 在后台静默测速一次；
/// - 换网：WiFi/移动数据切换后重新测速，旧网络的最快节点在新网络未必可用；
/// - 卡顿：连续缓冲达到 [stallThreshold]，或 [stallWindow] 内出现
///   [stallCountThreshold] 次不短于 [minStallForCount] 的缓冲；
/// - 打不开：播放器报告链接打开失败时立即测速，不等卡顿阈值；
/// - 卡顿触发受 [cooldown] 限制；打不开有独立的 [openFailedRetry] 重试间隔。
/// - 即使没开启自动 CDN，卡顿/打不开也会触发故障兜底，不会一直卡在坏节点。
///
/// 测速与选择：
/// - 候选为内置点播 CDN 节点 + 当前节点，并发小流量探测（每节点最多
///   [autoSampleBytes]、[autoSampleDuration]，首包后计时）；
/// - 定向流量模式只在官方国内云镜像里选；
/// - 取速度最高的可用节点；当前节点仍可用且新节点优势不足
///   （[switchRatio]/[strongSwitchRatio]）时保持当前节点，避免无谓切换；
/// - 当前节点测速失败或确认打不开时直接换到其余节点里最快的；
/// - 切换后写回设置，并把当前播放源改写到新 host 按原进度重拉；卡顿/换网
///   场景下播放已自行恢复则不打断，新节点在后续取流时生效。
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

  /// 测速并发数：不通的节点会一直等到 [autoTimeout]，并发太低会让故障
  /// 切换拖到十几秒；统一用 6 路，一轮全量测速最坏约 2~3 个超时周期。
  static const int startupConcurrency = 6;
  static const int stallConcurrency = 6;

  /// 速度阈值与切换迟滞（MB/s）
  // 选路不再设「当前够快就不切」的迟滞：每轮按综合分直接选第一。
  // 测速本身已包含 TTFB 与停顿扣分，平稳的节点会自然胜出。

  static Timer? _startupTimer;
  static Timer? _stallTimer;
  static DateTime? _stallStart;
  static final List<DateTime> _stallEnds = [];
  static DateTime? _lastAttempt;
  static DateTime? _lastOpenFailedAttempt;
  static bool _running = false;
  static _Trigger? _runningTrigger;
  static bool _pendingOpenFailed = false;
  static Object? _owner;
  static void Function(String host, bool force)? _reload;
  static String? _activeHost;
  // 应用级常驻监听，随进程存活，不随播放器释放。
  // ignore: cancel_subscriptions
  static StreamSubscription<List<ConnectivityResult>>? _networkSub;
  static Timer? _networkTimer;

  /// 故障兜底永远可用：即使没开「自动 CDN」、或在定向流量模式/WiFi 下，
  /// 当前节点打不开或卡死也会测速换到可用节点；定向模式只测官方镜像。
  static bool get enabled => true;

  /// 应用启动时调用：开启自动 CDN 则延迟后台测速一次；若已有播放，选中的
  /// 更快节点会立即重载当前视频。
  static void onAppStart() {
    _listenNetwork();
    if (!Pref.autoCDN) {
      return;
    }
    _startupTimer?.cancel();
    _startupTimer = Timer(startupDelay, () {
      _startupTimer = null;
      unawaited(
        _runTest(
          trigger: _Trigger.startup,
          notify: false,
          reload: true,
          currentHost: _activeHost,
        ),
      );
    });
  }

  /// 用户刚打开「自动 CDN」时立刻测一轮，不等启动定时器或下次卡顿。
  static void refreshNow({bool notify = true}) {
    _lastAttempt = null;
    unawaited(
      _runTest(
        trigger: _Trigger.manual,
        notify: notify,
        reload: true,
        currentHost: _activeHost,
        force: true,
      ),
    );
  }

  /// 网络切换（WiFi/移动数据/切卡）后重新测速：旧网络选出的最快节点在
  /// 新网络下可能不可达。仅在已开启自动 CDN 时主动重选，故障时仍会兜底。
  static void _listenNetwork() {
    if (_networkSub != null) {
      return;
    }
    try {
      _networkSub = Connectivity().onConnectivityChanged.listen((_) {
        _networkTimer?.cancel();
        _networkTimer = Timer(const Duration(milliseconds: 1200), () {
          _networkTimer = null;
          if (!Pref.autoCDN) {
            return;
          }
          _lastAttempt = null;
          unawaited(
            _runTest(
              trigger: _Trigger.network,
              notify: false,
              reload: true,
              currentHost: _activeHost,
            ),
          );
        });
      });
    } catch (_) {
      // 测试环境或平台不支持网络监听时忽略，不影响播放失败兜底。
    }
  }

  /// 播放器缓冲状态回调：记录卡顿并按阈值触发测速。
  /// [owner] 用于播放器释放时解绑；[reload] 在切换成功后按需重新拉流。
  static void onBufferingChanged(
    bool buffering, {
    Object? owner,
    void Function(String host, bool force)? reload,
    String? currentHost,
  }) {
    if (owner != null) {
      _owner = owner;
    }
    if (reload != null) {
      _reload = reload;
    }
    if (currentHost != null && currentHost.isNotEmpty) {
      _activeHost = currentHost;
    }
    if (!enabled) {
      _owner = null;
      _reload = null;
      _activeHost = null;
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
          currentHost: _activeHost,
        ),
      );
    });
  }

  /// 播放器报「链接打开失败」：不用等满阈值，直接测速
  static void onOpenFailed({
    Object? owner,
    String? currentHost,
    void Function(String host, bool force)? reload,
  }) {
    if (owner != null) {
      _owner = owner;
    }
    if (reload != null) {
      _reload = reload;
    }
    if (currentHost != null && currentHost.isNotEmpty) {
      _activeHost = currentHost;
    }
    if (_running) {
      // 启动/换网/卡顿测速进行中又报打不开：等当前轮结束立刻补一轮
      // 故障测速，不能被「正在测速」直接吞掉。
      if (_runningTrigger != _Trigger.openFailed) {
        _pendingOpenFailed = true;
      }
      return;
    }
    unawaited(
      _runTest(
        trigger: _Trigger.openFailed,
        notify: true,
        reload: true,
        currentHost: currentHost ?? _activeHost,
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
    _activeHost = null;
    _pendingOpenFailed = false;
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
          currentHost: _activeHost,
        ),
      );
    }
  }

  static bool _canTrigger(_Trigger trigger, DateTime now) {
    if (trigger == _Trigger.startup) {
      return true;
    }
    final last = _lastAttempt;
    if (trigger == _Trigger.openFailed) {
      final failedAt = _lastOpenFailedAttempt;
      return failedAt == null || now.difference(failedAt) >= openFailedRetry;
    }
    if (last == null) {
      return true;
    }
    final elapsed = now.difference(last);
    return switch (trigger) {
      _Trigger.stall => elapsed >= cooldown,
      _Trigger.openFailed => true,
      _Trigger.startup => true,
      _Trigger.network => true,
      _Trigger.manual => true,
    };
  }

  static Future<void> _runTest({
    required _Trigger trigger,
    required bool notify,
    required bool reload,
    String? currentHost,
    bool force = false,
  }) async {
    if (!enabled || _running) {
      return;
    }
    final now = DateTime.now();
    if (!force && !_canTrigger(trigger, now)) {
      return;
    }
    _running = true;
    _runningTrigger = trigger;
    // 启动测速只是预热选节点，不能占用卡顿/打开失败场景的冷却时间：
    // 否则刚启动测过一次，几秒后播放卡顿会被 5 分钟冷却挡住
    if (trigger != _Trigger.startup) {
      _lastAttempt = now;
      if (trigger == _Trigger.openFailed) {
        _lastOpenFailedAttempt = now;
      }
    }
    CdnSpeedTester? tester;
    try {
      if (trigger == _Trigger.network) {
        await VideoUtils.refreshNetworkType();
      }
      tester = CdnSpeedTester(
        maxBytes: autoSampleBytes,
        maxDuration: autoSampleDuration,
        timeout: autoTimeout,
      );
      final sample = await tester.getSample();
      if (!enabled) {
        return;
      }
      final host = currentHost ?? VideoUtils.autoCdnHost;
      final candidates = _buildCandidates(sample, host);
      if (candidates.isEmpty) {
        return;
      }
      final results = await _measureAll(
        tester,
        candidates,
        concurrency: trigger == _Trigger.startup || trigger == _Trigger.network
            ? startupConcurrency
            : stallConcurrency,
      );
      if (!enabled) {
        return;
      }
      final pick = _select(
        results,
        host,
        forceSwitch: trigger == _Trigger.openFailed,
      );
      if (pick == null) {
        return;
      }
      // 当前播放源恰好就是胜者、且设置里已经是它：没有变化，不必重载。
      if (pick.host == host && pick.host == VideoUtils.autoCdnHost) {
        return;
      }
      await _apply(
        pick,
        notify: notify,
        reload: reload,
        forceReload: trigger == _Trigger.openFailed,
        reason: switch (trigger) {
          _Trigger.openFailed => '当前 CDN 不可用',
          _Trigger.stall => '网络卡顿',
          _Trigger.manual => '已重新测速',
          _ => '',
        },
      );
    } catch (e) {
      if (kDebugMode) {
        debugPrint('auto cdn switch failed: $e');
      }
    } finally {
      tester?.dispose();
      _running = false;
      _runningTrigger = null;
      if (_pendingOpenFailed) {
        _pendingOpenFailed = false;
        // 真实播放失败优先于冷却时间：当前轮一结束立刻补测。
        unawaited(
          _runTest(
            trigger: _Trigger.openFailed,
            notify: true,
            reload: true,
            currentHost: _activeHost,
            force: true,
          ),
        );
      }
    }
  }

  static List<_Candidate> _buildCandidates(
    BaseItem sample,
    String? currentHost,
  ) {
    final seen = <String>{};
    final candidates = <_Candidate>[];
    for (final service in CDNService.values) {
      final host = service.host;
      if (host == null || host.isEmpty || !seen.add(host)) {
        continue;
      }
      // 定向流量下只在官方国内云镜像里择优，避免把免流流量切到非白名单节点。
      if (VideoUtils.directedActive && !DirectedCdn.isOfficialMirror(host)) {
        continue;
      }
      // 每个候选都必须有一条真实可下载的地址：用样本的 /upgcxcode/ 路径
      // 改写生成；akamai 需要自己的签名地址，样本里没有就跳过。
      final url = VideoUtils.urlForHost(sample.playUrls, host);
      if (url == null) {
        continue;
      }
      candidates.add(_Candidate(host, url, service.desc));
    }
    if (currentHost != null &&
        currentHost.isNotEmpty &&
        seen.add(currentHost) &&
        (!VideoUtils.directedActive ||
            DirectedCdn.isOfficialMirror(currentHost))) {
      final url = VideoUtils.urlForHost(sample.playUrls, currentHost);
      if (url != null) {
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
        final result = await tester.measureResult(candidate.url);
        results.add(
          _NodeResult(
            candidate.host,
            candidate.label,
            result.mbps,
            result.score,
            ttfbMs: result.ttfbMs,
            stallMs: result.stallMs,
            maxGapMs: result.maxGapMs,
          ),
        );
      }
    }

    await Future.wait([
      for (var i = 0; i < concurrency && i < candidates.length; i++) worker(),
    ]);
    return results;
  }

  /// 测试注入：把测速结果交给真实选路逻辑，返回选中节点与速度。
  @visibleForTesting
  static ({String host, double speed})? selectForTesting(
    List<({String host, double? speed})> results,
    String? currentHost, {
    bool forceSwitch = false,
  }) {
    final pick = _select(
      [
        for (final result in results)
          _NodeResult(
            result.host,
            result.host,
            result.speed,
            result.speed,
          ),
      ],
      currentHost,
      forceSwitch: forceSwitch,
    );
    if (pick == null) {
      return null;
    }
    return (host: pick.host, speed: pick.speed!);
  }

  /// 测试注入：直接比较综合分（含 TTFB 与停顿扣分后的排名分）。
  @visibleForTesting
  static ({String host, double speed})? selectMetricsForTesting(
    List<({String host, double? speed, double? score})> results,
    String? currentHost, {
    bool forceSwitch = false,
  }) {
    final pick = _select(
      [
        for (final result in results)
          _NodeResult(
            result.host,
            result.host,
            result.speed,
            result.score,
          ),
      ],
      currentHost,
      forceSwitch: forceSwitch,
    );
    return pick == null
        ? null
        : (host: pick.host, speed: pick.speed ?? pick.score!);
  }

  /// 从测速结果里挑出综合分最高的可用节点：有效吞吐越高、启动越快、
  /// 中途停顿越少越优先。没有「当前够快就不切」的迟滞，当前节点只有真的
  /// 排在第一名才保留；超时残片、失败与非正分一律不参与。
  ///
  /// [forceSwitch] 用于「当前节点打不开」：即使测速时它还能勉强下载，也强制
  /// 排除它，改选其余可用节点里最快的那个。
  static _NodeResult? _select(
    List<_NodeResult> results,
    String? currentHost, {
    bool forceSwitch = false,
  }) {
    final valid = results.where((result) {
      final score = result.score;
      if (score == null || !score.isFinite || score <= 0) {
        return false;
      }
      if (forceSwitch && result.host == currentHost) {
        return false;
      }
      return true;
    }).toList()..sort((a, b) => b.score!.compareTo(a.score!));
    if (valid.isEmpty) {
      return null;
    }
    return valid.first;
  }

  static Future<void> _apply(
    _NodeResult pick, {
    required bool notify,
    required bool reload,
    required bool forceReload,
    required String reason,
  }) async {
    final host = pick.host;
    VideoUtils.autoCDN = true;
    VideoUtils.autoCdnHost = host;
    await GStorage.setting.put(SettingBoxKey.autoCDN, true);
    await GStorage.setting.put(SettingBoxKey.autoCdnHost, host);
    if (notify) {
      final label = CdnNodeStore.labelOf(host) ?? pick.label;
      final prefix = reason.isEmpty ? '已自动切换' : reason;
      SmartDialog.showToast(
        '$prefix，已切换到 $label'
        '（${(pick.speed ?? pick.score!).toStringAsPrecision(3)}MB/s）',
      );
    }
    if (reload) {
      // 选中即生效：启动、换网、卡顿恢复后或用户手动重测，只要结果变了
      // 都让播放器按新节点重新取址续播，不等下一次卡顿。
      _reload?.call(host, forceReload);
    }
  }
}

enum _Trigger { startup, network, stall, openFailed, manual }

final class _Candidate {
  const _Candidate(this.host, this.url, this.label);

  final String host;
  final String url;
  final String label;
}

final class _NodeResult {
  const _NodeResult(
    this.host,
    this.label,
    this.speed,
    this.score, {
    this.ttfbMs,
    this.stallMs = 0,
    this.maxGapMs = 0,
  });

  final String host;
  final String label;
  /// 含建连/TTFB 的有效吞吐（MB/s），用于提示。
  final double? speed;
  /// 自动选路排名分；只有完整测完且为正的节点可参与。
  final double? score;
  final int? ttfbMs;
  final int stallMs;
  final int maxGapMs;
}
