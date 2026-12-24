import 'dart:async';

import 'package:PiliPlus/models/common/video/cdn_type.dart';
import 'package:PiliPlus/utils/cdn_node_store.dart';
import 'package:PiliPlus/utils/cdn_speed_tester.dart';
import 'package:PiliPlus/utils/directed_cdn.dart';
import 'package:PiliPlus/utils/download_budget.dart';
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
/// - 候选只保留内置境内点播节点 + 当前节点，海外/香港节点统一剔除；
/// - 两阶段淘汰赛：先并发小样本初赛，再让前 [finalistCount] 名下载
///   [finalSampleBytes] 大样本复赛，按持续吞吐与停顿决胜，避免短样本偶然性；
/// - 定向流量模式只在官方国内云镜像里选；
/// - 综合分 = 有效吞吐 / (1 + 累计停顿占比 + 最长冻住占比)，超时残片淘汰；
/// - 每轮按复赛综合分直接选第一，当前节点只有真的排在第一名才保留；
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

  /// 初赛：全部境内候选并发小样本，快速淘汰不通与明显慢的节点。
  static const int screenSampleBytes = 256 * 1024;
  static const Duration screenSampleDuration = Duration(milliseconds: 1500);
  static const Duration screenTimeout = Duration(seconds: 2);

  /// 复赛：初赛前 [finalistCount] 名换大样本复测，降低短样本的偶然性。
  /// 2MB 样本能跨过 TCP 慢启动，也能暴露「前几百 KB 很快、随后掉速」的节点。
  static const int finalSampleBytes = 2 * 1024 * 1024;
  static const Duration finalSampleDuration = Duration(seconds: 4);
  static const Duration finalTimeout = Duration(seconds: 5);
  static const int finalistCount = 3;

  /// 自动选路（包括初赛、复赛与拿不到播放地址时的样本请求）在任意
  /// [autoTrafficWindow] 内最多能收的媒体字节。它是网络层的硬上限，
  /// 不受失败重试、换网或打开失败补测影响。
  static const int autoTrafficAllowance = 32 * 1024 * 1024;
  static const Duration autoTrafficWindow = Duration(minutes: 5);

  /// 初赛并发数：境内约 13 个固定节点加当前节点，8 路两轮内跑完。
  static const int startupConcurrency = 8;
  static const int stallConcurrency = 8;

  /// 速度阈值与切换迟滞（MB/s）
  // 选路不再设「当前够快就不切」的迟滞：每轮按综合分直接选第一。
  // 测速本身已包含 TTFB 与停顿扣分，平稳的节点会自然胜出。

  static Timer? _startupTimer;
  static Timer? _stallTimer;
  static Timer? _openFailedTimer;
  static DateTime? _stallStart;
  static final List<DateTime> _stallEnds = [];
  static DateTime? _lastAttempt;
  static DateTime? _lastOpenFailedAttempt;
  static bool _running = false;
  static bool _pendingOpenFailed = false;
  static DateTime? _autoTrafficWindowStart;
  static int _autoTrafficBytes = 0;
  static Object? _owner;
  static Future<void> Function(String host, bool force)? _reload;
  static List<String>? Function()? _probeVideoUrls;
  static List<String>? Function()? _probeAudioUrls;
  static String? _activeHost;

  /// 播放器明确报过打不开的 host：一段时间内不再作为候选，避免测速能通
  /// 但真实播放失败的节点被下一轮重新选中，来回 ping-pong。
  static final Map<String, DateTime> _unhealthyHosts = {};
  static const Duration unhealthyTtl = Duration(minutes: 5);

  /// 测试注入：音频是否跟随自动节点；null 时按用户设置判断。
  @visibleForTesting
  static bool? debugAudioFollowsHost;

  /// 测试注入：是否处于定向流量生效状态；null 时读取 VideoUtils。
  @visibleForTesting
  static bool? debugDirectedActive;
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
    Future<void> Function(String host, bool force)? reload,
    String? currentHost,
    List<String>? Function()? videoUrls,
    List<String>? Function()? audioUrls,
  }) {
    if (owner != null) {
      _owner = owner;
    }
    if (reload != null) {
      _reload = reload;
    }
    if (videoUrls != null) {
      _probeVideoUrls = videoUrls;
    }
    if (audioUrls != null) {
      _probeAudioUrls = audioUrls;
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
      // 连续转圈本身就是真实播放失败：哪怕测速样本还能下载，也不能再
      // 选回这个节点，否则每轮都会「测速第一但播不出来」。
      final stalled = _activeHost;
      if (stalled != null && stalled.isNotEmpty) {
        _unhealthyHosts[stalled] = DateTime.now();
      }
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
    Future<void> Function(String host, bool force)? reload,
    List<String>? Function()? videoUrls,
    List<String>? Function()? audioUrls,
  }) {
    if (owner != null) {
      _owner = owner;
    }
    if (reload != null) {
      _reload = reload;
    }
    if (videoUrls != null) {
      _probeVideoUrls = videoUrls;
    }
    if (audioUrls != null) {
      _probeAudioUrls = audioUrls;
    }
    if (currentHost != null && currentHost.isNotEmpty) {
      _activeHost = currentHost;
      _unhealthyHosts[currentHost] = DateTime.now();
    }
    if (_running) {
      // 测速或「切换后重开」期间又报打不开：等本轮结束立刻补测，不能被
      // 「正在测速」吞掉，否则切到坏节点后要等满冷却期才有下一次机会。
      _pendingOpenFailed = true;
      return;
    }
    _startOpenFailedTest(currentHost ?? _activeHost);
  }

  /// 打开失败有独立的重试节奏。一次播放失败可能在短时间内连续上报多次，
  /// 不能每次都立即开测；预算耗尽时连定时重试也不发网络请求。
  static void _startOpenFailedTest(String? currentHost) {
    if (_running) {
      _pendingOpenFailed = true;
      return;
    }
    if (_openFailedTimer != null) return;
    final now = DateTime.now();
    if (!_canTrigger(_Trigger.openFailed, now)) return;
    if (!_allowAutoTraffic(now)) return;
    final last = _lastOpenFailedAttempt;
    final elapsed = last == null ? autoTrafficWindow : now.difference(last);
    if (elapsed >= openFailedRetry) {
      unawaited(
        _runTest(
          trigger: _Trigger.openFailed,
          notify: true,
          reload: true,
          currentHost: currentHost,
        ),
      );
    } else {
      _openFailedTimer?.cancel();
      _openFailedTimer = Timer(openFailedRetry - elapsed, () {
        _openFailedTimer = null;
        _startOpenFailedTest(_activeHost);
      });
    }
  }

  static bool _allowAutoTraffic(DateTime now) {
    final start = _autoTrafficWindowStart;
    if (start == null ||
        now.isBefore(start) ||
        now.difference(start) >= autoTrafficWindow) {
      _autoTrafficWindowStart = now;
      _autoTrafficBytes = 0;
    }
    return _autoTrafficBytes < autoTrafficAllowance;
  }

  /// 播放器实例释放时调用，避免静态回调继续指向已释放的控制器
  static void detach(Object owner) {
    if (!identical(_owner, owner)) {
      return;
    }
    _owner = null;
    _reload = null;
    _probeVideoUrls = null;
    _probeAudioUrls = null;
    _activeHost = null;
    _pendingOpenFailed = false;
    _openFailedTimer?.cancel();
    _openFailedTimer = null;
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
      final stalled = _activeHost;
      if (stalled != null && stalled.isNotEmpty) {
        _unhealthyHosts[stalled] = DateTime.now();
      }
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
    final last = _lastAttempt;
    if (last == null) {
      return true;
    }
    final elapsed = now.difference(last);
    return switch (trigger) {
      // 冷启动本身不应被后台重试放大；失败重试与网络唤醒使用同一个冷却期。
      _Trigger.stall || _Trigger.openFailed || _Trigger.startup ||
      _Trigger.network || _Trigger.manual => elapsed >= cooldown,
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
    if (!_canTrigger(trigger, now)) {
      return;
    }
    if (!_allowAutoTraffic(now)) {
      return;
    }
    _running = true;
    // 启动测速只是预热选节点，不能占用卡顿/打开失败场景的冷却时间：
    // 否则刚启动测过一次，几秒后播放卡顿会被 5 分钟冷却挡住
    if (trigger != _Trigger.startup) {
      _lastAttempt = now;
      if (trigger == _Trigger.openFailed) {
        _lastOpenFailedAttempt = now;
      }
    }
    final budget = DownloadBudget(autoTrafficAllowance);
    CdnSpeedTester? screener;
    CdnSpeedTester? finalTester;
    try {
      if (trigger == _Trigger.network) {
        await VideoUtils.refreshNetworkType();
      }
      // 新网络、用户手动重测、应用刚启动时重新给所有节点机会；只有真实
      // 播放失败留下的记录才在冷却期内生效。
      if (trigger == _Trigger.network ||
          trigger == _Trigger.manual ||
          trigger == _Trigger.startup) {
        _unhealthyHosts.clear();
      }
      screener = CdnSpeedTester(
        maxBytes: screenSampleBytes,
        maxDuration: screenSampleDuration,
        timeout: screenTimeout,
        budget: budget,
      );
      final host = currentHost ?? VideoUtils.autoCdnHost;
      // 优先实测当前视频/音频的真实签名地址；只有拿不到播放器当前源时
      // 才退回固定样本（此时只能校验视频，无法校验音频）。
      var videoUrls = _probeVideoUrls?.call();
      var audioUrls = _probeAudioUrls?.call();
      if (videoUrls == null || videoUrls.isEmpty) {
        final sample = await screener.getSample();
        videoUrls = sample.playUrls.toList(growable: false);
        audioUrls = null;
      }
      if (!enabled) {
        return;
      }
      final candidates = _buildCandidates(videoUrls, audioUrls, host);
      if (candidates.isEmpty) {
        return;
      }
      final screen = await _measureAll(
        screener,
        candidates,
        concurrency: trigger == _Trigger.startup || trigger == _Trigger.network
            ? startupConcurrency
            : stallConcurrency,
      );
      if (!enabled) {
        return;
      }
      final forceSwitch = trigger == _Trigger.openFailed;
      final finalists = _shortlist(
        screen,
        limit: finalistCount,
        currentHost: host,
        forceSwitch: forceSwitch,
      );
      _NodeResult? pick;
      if (finalists.isNotEmpty) {
        final finalTargets = [
          for (final result in finalists)
            candidates.firstWhere((c) => c.host == result.host),
        ];
        finalTester = CdnSpeedTester(
          maxBytes: finalSampleBytes,
          maxDuration: finalSampleDuration,
          timeout: finalTimeout,
          budget: budget,
        );
        final finals = await _measureAll(
          finalTester,
          finalTargets,
          concurrency: finalTargets.length,
        );
        if (!enabled) {
          return;
        }
        pick = _selectFinal(
          finals,
          screen,
          host,
          forceSwitch: forceSwitch,
        );
      } else {
        pick = _select(screen, host, forceSwitch: forceSwitch);
      }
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
      _autoTrafficBytes += budget.usedBytes;
      finalTester?.dispose();
      screener?.dispose();
      _running = false;
      if (_pendingOpenFailed && _allowAutoTraffic(DateTime.now())) {
        _pendingOpenFailed = false;
        _startOpenFailedTest(_activeHost);
      }
    }
  }

  static List<_Candidate> _buildCandidates(
    List<String> videoUrls,
    List<String>? audioUrls,
    String? currentHost,
  ) {
    final now = DateTime.now();
    _unhealthyHosts.removeWhere(
      (_, failedAt) => now.difference(failedAt) >= unhealthyTtl,
    );
    final seen = <String>{};
    final candidates = <_Candidate>[];
    final directedActive = debugDirectedActive ?? VideoUtils.directedActive;
    final audioFollowsHost =
        debugAudioFollowsHost ??
        (audioUrls != null &&
            audioUrls.isNotEmpty &&
            (!VideoUtils.disableAudioCDN || directedActive));
    String? audioUrlFor(String host) {
      final urls = audioUrls;
      if (!audioFollowsHost || urls == null) {
        return null;
      }
      return VideoUtils.urlForHost(urls, host);
    }

    // 只用境内节点：海外/香港节点在境内网络下延迟高、抖动大，已从枚举标记。
    for (final service in CDNService.domestic) {
      final host = service.host;
      if (host == null || host.isEmpty || !seen.add(host)) {
        continue;
      }
      if (_unhealthyHosts.containsKey(host)) {
        continue;
      }
      // 定向流量下只在官方国内云镜像里择优，避免把免流流量切到非白名单节点。
      if (directedActive && !DirectedCdn.isOfficialMirror(host)) {
        continue;
      }
      // 每个候选都必须有一条真实可下载的地址：用样本的 /upgcxcode/ 路径
      // 改写生成；akamai 需要自己的签名地址，样本里没有就跳过。
      final url = VideoUtils.urlForHost(videoUrls, host);
      if (url == null) {
        continue;
      }
      final audioUrl = audioUrlFor(host);
      if (audioFollowsHost && audioUrl == null) {
        // 当前音频地址无法迁移到这个节点，切过去只会让音频 403/卡住。
        continue;
      }
      candidates.add(_Candidate(host, url, audioUrl, service.desc));
    }
    if (currentHost != null &&
        currentHost.isNotEmpty &&
        seen.add(currentHost) &&
        !CdnNodeStore.isOverseasHost(currentHost) &&
        !_unhealthyHosts.containsKey(currentHost) &&
        (!directedActive || DirectedCdn.isOfficialMirror(currentHost))) {
      final url = VideoUtils.urlForHost(videoUrls, currentHost);
      if (url != null) {
        final audioUrl = audioUrlFor(currentHost);
        if (!(audioFollowsHost && audioUrl == null)) {
          candidates.add(_Candidate(currentHost, url, audioUrl, currentHost));
        }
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
        // 视频和音频都测：只有其中一个能下载的节点，切过去照样播不出来。
        final result = await tester.measurePair(
          videoUrl: candidate.url,
          audioUrl: candidate.audioUrl,
        );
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
  static List<String> candidateHostsForTesting({
    required List<String> videoUrls,
    List<String>? audioUrls,
    String? currentHost,
    bool clearFailures = true,
  }) {
    if (clearFailures) {
      _unhealthyHosts.clear();
    }
    final previousAudioFollows = debugAudioFollowsHost;
    final previousDirected = debugDirectedActive;
    debugDirectedActive = false;
    if (audioUrls != null) {
      debugAudioFollowsHost = true;
    }
    try {
      return [
        for (final candidate in _buildCandidates(
          videoUrls,
          audioUrls,
          currentHost,
        ))
          candidate.host,
      ];
    } finally {
      debugAudioFollowsHost = previousAudioFollows;
      debugDirectedActive = previousDirected;
    }
  }

  /// 测试注入：模拟播放器对某个节点报打不开/持续转圈。
  @visibleForTesting
  static void markUnhealthyForTesting(String host) {
    _unhealthyHosts[host] = DateTime.now();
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

  /// 测试注入：初赛按综合分取前 [limit] 名，返回晋级节点的 host。
  @visibleForTesting
  static List<String> shortlistForTesting(
    List<({String host, double? speed, double? score})> results, {
    int limit = finalistCount,
    String? currentHost,
    bool forceSwitch = false,
  }) {
    final shortlist = _shortlist(
      [
        for (final result in results)
          _NodeResult(result.host, result.host, result.speed, result.score),
      ],
      limit: limit,
      currentHost: currentHost,
      forceSwitch: forceSwitch,
    );
    return [for (final result in shortlist) result.host];
  }

  /// 测试注入：复赛从大样本结果中决胜，全失败时退回初赛结果。
  @visibleForTesting
  static ({String host, double speed})? selectTournamentForTesting({
    required List<({String host, double? speed, double? score})> screen,
    required List<({String host, double? speed, double? score})> finals,
    String? currentHost,
    bool forceSwitch = false,
  }) {
    final pick = _selectFinal(
      [
        for (final result in finals)
          _NodeResult(result.host, result.host, result.speed, result.score),
      ],
      [
        for (final result in screen)
          _NodeResult(result.host, result.host, result.speed, result.score),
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
    final valid = _ranked(results, currentHost, forceSwitch: forceSwitch);
    return valid.isEmpty ? null : valid.first;
  }

  /// 按综合分从高到低筛出有效节点：超时残片、失败、非正分一律淘汰；
  /// [forceSwitch] 用于「当前节点打不开」，此时强制排除当前节点。
  static List<_NodeResult> _ranked(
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
    return valid;
  }

  /// 初赛晋级：只取综合分最高的前 [limit] 名进入大样本复测。
  static List<_NodeResult> _shortlist(
    List<_NodeResult> results, {
    required int limit,
    String? currentHost,
    bool forceSwitch = false,
  }) {
    return _ranked(
      results,
      currentHost,
      forceSwitch: forceSwitch,
    ).take(limit).toList(growable: false);
  }

  /// 复赛决胜：复测中完整下载完大样本的节点里取综合分第一。复赛全部超时/
  /// 失败时退回初赛最佳有效节点，避免因为一次瞬时波动无节点可选。
  static _NodeResult? _selectFinal(
    List<_NodeResult> finals,
    List<_NodeResult> screen,
    String? currentHost, {
    bool forceSwitch = false,
  }) {
    final ranked = _ranked(finals, currentHost, forceSwitch: forceSwitch);
    if (ranked.isNotEmpty) {
      return ranked.first;
    }
    return _select(screen, currentHost, forceSwitch: forceSwitch);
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
      await _reload?.call(host, forceReload);
    }
  }
}

enum _Trigger { startup, network, stall, openFailed, manual }

final class _Candidate {
  const _Candidate(this.host, this.url, this.audioUrl, this.label);

  final String host;
  final String url;
  final String? audioUrl;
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
