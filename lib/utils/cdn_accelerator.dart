import 'dart:async';
import 'dart:collection';
import 'dart:io';

/// 点播视频多连接拉流加速：在本机回环地址上开一个只读的 HTTP 代理，
/// 把播放器对视频地址的一路顺序读取，拆成 [connections] 路 HTTP Range
/// 并发向 CDN 拉取，再按原始字节顺序回写给播放器。
///
/// 为什么能更快：不少 CDN / 移动网络对单条 TCP 连接的吞吐有限制（或受
/// 丢包与 RTT 影响），单连接跑不满带宽；多开几条连接同时拉不同区间，
/// 聚合吞吐通常高于单连接。它不改 CDN 节点，也不绕过签名，只是把
/// 「一次读整个文件」换成「并发读多个区间」。
///
/// 安全回退：
/// - 上游不支持 Range（返回 200）或区间响应不合法时，按单连接原样透传；
/// - 本地端口绑定失败时 [rewrite] 返回原地址，播放完全不受影响；
/// - 分片失败自动重试，仍失败则中断下游，由播放器的重连/自动 CDN 兜底。
///
/// 仅依赖 dart:io，便于脱离 Flutter 单独验证。
class CdnAccelerator {
  CdnAccelerator({
    // 实测（64MiB 持续拉流）：4 路约 7MiB/s，8 路约 7.8MiB/s，16 路反而
    // 回落到 6.9MiB/s；分片 2MiB 也比 1MiB 慢。8 路 × 1MiB 是稳定甜点。
    this.connections = 8,
    this.chunkSize = 1024 * 1024,
    this.userAgent = _defaultUserAgent,
    this.referer = _defaultReferer,
  });

  static const String _defaultUserAgent =
      'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 '
      '(KHTML, like Gecko) Version/15.2 Safari/605.1.15';
  static const String _defaultReferer = 'https://www.bilibili.com';

  static final CdnAccelerator instance = CdnAccelerator();

  /// 视频流并发连接数（含首片那条），1 表示不拆分。
  final int connections;

  /// 每个分片的字节数；越大越省请求数，越小起播越快。
  final int chunkSize;

  final String userAgent;
  final String referer;

  /// 单次等待响应头 / 等待下一块数据的上限。
  static const Duration _headerTimeout = Duration(seconds: 10);
  static const Duration _idleTimeout = Duration(seconds: 12);
  static const int _maxAttempts = 3;
  static const int _maxTargets = 128;

  HttpServer? _server;
  Future<bool>? _starting;
  HttpClient? _client;
  final Map<String, _ProxyTarget> _targets = <String, _ProxyTarget>{};
  int _seq = 0;

  bool get isRunning => _server != null;
  int? get port => _server?.port;

  /// 拉起本地代理；失败返回 false（之后 [rewrite] 会原样返回上游地址）。
  Future<bool> start() {
    if (_server != null) return Future<bool>.value(true);
    final pending = _starting;
    if (pending != null) return pending;
    final future = _doStart();
    _starting = future;
    return future.whenComplete(() => _starting = null);
  }

  Future<bool> _doStart() async {
    try {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.idleTimeout = const Duration(seconds: 30);
      _server = server;
      server.listen(
        (request) => unawaited(_handle(request)),
        onError: (Object _) {},
        cancelOnError: false,
      );
      return true;
    } catch (_) {
      _server = null;
      return false;
    }
  }

  Future<void> stop() async {
    final server = _server;
    _server = null;
    _targets.clear();
    _client?.close(force: true);
    _client = null;
    await server?.close(force: true);
  }

  /// 把一个上游媒体地址换成本地代理地址；未启动或地址不合法时原样返回。
  ///
  /// [split] 为 false 时只做单连接透传（音频码率低，拆分没有收益还多占
  /// 连接）；视频保持多连接分片。
  String rewrite(String url, {bool split = true}) {
    final server = _server;
    if (server == null) return url;
    final uri = Uri.tryParse(url);
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
      return url;
    }
    final token = '${++_seq}';
    _targets[token] = _ProxyTarget(url, split: split);
    while (_targets.length > _maxTargets) {
      _targets.remove(_targets.keys.first);
    }
    return 'http://127.0.0.1:${server.port}/$token';
  }

  HttpClient get _httpClient => _client ??= HttpClient()
    ..autoUncompress = false
    ..idleTimeout = const Duration(seconds: 30)
    ..connectionTimeout = const Duration(seconds: 10)
    ..maxConnectionsPerHost = connections + 8;

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    try {
      final path = request.uri.path;
      final token = path.startsWith('/') ? path.substring(1) : path;
      final target = _targets[token];
      if (target == null) {
        response.statusCode = HttpStatus.notFound;
        await response.close();
        return;
      }
      final url = target.url;
      final rawRange = request.headers.value(HttpHeaders.rangeHeader);
      if (request.method == 'HEAD') {
        await _forwardHead(request, url, rawRange);
        return;
      }
      if (request.method != 'GET') {
        response.statusCode = HttpStatus.methodNotAllowed;
        await response.close();
        return;
      }
      if (!target.split) {
        await _proxySimple(request, url, rawRange);
        return;
      }
      final range = _parseRange(rawRange);
      final splittable =
          connections > 1 &&
          (rawRange == null ||
              (range != null &&
                  range.start != null &&
                  !rawRange.contains(',')));
      if (!splittable) {
        await _proxySimple(request, url, rawRange);
        return;
      }
      final start = range?.start ?? 0;
      final requestedEnd = range?.end;
      if (requestedEnd != null &&
          requestedEnd >= start &&
          requestedEnd - start + 1 <= chunkSize) {
        // 小范围读取（探测/尾部元数据）没必要拆分。
        await _proxySimple(request, url, rawRange);
        return;
      }
      await _relaySplit(request, url, start, requestedEnd, rawRange);
    } catch (_) {
      try {
        await response.close();
      } catch (_) {}
    }
  }

  Future<void> _forwardHead(
    HttpRequest request,
    String url,
    String? rawRange,
  ) async {
    final response = request.response;
    HttpClientResponse? upstream;
    try {
      upstream = await _open(url, 'HEAD', rawRange);
      response.statusCode = upstream.statusCode;
      _copyResponseHeaders(upstream, response);
      await upstream.drain<void>();
      await response.close();
    } catch (_) {
      await _drainQuietly(upstream);
      response.statusCode = HttpStatus.badGateway;
      try {
        await response.close();
      } catch (_) {}
    }
  }

  Future<HttpClientResponse> _open(
    String url,
    String method,
    String? range,
  ) async {
    final request = await _httpClient
        .openUrl(method, Uri.parse(url))
        .timeout(_headerTimeout);
    request
      ..followRedirects = true
      ..maxRedirects = 5
      ..headers.set(HttpHeaders.userAgentHeader, userAgent)
      ..headers.set(HttpHeaders.refererHeader, referer)
      ..headers.set(HttpHeaders.acceptHeader, '*/*')
      ..headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
    if (range != null) {
      request.headers.set(HttpHeaders.rangeHeader, range);
    }
    try {
      return await request.close().timeout(_headerTimeout);
    } on TimeoutException {
      request.abort();
      rethrow;
    }
  }

  void _copyResponseHeaders(HttpClientResponse from, HttpResponse to) {
    for (final name in const [
      HttpHeaders.contentTypeHeader,
      HttpHeaders.contentLengthHeader,
      HttpHeaders.contentRangeHeader,
      HttpHeaders.acceptRangesHeader,
      HttpHeaders.lastModifiedHeader,
      HttpHeaders.etagHeader,
    ]) {
      final value = from.headers.value(name);
      if (value != null) to.headers.set(name, value);
    }
  }

  /// 单连接透传：上游不支持 Range、读取范围很小或并发数为 1 时使用。
  Future<void> _proxySimple(
    HttpRequest request,
    String url,
    String? rawRange,
  ) async {
    final response = request.response;
    // Dart 的 TLS 栈偶尔也会在握手阶段抖动（旧版本这里只有一次机会，失败直接
    // 502，播放器就报 failed to open）。单连接请求建连失败时退避重试，音频
    // 这类小流量透传不再因一次握手失败就整段音频中断。
    HttpClientResponse? upstream;
    for (var attempt = 0; attempt < _maxAttempts; attempt++) {
      try {
        upstream = await _open(url, request.method, rawRange);
        break;
      } catch (_) {
        if (attempt + 1 >= _maxAttempts) break;
        await Future<void>.delayed(Duration(milliseconds: 120 * (attempt + 1)));
      }
    }
    final up = upstream;
    if (up == null) {
      response.statusCode = HttpStatus.badGateway;
      try {
        await response.close();
      } catch (_) {}
      return;
    }
    response.statusCode = up.statusCode;
    _copyResponseHeaders(up, response);
    response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
    try {
      await _pipe(up, response);
    } catch (_) {
      try {
        await response.close();
      } catch (_) {}
    }
  }

  /// 多连接分片：每一片由独立连接流式拉取，按序写回下游。
  ///
  /// 当前片边到边写，不等待整片下完；后续片在内存里排队，窗口大小等于
  /// [connections]。这样即使上游很慢，下游拿到的也是连续数据流，不会出现
  /// 「等一批分片全部下完才吐一次」的长间隔（播放器的网络读超时会把它
  /// 当成断流）。某一片重试后仍失败时，从下游尚未写出的位置起退回单连接
  /// 顺序拉取，不截断、不丢字节。
  Future<void> _relaySplit(
    HttpRequest request,
    String url,
    int start,
    int? requestedEnd,
    String? rawRange,
  ) async {
    final response = request.response;
    final firstEnd =
        requestedEnd != null && requestedEnd < start + chunkSize - 1
        ? requestedEnd
        : start + chunkSize - 1;
    HttpClientResponse first;
    try {
      first = await _open(url, 'GET', 'bytes=$start-$firstEnd');
    } catch (_) {
      // 连第一片都拉不到：退回普通单连接透传，由上游返回真实状态。
      await _proxySimple(request, url, rawRange);
      return;
    }
    final contentRange = _parseContentRange(
      first.headers.value(HttpHeaders.contentRangeHeader),
    );
    if (first.statusCode != HttpStatus.partialContent ||
        contentRange == null ||
        contentRange.total == null ||
        contentRange.start != start) {
      // 上游忽略 Range / 返回 200 / 区间不合法：整条按单连接透传。
      response.statusCode = first.statusCode;
      _copyResponseHeaders(first, response);
      response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
      try {
        await _pipe(first, response);
      } catch (_) {
        try {
          await response.close();
        } catch (_) {}
      }
      return;
    }
    final total = contentRange.total!;
    if (start >= total) {
      await _drainQuietly(first);
      response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
      response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$total');
      try {
        await response.close();
      } catch (_) {}
      return;
    }
    final end = requestedEnd != null && requestedEnd < total
        ? requestedEnd
        : total - 1;
    var chunk0End = contentRange.last;
    if (chunk0End > end) chunk0End = end;
    if (chunk0End > total - 1) chunk0End = total - 1;
    if (chunk0End < start) {
      await _drainQuietly(first);
      response.statusCode = HttpStatus.badGateway;
      try {
        await response.close();
      } catch (_) {}
      return;
    }

    response.statusCode = HttpStatus.partialContent;
    response.headers.set(
      HttpHeaders.contentTypeHeader,
      first.headers.value(HttpHeaders.contentTypeHeader) ??
          'application/octet-stream',
    );
    response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
    response.headers.set(
      HttpHeaders.contentRangeHeader,
      'bytes $start-$end/$total',
    );
    response.headers.set(
      HttpHeaders.contentLengthHeader,
      (end - start + 1).toString(),
    );
    response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');

    final remainingStart = chunk0End + 1;
    final totalChunks = remainingStart <= end
        ? ((end - remainingStart + 1) + chunkSize - 1) ~/ chunkSize
        : 0;
    final window = connections < 1 ? 1 : connections;
    final active = ListQueue<_ChunkJob>();
    var nextChunk = 0;
    var nextByte = start;
    Object? fatal;
    var downstreamBroken = false;

    void markFailed(Object error) {
      if (fatal != null || downstreamBroken) return;
      fatal = error;
      for (final job in active) {
        job.cancelled = true;
        job.wake();
      }
    }

    void scheduleMore() {
      while (fatal == null &&
          active.length < window &&
          nextChunk < totalChunks) {
        final index = nextChunk++;
        final chunkStart = remainingStart + index * chunkSize;
        final candidate = chunkStart + chunkSize - 1;
        final job = _ChunkJob(
          start: chunkStart,
          end: candidate < end ? candidate : end,
        );
        active.add(job);
        unawaited(_pumpJob(job, url, total, onFailed: markFailed));
      }
    }

    final head = _ChunkJob(start: start, end: chunk0End);
    active.add(head);
    unawaited(
      _pumpJob(head, url, total, initial: first, onFailed: markFailed),
    );
    scheduleMore();

    try {
      while (active.isNotEmpty) {
        final job = active.first;
        while (true) {
          if (fatal != null) throw fatal!;
          final piece = job.take();
          if (piece != null) {
            try {
              response.add(piece);
              await response.flush();
            } catch (_) {
              downstreamBroken = true;
              rethrow;
            }
            nextByte += piece.length;
            continue;
          }
          if (job.done) break;
          await job.waitForChange();
        }
        active.removeFirst();
        scheduleMore();
      }
      await response.close();
      return;
    } catch (_) {
      for (final job in active) {
        job.cancelled = true;
        job.wake();
      }
      active.clear();
    }
    if (downstreamBroken || fatal == null || nextByte > end) {
      try {
        await response.close();
      } catch (_) {}
      return;
    }
    // 分片链路失败：从下游尚未写出的位置起用单连接顺序补齐剩余字节。
    await _relayFallback(response, url, nextByte, end, total);
  }

  /// 原样流式转发（不拆分）。
  Future<void> _pipe(
    HttpClientResponse upstream,
    HttpResponse downstream,
  ) async {
    await for (final data in upstream.timeout(_idleTimeout)) {
      downstream.add(data);
      await downstream.flush();
    }
    await downstream.close();
  }

  /// 拉取一片 [job] 的字节，边收边放进它的缓冲。
  ///
  /// 上游返回的区间比请求短时，从断点继续请求剩余部分；中途失败也从
  /// [job.pos] 续传，已经收到的字节不丢。连续 [_maxAttempts] 次没有任何
  /// 进展才判定这一片失败，通过 [onFailed] 通知协调者。
  Future<void> _pumpJob(
    _ChunkJob job,
    String url,
    int total, {
    HttpClientResponse? initial,
    required void Function(Object error) onFailed,
  }) async {
    var upstream = initial;
    var failures = 0;
    while (!job.cancelled && job.pos <= job.end) {
      final from = job.pos;
      final to = job.end;
      var progressed = false;
      var expected = 0;
      try {
        if (upstream == null) {
          upstream = await _open(url, 'GET', 'bytes=$from-$to');
        }
        if (job.cancelled) {
          await _drainQuietly(upstream);
          return;
        }
        if (upstream.statusCode != HttpStatus.partialContent) {
          final code = upstream.statusCode;
          throw HttpException('unexpected status $code');
        }
        final range = _parseContentRange(
          upstream.headers.value(HttpHeaders.contentRangeHeader),
        );
        if (range == null ||
            range.start != from ||
            (range.total != null && range.total != total)) {
          throw const HttpException('bad content-range');
        }
        final last = range.last < to ? range.last : to;
        expected = last - from + 1;
        if (expected <= 0) {
          throw const HttpException('empty chunk');
        }
        await for (final data in upstream.timeout(_idleTimeout)) {
          if (job.cancelled) break;
          if (data.isEmpty) continue;
          if (expected == 0) continue;
          final List<int> piece = data.length > expected
              ? data.sublist(0, expected)
              : data;
          job.push(piece);
          job.pos += piece.length;
          expected -= piece.length;
          progressed = true;
          failures = 0;
          // 读满后继续把响应流读到结束，连接才会回到 HttpClient 池里复用；
          // 提前 break 会取消订阅并关闭 TLS 连接，下一片又要重新握手。
        }
        if (job.cancelled) return;
        if (expected > 0) {
          throw const HttpException('short chunk');
        }
        upstream = null;
      } catch (error) {
        await _drainQuietly(upstream);
        upstream = null;
        if (job.cancelled) return;
        failures = progressed ? 1 : failures + 1;
        if (failures >= _maxAttempts) {
          onFailed(error);
          return;
        }
        await Future<void>.delayed(Duration(milliseconds: 120 * failures));
      }
    }
    if (job.cancelled) return;
    if (job.pos > job.end) job.finish();
  }

  /// 分片失败后的兜底：从 [from] 到 [end] 用一条连接顺序拉取并写回。
  /// 此时响应头已经发出，只能续写正文；再失败才关闭下游交给播放器重连。
  Future<void> _relayFallback(
    HttpResponse response,
    String url,
    int from,
    int end,
    int total,
  ) async {
    var pos = from;
    var failures = 0;
    var downstreamBroken = false;
    try {
      while (pos <= end) {
        final requestStart = pos;
        HttpClientResponse? upstream;
        var progressed = false;
        var expected = 0;
        try {
          upstream = await _open(url, 'GET', 'bytes=$requestStart-$end');
          if (upstream.statusCode != HttpStatus.partialContent) {
            final code = upstream.statusCode;
            throw HttpException('unexpected status $code');
          }
          final range = _parseContentRange(
            upstream.headers.value(HttpHeaders.contentRangeHeader),
          );
          if (range == null ||
              range.start != requestStart ||
              (range.total != null && range.total != total)) {
            throw const HttpException('bad content-range');
          }
          final last = range.last < end ? range.last : end;
          expected = last - requestStart + 1;
          if (expected <= 0) {
            throw const HttpException('empty fallback range');
          }
          await for (final data in upstream.timeout(_idleTimeout)) {
            if (data.isEmpty) continue;
            if (expected == 0) continue;
            final List<int> piece = data.length > expected
                ? data.sublist(0, expected)
                : data;
            try {
              response.add(piece);
              await response.flush();
            } catch (_) {
              downstreamBroken = true;
              rethrow;
            }
            pos += piece.length;
            expected -= piece.length;
            progressed = true;
            failures = 0;
          }
          if (downstreamBroken) return;
          if (expected > 0) {
            throw const HttpException('short fallback stream');
          }
          upstream = null;
        } catch (error) {
          if (downstreamBroken) {
            try {
              await response.close();
            } catch (_) {}
            return;
          }
          await _drainQuietly(upstream);
          upstream = null;
          failures = progressed ? 1 : failures + 1;
          if (failures >= _maxAttempts) break;
          await Future<void>.delayed(Duration(milliseconds: 120 * failures));
        }
      }
      await response.close();
    } catch (_) {
      try {
        await response.close();
      } catch (_) {}
    }
  }

  Future<void> _drainQuietly(HttpClientResponse? response) async {
    if (response == null) return;
    try {
      await response.drain<void>();
    } catch (_) {}
  }

  static final RegExp _rangePattern = RegExp(
    r'^bytes\s+(\d+)-(\d+)/(\d+|\*)$',
    caseSensitive: false,
  );

  static _ContentRange? _parseContentRange(String? header) {
    if (header == null) return null;
    final match = _rangePattern.firstMatch(header.trim());
    if (match == null) return null;
    final start = int.tryParse(match.group(1)!);
    final last = int.tryParse(match.group(2)!);
    if (start == null || last == null || last < start) return null;
    final totalText = match.group(3)!;
    final total = totalText == '*' ? null : int.tryParse(totalText);
    if (totalText != '*' && (total == null || total <= last)) return null;
    return _ContentRange(start, last, total);
  }

  /// 解析请求的 Range；多区间、格式异常返回 null。
  static _ByteRange? _parseRange(String? header) {
    if (header == null) return null;
    final value = header.trim();
    if (!value.toLowerCase().startsWith('bytes=')) return null;
    if (value.contains(',')) return null;
    final spec = value.substring(6).trim();
    final dash = spec.indexOf('-');
    if (dash < 0) return null;
    final left = spec.substring(0, dash).trim();
    final right = spec.substring(dash + 1).trim();
    final start = left.isEmpty ? null : int.tryParse(left);
    final end = right.isEmpty ? null : int.tryParse(right);
    if ((left.isNotEmpty && start == null) ||
        (right.isNotEmpty && end == null)) {
      return null;
    }
    if (start == null && end == null) return null;
    return _ByteRange(start, end);
  }
}

/// 一个分片在内存中的有序缓冲：上游连接一边追加字节，下游按顺序取走
/// 并写回；两边通过 [waitForChange] 唤醒，无需等待整片下完。
final class _ChunkJob {
  _ChunkJob({required this.start, required this.end}) : pos = start;

  final int start;

  /// 含端点的绝对结束偏移。
  final int end;

  /// 下一个要从上游接收的绝对偏移。
  int pos;

  final Queue<List<int>> _pieces = Queue<List<int>>();
  int _buffered = 0;
  bool done = false;
  bool cancelled = false;
  Completer<void>? _wake;

  void push(List<int> data) {
    if (data.isEmpty || cancelled) return;
    _pieces.add(data);
    _buffered += data.length;
    _signal();
  }

  List<int>? take() {
    if (_pieces.isEmpty) return null;
    final piece = _pieces.removeFirst();
    _buffered -= piece.length;
    return piece;
  }

  void finish() {
    done = true;
    _signal();
  }

  void wake() => _signal();

  Future<void> waitForChange() {
    if (_buffered > 0 || done || cancelled) return Future<void>.value();
    return (_wake ??= Completer<void>()).future;
  }

  void _signal() {
    final wake = _wake;
    _wake = null;
    if (wake != null && !wake.isCompleted) wake.complete();
  }
}

final class _ContentRange {
  const _ContentRange(this.start, this.last, this.total);

  final int start;
  final int last;

  /// null 表示上游返回的是 `*`（总长未知）。
  final int? total;
}

final class _ProxyTarget {
  const _ProxyTarget(this.url, {required this.split});

  final String url;

  /// 是否把读取拆成多连接分片；音频走单连接透传。
  final bool split;
}

final class _ByteRange {
  const _ByteRange(this.start, this.end);

  /// null 表示后缀区间（`bytes=-N`），此时不拆分、直接透传。
  final int? start;
  final int? end;
}
