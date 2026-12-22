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
    'https://gh-proxy.net/',
    'https://ghfast.top/',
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

  /// 下载地址过一遍线路探测：探到可用镜像就换成镜像地址
  static Future<String> pickAsset(String rawUrl) async {
    if (rawUrl.isEmpty || !enabled) return rawUrl;
    final alive = _alive;
    if (alive == '') return rawUrl;
    if (alive != null) return '$alive$rawUrl';
    for (final prefix in prefixes) {
      final url = '$prefix$rawUrl';
      if (await _reachable(url)) {
        _alive = prefix;
        if (kDebugMode) debugPrint('update mirror: $prefix');
        return url;
      }
    }
    _alive = '';
    if (kDebugMode) debugPrint('update mirror: none, fallback to github');
    return rawUrl;
  }

  /// 只发 HEAD；有的镜像不认 HEAD，再退回取前 1KB 试一下
  static Future<bool> _reachable(String url) async {
    // 底层 dio 是 late final，先确保单例已经建过
    Request();
    try {
      // Request 只包了 get/post，探测直接走底层 dio（超时/校验状态在这里自定义）
      await Request.dio.head(
        url,
        options: Options(
          followRedirects: false,
          receiveTimeout: const Duration(seconds: 4),
          sendTimeout: const Duration(seconds: 4),
          validateStatus: (status) => status != null && status < 400,
          headers: {'user-agent': BrowserUa.mob},
        ),
      );
      return true;
    } catch (_) {}
    try {
      await Request.dio.get(
        url,
        options: Options(
          followRedirects: false,
          receiveTimeout: const Duration(seconds: 4),
          sendTimeout: const Duration(seconds: 4),
          validateStatus: (status) => status != null && status < 400,
          headers: {'user-agent': BrowserUa.mob, 'range': 'bytes=0-1023'},
        ),
      );
      return true;
    } catch (_) {
      return false;
    }
  }
}
