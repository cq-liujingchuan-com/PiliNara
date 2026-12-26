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
///    优先用最近一次探测/下载成功的镜像，其余候选依次兜底，全不通才退回直连。
abstract final class UpdateMirror {
  /// 候选镜像，拼法是「前缀 + 原始完整 URL」。
  /// 顺序只作同等条件下的优先级，实际以探测先通过的为准。
  static const List<String> prefixes = [
    'https://gh-proxy.com/',
    'https://ghproxy.net/',
  ];

  /// 单次探测的超时。镜像回源 GitHub 再下载，首字节实测可能超过 6 秒；
  /// 以前和普通接口一样卡 6 秒，慢一点的可用镜像会被误判成不可用。
  static const Duration _probeTimeout = Duration(seconds: 12);

  /// 本次进程内最近一次确认可用的镜像前缀：
  /// null = 还没确认过（或刚被重置），其它 = 可用的前缀。
  /// 不再缓存「全部失败」，否则一次网络抖动会让整个进程生命周期都退回直连。
  static String? _alive;

  static bool get enabled => Pref.updateMirror;

  /// 线路选择发生变化（切换开关、下载失败）后清掉缓存，下次重新探测。
  static void reset() {
    _alive = null;
  }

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

  /// 下载时的完整线路顺序：
  ///  - 未开代理且开启镜像：首选镜像 → 其余镜像 → GitHub 直连；
  ///  - 已开代理：先经代理直连 GitHub，再依次尝试各镜像（仅开启镜像时）；
  ///  - 关闭镜像：只用原本该走的线路，不碰第三方镜像。
  ///
  /// 探测只负责排先后，不再决定「能不能用镜像」：探测失败时下载仍会
  /// 逐个试镜像，避免探测抖动直接把大文件打回慢速直连。
  static List<String> downloadSources(
    String rawUrl, {
    required bool viaProxy,
    bool? mirrorEnabled,
    String? preferred,
  }) {
    if (rawUrl.isEmpty) return <String>[rawUrl];
    final useMirror = mirrorEnabled ?? enabled;
    final result = <String>[];
    void add(String url) {
      if (url.isNotEmpty && !result.contains(url)) result.add(url);
    }

    if (viaProxy) add(rawUrl);
    if (useMirror) {
      if (preferred != null && preferred != rawUrl) add(preferred);
      for (final prefix in prefixes) {
        add('$prefix$rawUrl');
      }
    }
    if (!viaProxy) add(rawUrl);
    return result;
  }

  /// 挑一条首选镜像地址：探到可用镜像就换成镜像地址，否则原样返回 rawUrl
  /// （下载流程仍会按 [downloadSources] 依次尝试镜像）。
  static Future<String> pickAsset(String rawUrl) async {
    if (rawUrl.isEmpty || !enabled) return rawUrl;
    // 已开启代理时优先走代理直连 GitHub：第三方镜像中转会绕过代理，
    // 可用性和内容完整性也不如官方源；代理不可用时下载流程还会回退镜像
    if (Request.proxyConfig != null) return rawUrl;
    final cached = _alive;
    if (cached != null) return '$cached$rawUrl';
    final prefix = await _firstAlive();
    if (prefix == null) {
      if (kDebugMode) debugPrint('update mirror: none, fallback to github');
      return rawUrl;
    }
    _alive = prefix;
    if (kDebugMode) debugPrint('update mirror: $prefix');
    return '$prefix$rawUrl';
  }

  /// 并行探测所有候选，返回最先通过内容校验的镜像；
  /// 不再等最慢的那个超时，坏镜像/慢镜像不会堵住已经可用的线路。
  static Future<String?> _firstAlive() async {
    if (prefixes.isEmpty) return null;
    final completer = Completer<String?>();
    var pending = prefixes.length;
    for (final prefix in prefixes) {
      unawaited(
        _probe(prefix).then(
          (ok) {
            if (ok) {
              if (!completer.isCompleted) completer.complete(prefix);
              return;
            }
            pending--;
            if (pending == 0 && !completer.isCompleted) {
              completer.complete(null);
            }
          },
          onError: (Object _) {
            pending--;
            if (pending == 0 && !completer.isCompleted) {
              completer.complete(null);
            }
          },
        ),
      );
    }
    return completer.future;
  }

  /// 取附件前 1KB 做内容校验，不能只看状态码：
  /// gh-proxy.net 曾把附件 302 到广告域名，HEAD+状态码会把劫持判定为「可用」。
  ///
  /// 用流式响应只读前 1KB 就断开：镜像不一定支持 Range，直接按 bytes 收
  /// 会把整个几百兆的安装包拉进内存。同时显式要求 identity 编码，
  /// 避免代理 gzip 之后魔数校验把真包误判成坏包。
  ///
  /// 探测必须和真正下载用同一个 http/1.1 客户端：下载走的是
  /// [Request.http11Dio]，以前探测却用默认的 h2 客户端，两条链路对镜像的
  /// 兼容性/耗时并不一样，会出现「探测通但下载挂」或反过来的情况。
  static Future<bool> _probe(String url) async {
    // 底层 dio 是 late final，先确保单例已经建过
    Request();
    final token = CancelToken();
    StreamSubscription<List<int>>? sub;
    try {
      final res = await Request.http11Dio.get<ResponseBody>(
        url,
        cancelToken: token,
        options: Options(
          responseType: ResponseType.stream,
          followRedirects: true,
          connectTimeout: _probeTimeout,
          receiveTimeout: _probeTimeout,
          sendTimeout: _probeTimeout,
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
      await done.future.timeout(_probeTimeout);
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

    if (path.endsWith('.ipa') ||
        path.endsWith('.apk') ||
        path.endsWith('.zip')) {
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
