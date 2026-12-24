import 'dart:async';

/// 播放链路的轻量诊断记录器。
///
/// 只把「实际用了哪条线路、等了多久、失败原因、是否重试」写入应用日志，
/// 不参与选路，也不会发探测请求。地址只保留协议、主机、端口和媒体后缀；
/// 路径、查询串、签名及请求头一律不落盘。每个媒体打开周期都有独立编号和
/// 预算，避免 mpv 重复刷日志拖慢播放或无限占满日志文件。
class PlaybackDiagnostics {
  PlaybackDiagnostics({
    required this.write,
    DateTime Function()? clock,
    this.stallThreshold = const Duration(seconds: 3),
    this.openWaitThreshold = const Duration(seconds: 5),
    this.repeatInterval = const Duration(seconds: 5),
  }) : _now = clock ?? DateTime.now;

  final void Function(String message) write;
  final DateTime Function() _now;
  final Duration stallThreshold;
  final Duration openWaitThreshold;
  final Duration repeatInterval;

  static const int _maxMpvErrors = 30;
  static const int _maxMpvWarnings = 16;
  static const int _maxMpvInfo = 12;
  static const int _maxPlayerErrors = 24;
  static const int _maxLifecycle = 80;
  static const int _maxSameSignature = 4;

  int _nextAttempt = 0;
  int? _attempt;
  DateTime? _openedAt;
  bool _active = false;
  bool _finished = false;
  bool _isLive = false;
  bool _buffering = false;
  bool _wantPlay = false;
  bool _hadPlaying = false;
  bool _firstProgressLogged = false;
  bool _durationLogged = false;
  Duration _position = Duration.zero;
  Duration _buffered = Duration.zero;
  DateTime? _progressAt;
  DateTime? _bufferingSince;
  Timer? _openWaitTimer;
  Timer? _slowTimer;

  final Map<String, int> _signatureCounts = {};
  int _mpvErrorCount = 0;
  int _mpvWarningCount = 0;
  int _mpvInfoCount = 0;
  int _playerErrorCount = 0;
  int _lifecycleCount = 0;
  int _dropped = 0;

  static final RegExp _urlPattern = RegExp(
    r'''https?://[^\s<>"']+''',
    caseSensitive: false,
  );
  static final RegExp _mediaExtension = RegExp(
    r'\.([a-zA-Z0-9]{1,5})$',
  );
  static final RegExp _networkText = RegExp(
    r'(https?://|\btcp\b|\btls\b|\bssl\b|mbedtls|handshake|socket|connect|'
    r'timed? ?out|reconnect|redirect|resolv|\bdns\b|broken pipe|'
    r'connection reset|read error|write error|failed to open|could not open|'
    r'unable to open|opening |probing|\bstreaming\b|network|http error|'
    r'response code|server returned|invalid data found|end of file|\beof\b|'
    r'manifest|m3u8|segments?)',
    caseSensitive: false,
  );
  static final RegExp _networkPrefix = RegExp(
    r'^(ffmpeg|tcp|http|https|tls|ssl|network|hls|lavf|stream|demux|cache)',
    caseSensitive: false,
  );

  bool get isActive => _active && !_finished;

  /// 生成可写入日志的端点：不含路径、查询参数或签名。
  static String describeEndpoint(String? raw) {
    if (raw == null || raw.trim().isEmpty) return '无';
    final value = raw.trim();
    if (value.startsWith('edl://')) return '内联媒体(edl)';
    final uri = Uri.tryParse(value);
    if (uri == null || uri.host.isEmpty) return '非HTTP地址';
    if (uri.scheme != 'http' && uri.scheme != 'https') {
      return '${uri.scheme}地址';
    }
    final port = uri.hasPort ? ':${uri.port}' : '';
    final ext = _mediaExtension.firstMatch(uri.path)?[1]?.toLowerCase();
    return '${uri.scheme}://${uri.host.toLowerCase()}$port${ext == null ? '' : '/….$ext'}';
  }

  /// 去掉日志文本里的 URL 路径/参数、凭据与换行，并限制单行长度。
  static String sanitizeForLog(String raw, {int maxLength = 360}) {
    // 请求头可能跨越多行：先整段抹掉，避免只清掉第一个 Cookie/第一个值。
    var text = raw.replaceAllMapped(
      RegExp(
        r'\b(set-cookie|cookie|authorization|proxy-authorization)\s*[:=][^\r\n]*',
        caseSensitive: false,
      ),
      (match) => '${match[1]}=***',
    );
    text = text.replaceAll(RegExp(r'[\r\n\t]+'), ' ').trim();
    text = text.replaceAllMapped(_urlPattern, (match) {
      var token = match[0]!;
      final trailing = RegExp(r'[,;.)\]]+$').firstMatch(token)?[0] ?? '';
      if (trailing.isNotEmpty) {
        token = token.substring(0, token.length - trailing.length);
      }
      return '${describeEndpoint(token)}$trailing';
    });
    text = text.replaceAllMapped(
      RegExp(
        // JSON 的键可能带引号，日志中的值也可能是带引号或被截断的片段。
        // 只抹值、保留键名，便于区分是签名、Cookie 还是会话凭据泄露。
        r'''(?<![A-Za-z0-9_-])(["']?)(authorization|cookie|set-cookie|proxy-authorization|token|access[_-]?key|refresh[_-]?token|session(?:id)?|signature|sig|expires|key|csrf|sessdata|bili_jct)\1\s*[:=]\s*(?:Bearer\s+)?(?:"[^"]*"|'[^']*'|[^\s,;&}]+)''',
        caseSensitive: false,
      ),
      (match) => '${match[2]}=***',
    );
    text = text.replaceAll(
      RegExp(r'\bBearer\s+[A-Za-z0-9._~+/=-]+', caseSensitive: false),
      'Bearer ***',
    );
    if (text.length > maxLength) {
      text = maxLength <= 0 ? '' : '${text.substring(0, maxLength - 1)}…';
    }
    return text;
  }

  String _elapsedText() {
    final openedAt = _openedAt;
    if (openedAt == null) return '?';
    return '${_now().difference(openedAt).inMilliseconds.clamp(0, 1 << 31)}ms';
  }

  String _seconds(Duration duration) =>
      '${(duration.inMilliseconds / 1000).toStringAsFixed(1)}s';

  void _emit(String message) {
    write('[播放诊断] #${_attempt ?? '-'} +${_elapsedText()} | $message');
  }

  void _lifecycle(String message) {
    if (_lifecycleCount >= _maxLifecycle) {
      _dropped++;
      return;
    }
    _lifecycleCount++;
    _emit(message);
  }

  void _flushDropped() {
    final dropped = _dropped;
    if (dropped == 0) return;
    _dropped = 0;
    _emit('已省略 $dropped 条重复或超出单次配额的诊断');
  }

  String _origin(String? actual, List<String>? original) {
    if (actual == null || actual.isEmpty) return '无';
    if (original == null) return '未保留服务端候选';
    final index = original.indexOf(actual);
    return index >= 0 ? '服务端原候选#${index + 1}' : '非候选原串(已改写)';
  }

  String _candidateHosts(List<String>? urls) {
    if (urls == null || urls.isEmpty) return '未提供';
    final hosts = <String>{};
    for (final url in urls) {
      final host = Uri.tryParse(url)?.host.toLowerCase();
      if (host != null && host.isNotEmpty) hosts.add(host);
    }
    final shown = hosts.take(4).join(', ');
    return '${urls.length}条/主机${hosts.length}个[$shown${hosts.length > 4 ? ', …' : ''}]';
  }

  void _cancelTimers() {
    _openWaitTimer?.cancel();
    _openWaitTimer = null;
    _slowTimer?.cancel();
    _slowTimer = null;
  }

  String _stateSnapshot() {
    final buffer = _bufferingSince;
    final bufferingFor = buffer == null
        ? '0.0s'
        : _seconds(_now().difference(buffer));
    return '进度=${_seconds(_position)} 已缓冲=${_seconds(_buffered)} '
        '缓冲中=${_buffering ? '是' : '否'} 本次连续缓冲=$bufferingFor';
  }

  /// 一个新的网络媒体即将交给播放器。每次重开都会分配新编号并重置计时。
  void onOpenRequested({
    required String videoSource,
    required String? audioSource,
    required List<String>? originalVideoUrls,
    required List<String>? originalAudioUrls,
    required bool isLive,
    required bool onlyAudio,
    required String cdnRoute,
    required String cdnSetting,
    required bool directedTraffic,
    required bool directedActive,
  }) {
    if (_active) _finish('切换到新的媒体');
    _beginAttempt(isLive: isLive);
    final audioMode = onlyAudio
        ? '仅音频'
        : audioSource == null || audioSource.isEmpty
        ? '仅视频'
        : '视频+音频';
    final directed = !directedTraffic
        ? '关闭'
        : directedActive
        ? '开启且当前生效'
        : '开启但当前网络不生效';
    _emit(
      '请求打开网络媒体 | 类型=${isLive ? '直播' : '点播'} 通道=$audioMode '
      '视频=${describeEndpoint(videoSource)}(${_origin(videoSource, originalVideoUrls)}) '
      '音频=${describeEndpoint(audioSource)}(${_origin(audioSource, originalAudioUrls)}) '
      '选路=${sanitizeForLog(cdnRoute, maxLength: 100)} '
      'CDN设置=$cdnSetting 定向=$directed '
      '候选视频=${_candidateHosts(originalVideoUrls)} '
      '候选音频=${_candidateHosts(originalAudioUrls)}',
    );
    if (openWaitThreshold > Duration.zero) {
      _openWaitTimer = Timer(openWaitThreshold, _checkOpenWait);
    }
  }

  void _beginAttempt({required bool isLive}) {
    _attempt = ++_nextAttempt;
    _openedAt = _now();
    _active = true;
    _finished = false;
    _isLive = isLive;
    _buffering = false;
    _wantPlay = false;
    _hadPlaying = false;
    _firstProgressLogged = false;
    _durationLogged = false;
    _position = Duration.zero;
    _buffered = Duration.zero;
    _progressAt = null;
    _bufferingSince = null;
    _signatureCounts.clear();
    _mpvErrorCount = 0;
    _mpvWarningCount = 0;
    _mpvInfoCount = 0;
    _playerErrorCount = 0;
    _lifecycleCount = 0;
    _dropped = 0;
  }

  /// 同一媒体被 refreshPlayer 重新交给 mpv 时，另起一次尝试并重新计时。
  /// 不重新读取选路设置、不发起任何请求，只记录这次重开发生在哪个阶段。
  void onRetryRequested(String trigger) {
    if (!isActive) return;
    _flushDropped();
    _cancelTimers();
    _beginAttempt(isLive: _isLive);
    // 调用方紧接着会 _rawPlay；不假设 media_kit 一定再次发出 playing=true。
    // 从重开时刻起观察无进展，避免漏记重试后仍然卡住的连接。
    _wantPlay = true;
    _armSlowWatch();
    _emit('重新打开当前媒体 | 触发=$trigger');
    if (openWaitThreshold > Duration.zero) {
      _openWaitTimer = Timer(openWaitThreshold, _checkOpenWait);
    }
  }

  void _checkOpenWait() {
    _openWaitTimer = null;
    if (!isActive || _hadPlaying) return;
    _lifecycle('打开等待偏慢 | 尚未进入播放态 已等待=${_elapsedText()} ${_stateSnapshot()}');
    _openWaitTimer = Timer(repeatInterval, _checkOpenWait);
  }

  /// 播放器底层打开媒体抛出的异常：之前只有调试构建能看到。
  void onOpenFailed(Object error) {
    if (!isActive) return;
    _finish('打开媒体异常 | ${sanitizeForLog(error.toString())}');
  }

  /// 可以主动结束记录，例如切换本地文件、释放播放器。
  void onClosed(String reason) {
    if (!_active || _finished) return;
    _finish(reason);
  }

  void _finish(String reason) {
    if (_finished) return;
    _finishTimersAndFlush(reason);
  }

  void _finishTimersAndFlush(String reason) {
    _cancelTimers();
    _finished = true;
    _emit('$reason | ${_stateSnapshot()}');
    _flushDropped();
  }

  void onPlaying(bool playing) {
    if (!isActive) return;
    if (playing) {
      _wantPlay = true;
      _openWaitTimer?.cancel();
      _openWaitTimer = null;
      if (!_hadPlaying) {
        _hadPlaying = true;
        _lifecycle('进入播放态 | 距本次打开 ${_elapsedText()} ${_stateSnapshot()}');
      }
      _armSlowWatch();
    } else {
      _wantPlay = false;
      _slowTimer?.cancel();
      _slowTimer = null;
      if (_hadPlaying) {
        _lifecycle('暂停播放 | 距本次打开 ${_elapsedText()} ${_stateSnapshot()}');
      }
    }
  }

  void onCompleted() {
    if (!isActive) return;
    _wantPlay = false;
    _cancelTimers();
    _lifecycle('播放完成 | ${_stateSnapshot()}');
    _finishTimersAndFlush('本次媒体结束');
  }

  void onBuffering(bool buffering) {
    if (!isActive || _buffering == buffering) return;
    _buffering = buffering;
    if (buffering) {
      _bufferingSince = _now();
      _lifecycle('开始缓冲 | ${_stateSnapshot()}');
      if (_wantPlay) _armSlowWatch();
    } else {
      final since = _bufferingSince;
      final duration = since == null ? Duration.zero : _now().difference(since);
      _slowTimer?.cancel();
      _slowTimer = null;
      _lifecycle('缓冲结束 | 本次连续缓冲=${_seconds(duration)} | ${_stateSnapshot()}');
      _bufferingSince = null;
      // 缓冲标记消失不等于已经恢复出画面，继续观察真实播放进度。
      if (_wantPlay) _armSlowWatch();
    }
  }

  void onBuffer(Duration buffered) {
    _buffered = buffered;
  }

  void onPosition(Duration position) {
    if (!isActive || position == _position) return;
    final advanced = position > _position;
    _position = position;
    _progressAt = _now();
    if (advanced) {
      _openWaitTimer?.cancel();
      _openWaitTimer = null;
      if (!_firstProgressLogged && position > Duration.zero) {
        _firstProgressLogged = true;
        _lifecycle('首次观察到播放进度 | 距本次打开 ${_elapsedText()} ${_stateSnapshot()}');
      }
    }
  }

  void onDuration(Duration duration) {
    if (!isActive || _durationLogged || duration <= Duration.zero) return;
    _durationLogged = true;
    _lifecycle('收到媒体时长 ${_seconds(duration)} | 距本次打开 ${_elapsedText()}');
  }

  void _armSlowWatch() {
    if (!isActive || !_wantPlay || _slowTimer != null) return;
    _slowTimer = Timer(stallThreshold, _checkSlow);
  }

  void _checkSlow() {
    _slowTimer = null;
    if (!isActive || !_wantPlay) return;
    final lastProgress = _progressAt ?? _openedAt!;
    final noProgress = _now().difference(lastProgress);
    if (noProgress >= stallThreshold) {
      _lifecycle(
        '慢/无进展 | ${_elapsedText()} 内尚无新进度，已持续 ${_seconds(noProgress)} | ${_stateSnapshot()}',
      );
      _slowTimer = Timer(repeatInterval, _checkSlow);
    } else {
      final remaining = stallThreshold - noProgress;
      _slowTimer = Timer(
        remaining > Duration.zero ? remaining : const Duration(milliseconds: 100),
        _checkSlow,
      );
    }
  }

  bool _acceptSignature(String category, String signature, int cap) {
    final same = _signatureCounts[signature] ?? 0;
    if (same >= _maxSameSignature) {
      _dropped++;
      return false;
    }
    final used = switch (category) {
      'error' => _mpvErrorCount,
      'warn' => _mpvWarningCount,
      'info' => _mpvInfoCount,
      'playerError' => _playerErrorCount,
      _ => _lifecycleCount,
    };
    if (used >= cap) {
      _dropped++;
      return false;
    }
    _signatureCounts[signature] = same + 1;
    switch (category) {
      case 'error':
        _mpvErrorCount++;
      case 'warn':
        _mpvWarningCount++;
      case 'info':
        _mpvInfoCount++;
      case 'playerError':
        _playerErrorCount++;
      default:
        _lifecycleCount++;
    }
    return true;
  }

  /// mpv/FFmpeg 原始日志只保留网络和错误相关内容，其余解码/渲染噪声忽略。
  void onMpvLog({
    required String prefix,
    required String level,
    required String text,
  }) {
    if (!isActive) return;
    final normalizedLevel = level.toLowerCase();
    final normalizedPrefix = sanitizeForLog(prefix, maxLength: 32).toLowerCase();

    String category;
    String label;
    int cap;
    if (normalizedLevel == 'error' || normalizedLevel == 'fatal') {
      category = 'error';
      label = '错误';
      cap = _maxMpvErrors;
    } else if (normalizedLevel == 'warn' &&
        (_networkText.hasMatch(text) || _networkPrefix.hasMatch(prefix))) {
      category = 'warn';
      label = '网络警告';
      cap = _maxMpvWarnings;
    } else if (normalizedLevel == 'info' && _networkText.hasMatch(text)) {
      category = 'info';
      label = '网络信息';
      cap = _maxMpvInfo;
    } else {
      return;
    }
    final cleanText = sanitizeForLog(text, maxLength: 320);
    final signature =
        '$normalizedLevel|$normalizedPrefix|${cleanText.replaceAll(RegExp(r'\d+'), '#')}';
    if (!_acceptSignature(category, signature, cap)) return;
    _emit('mpv $label [$normalizedLevel $normalizedPrefix] $cleanText');
  }

  /// 播放器 error 流：记录应用侧看到的原因、当前缓冲/进度和随后是否重试。
  void onPlayerError(
    String event, {
    required bool isBuffering,
    required int bufferedMs,
    required int positionMs,
  }) {
    if (!isActive) return;
    final clean = sanitizeForLog(event, maxLength: 300);
    final signature = 'event|${clean.replaceAll(RegExp(r'\d+'), '#')}';
    if (!_acceptSignature('playerError', signature, _maxPlayerErrors)) return;
    _emit(
      '播放器报错 | 原因=$clean 当前缓冲中=${isBuffering ? '是' : '否'} '
      '缓冲区=${_seconds(Duration(milliseconds: bufferedMs))} '
      '进度=${_seconds(Duration(milliseconds: positionMs))} '
      '本次等待=${_elapsedText()} ${_isLive ? '直播' : '点播'}',
    );
  }

  void onRecoveryDecision(String decision) {
    if (!isActive) return;
    _lifecycle('重试判定 | ${sanitizeForLog(decision, maxLength: 180)} | ${_stateSnapshot()}');
  }
}
