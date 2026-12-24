import 'dart:async';

import '../lib/plugin/pl_player/playback_diagnostics.dart';

/// 纯 Dart 回归检查：不依赖 Flutter 原生 hooks，可直接 `dart run` 本文件。
void expect(bool condition, String message) {
  if (!condition) throw StateError('检查失败：$message');
}

void checkSanitizer() {
  const secret = 'TOP_SECRET_VALUE';
  final endpoint = PlaybackDiagnostics.describeEndpoint(
    'https://user:pass@upos-sz-mirrorali.bilivideo.com:8443/upgcxcode/secret-file.m4s?token=$secret#frag',
  );
  expect(endpoint == 'https://upos-sz-mirrorali.bilivideo.com:8443/….m4s', '端点只保留主机、端口和后缀：$endpoint');
  expect(!endpoint.contains('secret'), '端点不含路径或凭据');
  expect(PlaybackDiagnostics.describeEndpoint(null) == '无', '空地址');
  expect(PlaybackDiagnostics.describeEndpoint('edl://abc') == '内联媒体(edl)', 'edl 不显示内容');
  expect(PlaybackDiagnostics.describeEndpoint('file:///private/movie.mp4') == '非HTTP地址', '本地地址不显示路径');
  final raw = 'GET https://cdn.example/private/uuid.mp4?token=$secret&sig=$secret\r\n'
      'Cookie: SESSDATA=$secret; bili_jct=$secret\r\n'
      'Authorization: Bearer $secret\r\n'
      '{"access_key": "$secret", "signature": "$secret", "key": "$secret"}\n'
      '失败原因 timeout';
  final clean = PlaybackDiagnostics.sanitizeForLog(raw);
  expect(!clean.contains(secret), 'URL、Cookie、Bearer、JSON 凭据全部脱敏：$clean');
  expect(!clean.contains('private') && !clean.contains('uuid.mp4'), 'URL 路径不落盘');
  expect(clean.contains('https://cdn.example/….mp4'), '仍保留可诊断的主机与后缀');
  expect(!clean.contains('\r') && !clean.contains('\n'), '日志始终单行');
  expect(PlaybackDiagnostics.sanitizeForLog('x' * 500).length == 360, '长度上限包含省略号');
  expect(PlaybackDiagnostics.sanitizeForLog('abc', maxLength: 0).isEmpty, '零上限安全');
  print('[OK] 端点与凭据脱敏');
}

PlaybackDiagnostics makeDiag(List<String> out, DateTime Function() clock) => PlaybackDiagnostics(
  write: out.add,
  clock: clock,
  stallThreshold: const Duration(milliseconds: 30),
  openWaitThreshold: const Duration(milliseconds: 25),
  repeatInterval: const Duration(milliseconds: 20),
);

void open(PlaybackDiagnostics diag, {bool onlyAudio = false}) => diag.onOpenRequested(
  videoSource: 'https://actual.example/private/video.m4s?token=SECRET',
  audioSource: onlyAudio ? 'https://audio.example/private/audio.m4s?token=SECRET' : null,
  originalVideoUrls: const ['https://api.example/1/video.m4s?token=SECRET', 'https://mirror.example/2/video.m4s?token=SECRET'],
  originalAudioUrls: const [],
  isLive: false,
  onlyAudio: onlyAudio,
  cdnRoute: '官方镜像',
  cdnSetting: 'backupUrl',
  directedTraffic: false,
  directedActive: false,
);

Future<void> checkLifecycle() async {
  final out = <String>[];
  var now = DateTime(2026, 12, 24, 12);
  final diag = makeDiag(out, () => now);
  open(diag);
  expect(out.length == 1 && out.single.contains('请求打开网络媒体'), '打开即有一条诊断');
  expect(out.single.contains('非候选原串(已改写)') && out.single.contains('候选视频=2条/主机2个'), '记录实际端点和服务端候选');
  expect(!out.single.contains('SECRET') && !out.single.contains('/private/'), '打开日志不泄漏签名路径');
  expect(diag.isActive, '打开后诊断处于活跃状态');
  now = now.add(const Duration(milliseconds: 25));
  await Future<void>.delayed(const Duration(milliseconds: 36));
  expect(out.any((e) => e.contains('打开等待偏慢')), '5 秒级阈值（测试缩短为 25ms）触发打开偏慢');
  diag.onPlaying(true);
  expect(diag.isActive, '单纯打开慢不结束诊断');
  now = now.add(const Duration(milliseconds: 55));
  await Future<void>.delayed(const Duration(milliseconds: 45));
  expect(out.any((e) => e.contains('慢/无进展') && e.contains('进度=0.0s')), '播放态无新进度触发慢连接诊断');
  diag.onPlaying(false);
  expect(out.last.contains('暂停播放'), '暂停本身留有记录');
  final count = out.length;
  now = now.add(const Duration(milliseconds: 100));
  await Future<void>.delayed(const Duration(milliseconds: 60));
  expect(out.length == count, '暂停后不再打印慢连接');
  diag.onPlaying(true);
  now = now.add(const Duration(milliseconds: 10));
  diag.onPosition(const Duration(seconds: 1));
  diag.onBuffer(const Duration(seconds: 2));
  diag.onBuffering(true);
  diag.onBuffering(false);
  expect(out.any((e) => e.contains('开始缓冲')) && out.any((e) => e.contains('缓冲结束')), '记录缓冲开关与连续等待时长');
  diag.onCompleted();
  expect(!diag.isActive, '完成后释放观察');
  final done = out.length;
  now = now.add(const Duration(seconds: 10));
  await Future<void>.delayed(const Duration(milliseconds: 60));
  expect(out.length == done, '结束后所有诊断定时器停止');
  diag.onClosed('重复关闭');
  diag.onPlaying(true);
  expect(out.length == done, '结束后迟到事件不写日志');
  print('[OK] 打开等待、卡顿、暂停、缓冲、结束与定时器');
}

Future<void> checkMpvAndRecovery() async {
  final out = <String>[];
  var now = DateTime(2026, 12, 24, 12);
  final diag = makeDiag(out, () => now);
  open(diag);
  for (var i = 0; i < 10; i++) {
    diag.onMpvLog(prefix: 'ffmpeg', level: 'warn', text: 'Opening https://cdn.example/private/sig123?token=THE_SECRET failed: connection reset $i');
  }
  expect(out.where((e) => e.contains('mpv 网络警告')).length == 4, '同签名最多四条，防重复刷屏');
  expect(out.where((e) => e.contains('THE_SECRET') || e.contains('private') || e.contains('sig123')).isEmpty, 'mpv 原始日志同样脱敏');
  diag.onMpvLog(prefix: 'vd', level: 'info', text: 'Using hardware decoding');
  diag.onMpvLog(prefix: 'cplayer', level: 'warn', text: 'Audio device not found');
  expect(!out.any((e) => e.contains('hardware decoding') || e.contains('Audio device')), '非网络噪声不落盘');
  diag.onMpvLog(prefix: 'tcp', level: 'info', text: 'Connected to server');
  expect(out.any((e) => e.contains('mpv 网络信息') && e.contains('tcp')), '保留真实网络阶段');
  diag.onPlayerError('Failed to open https://cdn.example/private/x.m4s?token=THE_SECRET', isBuffering: true, bufferedMs: 0, positionMs: 0);
  expect(out.any((e) => e.contains('播放器报错') && e.contains('当前缓冲中=是') && e.contains('缓冲区=0.0s')), '报错记录当时的缓冲和进度');
  expect(!out.any((e) => e.contains('THE_SECRET') || e.contains('/private/x')), '播放器错误脱敏');
  diag.onRecoveryDecision('缓冲中且缓冲区为 0：提示并重开当前媒体');
  expect(out.any((e) => e.contains('重试判定') && e.contains('提示并重开当前媒体')), '记录重试决定');
  diag.onClosed('测试关闭');
  expect(out.any((e) => e.contains('已省略') && e.contains('6 条')), '结束前汇总被配额省略的条数');
  expect(out.every((e) => e.startsWith('[播放诊断] #1 +') && !e.contains('\n') && !e.contains('\r')), '每条为单行且带尝试编号与耗时');
  final before = out.length;
  open(diag, onlyAudio: true);
  expect(out.length == before + 1 && out.last.startsWith('[播放诊断] #2 +0ms'), '关闭后再重开分配新编号，不重复结算已结束的周期');
  expect(out.last.contains('通道=仅音频'), '注明音频通道');
  diag.onOpenFailed(Exception('https://cdn.example/private/fail.m4s?token=THE_SECRET timed out'));
  expect(!diag.isActive && out.last.contains('打开媒体异常') && out.last.contains('timed out'), '底层打开异常持久化并结束计时');
  expect(!out.last.contains('THE_SECRET') && !out.last.contains('/private/fail'), '打开异常不含签名路径');
  print('[OK] mpv 过滤/配额、播放器报错、重试判定与重试编号');
}

Future<void> checkRetryAttempt() async {
  final out = <String>[];
  var now = DateTime(2026, 12, 24, 12);
  final diag = makeDiag(out, () => now);
  open(diag);
  diag.onPlaying(true);
  diag.onPosition(const Duration(seconds: 8));
  now = now.add(const Duration(milliseconds: 20));
  diag.onRetryRequested('错误后重开');
  expect(out.last.startsWith('[播放诊断] #2 +0ms | 重新打开当前媒体 | 触发=错误后重开'), '重试另起编号并重置耗时');
  expect(!out.last.contains('SECRET'), '重试日志不带媒体链接');
  expect(diag.isActive, '等待重试结果期间仍观察');
  // 上一次尝试的慢检测已取消，新的慢检测从重试时刻起算。
  now = now.add(const Duration(milliseconds: 30));
  await Future<void>.delayed(const Duration(milliseconds: 45));
  final slow = out.where((e) => e.contains('慢/无进展')).toList();
  expect(slow.isNotEmpty && slow.every((e) => e.startsWith('[播放诊断] #2 +30ms')), '旧定时器不串入新尝试，新尝试独立检测无进展：$slow');
  diag.onClosed('测试结束');
  final done = out.length;
  diag.onRetryRequested('结束后迟到重试');
  expect(out.length == done, '已结束的媒体不再开新尝试');
  now = now.add(const Duration(seconds: 5));
  await Future<void>.delayed(const Duration(milliseconds: 45));
  expect(out.length == done, '重试诊断关闭后无残留定时器');
  print('[OK] 重试另起编号、重新计时和旧定时器清理');
}

Future<void> main() async {
  checkSanitizer();
  await checkLifecycle();
  await checkMpvAndRecovery();
  await checkRetryAttempt();
  print('PASS: playback diagnostics pure-Dart checks');
}
