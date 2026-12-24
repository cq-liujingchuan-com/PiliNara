// ignore_for_file: avoid_relative_lib_imports, avoid_print, prefer_const_declarations
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import '../lib/utils/cdn_accelerator.dart';

/// 本地验证多连接分片代理：不需要 Flutter / 原生库，直接
/// `dart tool/cdn_accel_check.dart` 即可。用本地 Range 测试服务器模拟
/// 「单连接慢、支持 Range」的 CDN，检查并发数、字节顺序、Range、回退、重试与取消。
Future<void> main() async {
  var failed = 0;
  Future<void> check(String name, Future<void> Function() body) async {
    try {
      await body();
      print('PASS $name');
    } catch (error, stack) {
      failed++;
      print('FAIL $name: $error');
      print(stack.toString().split('\n').take(4).join('\n'));
    }
  }

  final total = 4500000;
  final data = Uint8List(total);
  for (var i = 0; i < total; i++) {
    data[i] = (i * 31 + (i >> 8) * 7) & 0xff;
  }

  // 0. 未启动时代理原样返回上游地址
  await check('rewrite-before-start-is-passthrough', () async {
    final acc = CdnAccelerator();
    final url = 'https://example.com/video.m4s';
    if (acc.rewrite(url) != url) throw StateError('should passthrough');
  });

  // 1. 整段读取：4 路并发、字节完全一致、Content-Range 正确
  await check('full-read-parallel', () async {
    final server = MockCdn(data);
    await server.start();
    final acc = CdnAccelerator(connections: 4, chunkSize: 1024 * 1024);
    try {
      if (!await acc.start()) throw StateError('proxy start failed');
      final local = acc.rewrite(server.url);
      final result = await fetch(local);
      expect(result.status == 206, 'status ${result.status}');
      expect(
        result.headers.value('content-range') == 'bytes 0-${total - 1}/$total',
        'content-range ${result.headers.value('content-range')}',
      );
      expect(
        result.headers.value('content-length') == '$total',
        'length header',
      );
      expect(
        sameBytes(result.body, data),
        'body mismatch ${result.body.length}',
      );
      expect(server.maxActive == 4, 'max concurrent ${server.maxActive}');
      expect(server.requests == 5, 'requests ${server.requests}');
    } finally {
      await acc.stop();
      await server.stop();
    }
  });

  // 2. 中途起播/拖动：从指定偏移开始，同样并发且内容正确
  await check('seek-range-parallel', () async {
    final server = MockCdn(data);
    await server.start();
    final acc = CdnAccelerator(connections: 4, chunkSize: 1024 * 1024);
    try {
      await acc.start();
      final start = 1000000;
      final result = await fetch(
        acc.rewrite(server.url),
        range: 'bytes=$start-',
      );
      expect(result.status == 206, 'status ${result.status}');
      expect(
        result.headers.value('content-range') ==
            'bytes $start-${total - 1}/$total',
        'content-range ${result.headers.value('content-range')}',
      );
      expect(sameBytes(result.body, data.sublist(start)), 'body mismatch');
      expect(server.maxActive == 4, 'max concurrent ${server.maxActive}');
    } finally {
      await acc.stop();
      await server.stop();
    }
  });

  // 3. 小范围读取不拆分，原样透传
  await check('small-range-passthrough', () async {
    final server = MockCdn(data);
    await server.start();
    final acc = CdnAccelerator(connections: 4, chunkSize: 1024 * 1024);
    try {
      await acc.start();
      final result = await fetch(
        acc.rewrite(server.url),
        range: 'bytes=100-199',
      );
      expect(result.status == 206, 'status ${result.status}');
      expect(sameBytes(result.body, data.sublist(100, 200)), 'body mismatch');
      expect(server.requests == 1 && server.maxActive == 1, 'not single');
    } finally {
      await acc.stop();
      await server.stop();
    }
  });

  // 3b. 音频等 split:false 请求即使范围很大也只走一条上游连接，不拆分
  await check('audio-single-connection-passthrough', () async {
    final server = MockCdn(data);
    await server.start();
    final acc = CdnAccelerator(connections: 8, chunkSize: 1024 * 1024);
    try {
      await acc.start();
      final result = await fetch(acc.rewrite(server.url, split: false));
      expect(result.status == 200, 'status ${result.status}');
      expect(sameBytes(result.body, data), 'body mismatch');
      expect(
        server.requests == 1 && server.maxActive == 1,
        'requests ${server.requests} maxActive ${server.maxActive}',
      );
    } finally {
      await acc.stop();
      await server.stop();
    }
  });

  // 4. 上游忽略 Range 返回 200：拆流必须拒绝，不能把整个视频灌给播放器。
  await check('upstream-ignores-range-rejected', () async {
    final server = MockCdn(data)..ignoreRange = true;
    await server.start();
    final acc = CdnAccelerator(connections: 4, chunkSize: 1024 * 1024);
    try {
      await acc.start();
      final result = await fetch(acc.rewrite(server.url));
      expect(result.status == 502, 'status ${result.status}');
      expect(result.body.isEmpty, 'body should be empty, got ${result.body.length}');
      expect(server.requests == 1, 'requests ${server.requests}');
    } finally {
      await acc.stop();
      await server.stop();
    }
  });

  // 5. 单个分片首次 500，自动重试后整段仍完整
  await check('chunk-retry', () async {
    final server = MockCdn(data)..failFirst.add('bytes=2097152-3145727');
    await server.start();
    final acc = CdnAccelerator(connections: 4, chunkSize: 1024 * 1024);
    try {
      await acc.start();
      final result = await fetch(acc.rewrite(server.url));
      expect(result.status == 206, 'status ${result.status}');
      expect(
        sameBytes(result.body, data),
        'body mismatch ${result.body.length}',
      );
      expect(
        server.attempts['bytes=2097152-3145727'] == 2,
        'attempts ${server.attempts['bytes=2097152-3145727']}',
      );
    } finally {
      await acc.stop();
      await server.stop();
    }
  });

  // 6. 并发数为 1 时走透传
  await check('connections-1-passthrough', () async {
    final server = MockCdn(data);
    await server.start();
    final acc = CdnAccelerator(connections: 1, chunkSize: 1024 * 1024);
    try {
      await acc.start();
      final result = await fetch(acc.rewrite(server.url));
      expect(result.status == 200, 'status ${result.status}');
      expect(sameBytes(result.body, data), 'body mismatch');
      expect(server.maxActive == 1, 'maxActive ${server.maxActive}');
    } finally {
      await acc.stop();
      await server.stop();
    }
  });

  // 7. 客户端提前断开：上游连接应全部收尾，不悬挂
  await check('client-cancel-cleans-up', () async {
    final server = MockCdn(data);
    await server.start();
    final acc = CdnAccelerator(connections: 4, chunkSize: 1024 * 1024);
    try {
      await acc.start();
      final client = HttpClient();
      final request = await client.getUrl(Uri.parse(acc.rewrite(server.url)));
      final response = await request.close();
      var received = 0;
      final done = Completer<void>();
      late StreamSubscription<List<int>> sub;
      sub = response.listen((chunk) {
        received += chunk.length;
        if (received >= 150000 && !done.isCompleted) {
          sub.cancel();
          done.complete();
        }
      });
      await done.future.timeout(const Duration(seconds: 5));
      client.close(force: true);
      await Future<void>.delayed(const Duration(seconds: 3));
      expect(server.active == 0, 'upstream still active ${server.active}');
    } finally {
      await acc.stop();
      await server.stop();
    }
  });

  // 8. 上游每次只返回比请求更短的区间：从断点续拉，不能跳字节
  await check('upstream-short-ranges-resume', () async {
    final server = MockCdn(data)..maxResponseBytes = 100000;
    await server.start();
    final acc = CdnAccelerator(connections: 4, chunkSize: 1024 * 1024);
    try {
      await acc.start();
      final result = await fetch(acc.rewrite(server.url))
          .timeout(const Duration(seconds: 30));
      expect(result.status == 206, 'status ${result.status}');
      expect(
        sameBytes(result.body, data),
        'body mismatch ${result.body.length}',
      );
      expect(server.requests > 10, 'requests ${server.requests}');
    } finally {
      await acc.stop();
      await server.stop();
    }
  });

  // 9. 某一片连续三次失败：退回单连接从断点续拉，整段仍完整
  await check('chunk-failure-falls-back-to-single-stream', () async {
    final server = MockCdn(data)..alwaysFail.add('bytes=2097152-3145727');
    await server.start();
    final acc = CdnAccelerator(connections: 4, chunkSize: 1024 * 1024);
    try {
      await acc.start();
      final result = await fetch(acc.rewrite(server.url))
          .timeout(const Duration(seconds: 30));
      expect(result.status == 206, 'status ${result.status}');
      expect(
        sameBytes(result.body, data),
        'body mismatch ${result.body.length}',
      );
      expect(
        server.attempts['bytes=2097152-3145727'] == 3,
        'attempts ${server.attempts['bytes=2097152-3145727']}',
      );
      expect(server.requests >= 6, 'requests ${server.requests}');
    } finally {
      await acc.stop();
      await server.stop();
    }
  });

  // 10. 上游慢且并发共享带宽：下游收到的数据应是连续的，不能出现长空窗
  await check('slow-upstream-stays-continuous', () async {
    final small = Uint8List.sublistView(data, 0, 1800000);
    final server = MockCdn(small)
      ..blockBytes = 16 * 1024
      ..blockDelay = const Duration(milliseconds: 100);
    await server.start();
    final acc = CdnAccelerator(connections: 4, chunkSize: 256 * 1024);
    try {
      await acc.start();
      final sw = Stopwatch()..start();
      final result = await fetchWithGaps(acc.rewrite(server.url))
          .timeout(const Duration(seconds: 30));
      sw.stop();
      expect(result.status == 206, 'status ${result.status}');
      expect(
        sameBytes(result.body, small),
        'body mismatch ${result.body.length}',
      );
      print(
        '  slow: ${sw.elapsedMilliseconds}ms, max gap ${result.maxGapMs}ms',
      );
      expect(result.maxGapMs < 800, 'max gap ${result.maxGapMs}ms');
    } finally {
      await acc.stop();
      await server.stop();
    }
  });

  if (failed > 0) {
    print('$failed check(s) failed');
    exitCode = 1;
  } else {
    print('ALL CHECKS PASSED');
  }
}

void expect(bool condition, String message) {
  if (!condition) throw StateError(message);
}

bool sameBytes(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

Future<({int status, HttpHeaders headers, Uint8List body})> fetch(
  String url, {
  String? range,
}) async {
  final client = HttpClient();
  try {
    final request = await client.getUrl(Uri.parse(url));
    if (range != null) request.headers.set(HttpHeaders.rangeHeader, range);
    final response = await request.close();
    final builder = BytesBuilder(copy: false);
    await for (final chunk in response) {
      builder.add(chunk);
    }
    return (
      status: response.statusCode,
      headers: response.headers,
      body: builder.takeBytes(),
    );
  } finally {
    client.close(force: true);
  }
}

/// 读取并记录相邻两次收到数据之间的最大间隔，模拟播放器的读超时视角。
Future<({int status, Uint8List body, int maxGapMs})> fetchWithGaps(
  String url,
) async {
  final client = HttpClient();
  try {
    final request = await client.getUrl(Uri.parse(url));
    final response = await request.close();
    final builder = BytesBuilder(copy: false);
    final sw = Stopwatch()..start();
    var last = sw.elapsedMilliseconds;
    var maxGap = 0;
    await for (final chunk in response) {
      final now = sw.elapsedMilliseconds;
      final gap = now - last;
      if (gap > maxGap) maxGap = gap;
      last = now;
      builder.add(chunk);
    }
    return (
      status: response.statusCode,
      body: builder.takeBytes(),
      maxGapMs: maxGap,
    );
  } finally {
    client.close(force: true);
  }
}

/// 模拟 CDN：支持 Range，但单条连接有固定延迟，只有并发才能跑快。
class MockCdn {
  MockCdn(this.data);

  final Uint8List data;
  late HttpServer _server;
  bool ignoreRange = false;
  final Set<String> failFirst = {};
  final Set<String> alwaysFail = {};

  /// 模拟上游每次最多只返回这么多字节（比请求的区间短）。
  int? maxResponseBytes;
  int blockBytes = 32 * 1024;
  Duration blockDelay = const Duration(milliseconds: 2);
  final Map<String, int> attempts = {};
  int active = 0;
  int maxActive = 0;
  int requests = 0;

  String get url => 'http://127.0.0.1:${_server.port}/video.m4s';

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server.listen((request) => unawaited(_handle(request)));
  }

  Future<void> stop() => _server.close(force: true);

  Future<void> _handle(HttpRequest request) async {
    requests++;
    final response = request.response;
    final rangeHeader = request.headers.value(HttpHeaders.rangeHeader);
    if (rangeHeader != null) {
      attempts[rangeHeader] = (attempts[rangeHeader] ?? 0) + 1;
    }
    try {
      if (!ignoreRange && rangeHeader != null) {
        final match = RegExp(r'^bytes=(\d+)-(\d*)$').firstMatch(rangeHeader);
        if (match == null) {
          response.statusCode = 400;
          await response.close();
          return;
        }
        final start = int.parse(match.group(1)!);
        final end = match.group(2)!.isEmpty
            ? data.length - 1
            : int.parse(match.group(2)!);
        var last = end >= data.length ? data.length - 1 : end;
        if (start > last) {
          response.statusCode = 416;
          await response.close();
          return;
        }
        if (failFirst.remove(rangeHeader) || alwaysFail.contains(rangeHeader)) {
          response.statusCode = 500;
          await response.close();
          return;
        }
        final cap = maxResponseBytes;
        if (cap != null && last - start + 1 > cap) {
          last = start + cap - 1;
        }
        active++;
        if (active > maxActive) maxActive = active;
        response.statusCode = 206;
        response.headers.set('content-type', 'video/mp4');
        response.headers.set('accept-ranges', 'bytes');
        response.headers.set(
          'content-range',
          'bytes $start-$last/${data.length}',
        );
        response.headers.set('content-length', '${last - start + 1}');
        await _write(response, start, last);
        await response.close();
      } else {
        active++;
        if (active > maxActive) maxActive = active;
        response.statusCode = 200;
        response.headers.set('content-type', 'video/mp4');
        response.headers.set('accept-ranges', 'bytes');
        response.headers.set('content-length', '${data.length}');
        await _write(response, 0, data.length - 1);
        await response.close();
      }
    } catch (_) {
      // 客户端断开属正常情况
    } finally {
      active--;
    }
  }

  Future<void> _write(HttpResponse response, int start, int end) async {
    await Future<void>.delayed(const Duration(milliseconds: 60));
    final block = blockBytes;
    for (var offset = start; offset <= end; offset += block) {
      final to = offset + block - 1 > end ? end : offset + block - 1;
      response.add(data.sublist(offset, to + 1));
      await response.flush();
      await Future<void>.delayed(blockDelay);
    }
  }
}
