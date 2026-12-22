import 'dart:async';

import 'package:PiliPlus/http/api.dart';
import 'package:PiliPlus/http/browser_ua.dart';
import 'package:PiliPlus/http/init.dart';
import 'package:PiliPlus/utils/accounts/account.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show kDebugMode, debugPrint;

/// GitHub 更新源加速镜像。
///
/// 国内直连 api.github.com 往往还能通，但 release 附件走的是
/// objects.githubusercontent.com，实测常常只剩几十 KB/s；几百兆的包等于下不动。
/// 所以这里分两步：
///  - 检查更新：先直连，失败再逐个镜像重试（部分镜像能代理 api 接口）；
///  - 下载安装包：默认走镜像（`<镜像前缀><完整原始 URL>`，gh-proxy 系服务的通用格式），
///    探到哪个镜像通用哪个，全不通才退回直连。
abstract final class UpdateMirror {
 /// 候选镜像，按实测可用率排序；拼法是「前缀 + 原始完整 URL」
 static const List<String> prefixes = [
    'https://gh-proxy.com/',
    'https://ghproxy.net/',
 ];

  /// 本次进程内探测到的可用镜像：
  /// null = 还没探过，'' = 都不通（走直连），其它 = 可用的前缀
  static String? _alive;

  static bool get enabled => Pref.updateMirror;

  /// 检查更新：直连优先（比走代理快），失败再逐个镜像重试
  static Future<Response<dynamic>> getReleases() async {
    final urls = <String>[
      Api.latestApp,
      if (enabled) ...prefixes.map((prefix) => '$prefix${Api.latestApp}'),
    ];
    Object? lastError;
    for (final url in urls) {
      // Request().get 内部已经吞掉 DioException，失败时 data 是个 Map
      final res = await Request().get(
        url,
        options: Options(
          headers: {'user-agent': BrowserUa.mob},
          extra: {'account': const NoAccount()},
        ),
      );
      if (res.data is List) return res;
      final data = res.data;
      lastError = data is Map
          ? (data['message'] ?? 'HTTP ${res.statusCode}')
          : 'HTTP ${res.statusCode}';
    }
    throw StateError('检查更新失败：$lastError');
  }

  /// 下载地址过一遍线路探测：探到可用镜像就换成镜像地址。
  /// 所有候选并行探测，坏镜像不会把好镜像堵在后面。
  static Future<String> pickAsset(String rawUrl) async {
    if (rawUrl.isEmpty || !enabled) return rawUrl;
    // 已开启代理时优先走代理直连 GitHub：第三方镜像中转会绕过代理，
    // 可用性和内容完整性也不如官方源；代理不可用时下载流程还会回退镜像
    if (Request.proxyConfig != null) return rawUrl;
    final alive = _alive;
    if (alive == '') return rawUrl;
    if (alive != null) return '$alive$rawUrl';
    // 按列表优先级取第一个通过内容校验的镜像
    final ok = await Future.wait(prefixes.map(_probe));
    for (var i = 0; i < prefixes.length; i++) {
      if (ok[i]) {
        final prefix = prefixes[i];
        _alive = prefix;
        if (kDebugMode) debugPrint('update mirror: $prefix');
        return '$prefix$rawUrl';
      }
    }
    _alive = '';
    if (kDebugMode) debugPrint('update mirror: none, fallback to github');
    return rawUrl;
  }

  /// 取附件前 1KB 做内容校验，不能只看状态码：
  /// gh-proxy.net 曾把附件 302 到广告域名，HEAD+状态码会把劫持判定为「可用」。
  ///
  /// 用流式响应只读前 1KB 就断开：镜像不一定支持 Range，直接按 bytes 收
  /// 会把整个几百兆的安装包拉进内存。同时显式要求 identity 编码，
  /// 避免代理 gzip 之后魔数校验把真包误判成坏包。
  static Future<bool> _probe(String url) async {
    // 底层 dio 是 late final，先确保单例已经建过
    Request();
    final token = CancelToken();
    StreamSubscription<List<int>>? sub;
    try {
      final res = await Request.dio.get<ResponseBody>(
        url,
        cancelToken: token,
        options: Options(
          responseType: ResponseType.stream,
          followRedirects: true,
          connectTimeout: const Duration(seconds: 6),
          receiveTimeout: const Duration(seconds: 6),
          sendTimeout: const Duration(seconds: 6),
          validateStatus: (status) => status == 200 || status == 206,
          headers: {
            'user-agent': BrowserUa.mob,
            'range': 'bytes=0-1023',
            'accept-encoding': 'identity',
          },
        ),
      );
      final body = res.data;
      if (body == null) return false;
      final bytes = <int>[];
      final done = Completer<void>();
      sub = body.stream.listen(
        (chunk) {
          // 镜像可能忽略 Range 直接回整包，最多只保留 1KB 用于魔数校验
          final need = 1024 - bytes.length;
          if (need > 0) {
            bytes.addAll(chunk.length > need ? chunk.sublist(0, need) : chunk);
          }
          if (bytes.length >= 1024 && !done.isCompleted) {
            done.complete();
          }
        },
        onDone: () {
          if (!done.isCompleted) done.complete();
        },
        onError: (Object e, StackTrace s) {
          if (!done.isCompleted) done.completeError(e, s);
        },
        cancelOnError: true,
      );
      await done.future.timeout(const Duration(seconds: 6));
      // 校验魔数：必须真的拿到安装包本体，而不是镜像返回的错误页/广告页
      return bytes.isNotEmpty && _checkMagic(bytes, url);
    } catch (_) {
      return false;
    } finally {
      token.cancel();
      await sub?.cancel();
    }
  }

  /// 按附件扩展名校验魔数，防止镜像把请求劫持到 HTML/JSON 错误页
  static bool _checkMagic(List<int> b, String url) {
    final path = url.split('?').first.toLowerCase();
    bool has(List<int> m) {
      if (b.length < m.length) return false;
      for (var i = 0; i < m.length; i++) {
        if (b[i] != m[i]) return false;
      }
      return true;
    }

    if (path.endsWith('.ipa') || path.endsWith('.apk') || path.endsWith('.zip')) {
      return has(const [0x50, 0x4B]); // PK：zip/apk/ipa
    }
    if (path.endsWith('.exe')) {
      return has(const [0x4D, 0x5A]); // MZ
    }
    if (path.endsWith('.tar.gz') || path.endsWith('.tgz')) {
      return has(const [0x1F, 0x8B]); // gzip
    }
    if (path.endsWith('.deb')) {
      return has(const [0x21, 0x3C]); // !<
    }
    if (path.endsWith('.rpm')) {
      return has(const [0xED, 0xAB, 0xEE, 0xDB]);
    }
    return !_isHtmlBody(b);
  }

  /// 跳过空白后第一个可见字符是 '<' 就按 HTML 页处理
  static bool _isHtmlBody(List<int> b) {
    final n = b.length < 512 ? b.length : 512;
    for (var i = 0; i < n; i++) {
      final c = b[i];
      if (c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D) continue;
      return c == 0x3C;
    }
    return true;
  }
}
