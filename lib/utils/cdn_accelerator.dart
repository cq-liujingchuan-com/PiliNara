import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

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
    this.connections = 4,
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
  final Map<String, String> _targets = <String, String>{};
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
  String rewrite(String url) {
    final server = _server;
    if (server == null) return url;
    final uri = Uri.tryParse(url);
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
      return url;
    }
    final token = '${++_seq}';
    _targets[token] = url;
    while (_targets.length > _maxTargets) {
      _targets.remove(_targets.keys.first);
    }
    return 'http://127.0.0.1:${server.port}/$token';
  }

  HttpClient get _httpClient => _client ??= HttpClient()
    ..autoUncompress = false
    ..idleTimeout = const Duration(seconds: 30)
    ..connectionTimeout = const Duration(seconds: 10)
    ..maxConnectionsPerHost = 16;

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    try {
      final path = request.uri.path;
      final token = path.startsWith('/') ? path.substring(1) : path;
      final url = _targets[token];
      if (url == null) {
        response.statusCode = HttpStatus.notFound;
        await response.close();
        return;
      }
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
      await _relaySplit(request, url, start, requestedEnd);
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
    HttpClientResponse? upstream;
    try {
      upstream = await _open(url, request.method, rawRange);
    } catch (_) {
      response.statusCode = HttpStatus.badGateway;
      try {
        await response.close();
      } catch (_) {}
      return;
    }
    response.statusCode = upstream.statusCode;
    _copyResponseHeaders(upstream, response);
    response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
    try {
      await _pipe(upstream, response);
    } catch (_) {
      try {
        await response.close();
      } catch (_) {}
    }
  }

  /// 多连接分片：首片直接流式回写给播放器（不额外等一整片），
  /// 其余分片并发预取，按序写出；写一片再补一片，内存上限约
  /// (connections - 1) * chunkSize。
  Future<void> _relaySplit(
    HttpRequest request,
    String url,
    int start,
    int? requestedEnd,
  ) async {
    final response = request.response;
    final firstEnd = requestedEnd != null &&
            requestedEnd < start + chunkSize - 1
        ? requestedEnd
        : start + chunkSize - 1;
    HttpClientResponse first;
    try {
      first = await _open(url, 'GET', 'bytes=$start-$firstEnd');
    } catch (_) {
      response.statusCode = HttpStatus.badGateway;
      try {
        await response.close();
      } catch (_) {}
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
    final job = _RelayJob();
    final pending = <Future<Uint8List>>[];
    var nextSchedule = 0;
    final workers = connections - 1;

    int chunkStart(int index) => remainingStart + index * chunkSize;
    int chunkEnd(int index) {
      final chunkStartAt = chunkStart(index);
      final candidate = chunkStartAt + chunkSize - 1;
      return candidate < end ? candidate : end;
    }

    void fill() {
      while (pending.length < workers && nextSchedule < totalChunks) {
        final index = nextSchedule++;
        final future = _fetchChunk(
          url,
          chunkStart(index),
          chunkEnd(index),
          job,
        );
        // 下游提前断开时这些分片可能没人 await，先挂上忽略避免未处理异常。
        pending.add(future..ignore());
      }
    }

    fill();
    try {
      await _pipeLimited(first, response, chunk0End - start + 1);
    } catch (_) {
      job.cancelled = true;
      for (final future in pending) {
        future.ignore();
      }
      try {
        await response.close();
      } catch (_) {}
      return;
    }

    var failed = false;
    for (var i = 0; i < totalChunks; i++) {
      final Uint8List bytes;
      try {
        bytes = await pending.removeAt(0);
      } catch (_) {
        failed = true;
        break;
      }
      fill();
      try {
        response.add(bytes);
        await response.flush();
      } catch (_) {
        failed = true;
        break;
      }
    }
    if (failed) job.cancelled = true;
    for (final future in pending) {
      future.ignore();
    }
    try {
      await response.close();
    } catch (_) {}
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

  /// 只回写前 [limit] 字节（首片）；不关闭下游响应。
  Future<void> _pipeLimited(
    HttpClientResponse upstream,
    HttpResponse downstream,
    int limit,
  ) async {
    var sent = 0;
    await for (final data in upstream.timeout(_idleTimeout)) {
      if (sent >= limit) break;
      List<int> piece = data;
      if (sent + piece.length > limit) {
        piece = piece.sublist(0, limit - sent);
      }
      downstream.add(piece);
      sent += piece.length;
      await downstream.flush();
      if (sent >= limit) break;
    }
    if (sent != limit) {
      throw const HttpException('upstream ended before first chunk complete');
    }
  }

  Future<Uint8List> _fetchChunk(
    String url,
    int start,
    int end,
    _RelayJob job,
  ) async {
    Object? lastError;
    for (var attempt = 1; attempt <= _maxAttempts; attempt++) {
      if (job.cancelled) throw const _CancelledException();
      if (attempt > 1) {
        await Future<void>.delayed(Duration(milliseconds: 120 * (attempt - 1)));
        if (job.cancelled) throw const _CancelledException();
      }
      HttpClientResponse? upstream;
      try {
        upstream = await _open(url, 'GET', 'bytes=$start-$end');
        if (upstream.statusCode != HttpStatus.partialContent) {
          final code = upstream.statusCode;
          await _drainQuietly(upstream);
          throw HttpException('unexpected status $code');
        }
        final range = _parseContentRange(
          upstream.headers.value(HttpHeaders.contentRangeHeader),
        );
        if (range == null || range.start != start) {
          await _drainQuietly(upstream);
          throw const HttpException('bad content-range');
        }
        final last = range.last < end ? range.last : end;
        final expected = last - start + 1;
        if (expected <= 0) {
          await _drainQuietly(upstream);
          throw const HttpException('empty chunk');
        }
        final builder = BytesBuilder(copy: false);
        await for (final data in upstream.timeout(_idleTimeout)) {
          if (job.cancelled) throw const _CancelledException();
          builder.add(data);
          if (builder.length > expected) {
            throw const HttpException('chunk overflow');
          }
        }
        final bytes = builder.takeBytes();
        if (bytes.length != expected) {
          throw HttpException('short chunk ${bytes.length}/$expected');
        }
        return bytes;
      } catch (error) {
        lastError = error;
        await _drainQuietly(upstream);
        if (error is _CancelledException) rethrow;
      }
    }
    throw HttpException('chunk $start-$end failed: $lastError');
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

final class _RelayJob {
  bool cancelled = false;
}

final class _CancelledException implements Exception {
  const _CancelledException();
}

final class _ContentRange {
  const _ContentRange(this.start, this.last, this.total);

  final int start;
  final int last;

  /// null 表示上游返回的是 `*`（总长未知）。
  final int? total;
}

final class _ByteRange {
  const _ByteRange(this.start, this.end);

  /// null 表示后缀区间（`bytes=-N`），此时不拆分、直接透传。
  final int? start;
  final int? end;
}
