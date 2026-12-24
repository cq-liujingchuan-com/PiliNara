import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:PiliPlus/http/api.dart';
import 'package:PiliPlus/http/constants.dart';
import 'package:PiliPlus/http/loading_state.dart';
import 'package:PiliPlus/http/retry_interceptor.dart';
import 'package:PiliPlus/http/user.dart';
import 'package:PiliPlus/utils/accounts.dart';
import 'package:PiliPlus/utils/accounts/account.dart';
import 'package:PiliPlus/utils/accounts/account_manager/account_mgr.dart';
import 'package:PiliPlus/utils/global_data.dart';
import 'package:PiliPlus/utils/login_utils.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:PiliPlus/utils/utils.dart';
import 'package:brotli/brotli.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:dio_http2_adapter/dio_http2_adapter.dart';
import 'package:flutter/foundation.dart' show kDebugMode, listEquals;

class Request {
  static final gzip = ZLibDecoder(gzip: true);
  static const brotli = BrotliDecoder();

  static final Request _instance = Request._internal();
  static late AccountManager accountManager;
  static final _enableHttp2 = Pref.enableHttp2;
  static late final Dio dio;
  static Dio? _http11Dio;
  static Dio get http11Dio {
    // 允许在单例构造前被直接访问：先确保 dio / 适配器已经初始化
    Request();
    return _http11Dio ??= _enableHttp2 ? _cloneHttp11Dio() : dio;
  }

  static Http2Adapter? _http2Adapter;

  /// 协商到 http/1.1 的主机：dio_http2_adapter 每次请求都会先按 ALPN 试一次
  /// h2 握手，对只提供 http/1.1 的服务（空降助手等第三方接口）每次都要白等
  /// 一次注定失败的 TLS 握手。记住这些主机，后续请求直接走 http/1.1 客户端。
  static final Set<String> _http11Hosts = <String>{};

  static Dio _dioFor(String url) {
    if (_enableHttp2 && _http11Hosts.isNotEmpty) {
      final host = Uri.tryParse(url)?.host;
      if (host != null && _http11Hosts.contains(host)) {
        return http11Dio;
      }
    }
    return dio;
  }

  /// 当前生效的代理（开关打开且 host/port 合法时）
  static ({String host, int port})? get proxyConfig {
    if (!Pref.enableSystemProxy) return null;
    return parseProxy(Pref.systemProxyHost, Pref.systemProxyPort);
  }

  /// 解析代理地址：兼容把 `host:port` 填在 Host 栏、带 http:// 前缀、
  /// 端口两侧有多余空格等写法。解析失败返回 null。
  static ({String host, int port})? parseProxy(
    String rawHost,
    String rawPort,
  ) {
    var host = rawHost.trim();
    if (host.isEmpty) return null;
    host = host.replaceFirst(RegExp(r'^[a-zA-Z][a-zA-Z0-9+.\-]*://'), '');
    host = host.split('/').first;
    var port = int.tryParse(rawPort.trim());
    if (host.startsWith('[')) {
      final end = host.indexOf(']');
      if (end > 0) {
        final rest = host.substring(end + 1);
        if (rest.startsWith(':')) {
          port ??= int.tryParse(rest.substring(1));
        }
        host = host.substring(0, end + 1);
      }
    } else {
      final idx = host.lastIndexOf(':');
      if (idx > 0 && host.indexOf(':') == idx) {
        final maybePort = int.tryParse(host.substring(idx + 1));
        if (maybePort != null) {
          port ??= maybePort;
          host = host.substring(0, idx);
        }
      }
    }
    host = host.trim();
    if (host.isEmpty || port == null || port <= 0 || port > 65535) {
      return null;
    }
    return (host: host, port: port);
  }

  /// 代理开关/地址变更后重建连接池，让新配置立即生效，无需重启
  static void applyNetworkSettings() {
    // 确保单例已初始化（否则 dio 还是 late 未赋值）
    Request();
    _networkChangeDebounce?.cancel();
    _resetAdaptersForNetworkChange();
  }

  factory Request() => _instance;

  /// 设置cookie
  static void setCookie() {
    accountManager = AccountManager();
    dio.interceptors.add(accountManager);
    Accounts.refresh();
    LoginUtils.setWebCookie();

    if (Accounts.main.isLogin) {
      final coin = Pref.userInfoCache?.money;
      if (coin == null) {
        setCoin();
      } else {
        GlobalData().coins = coin;
      }
    }
  }

  static Future<void> setCoin() async {
    final res = await UserHttp.getCoin();
    if (res case Success(:final response)) {
      GlobalData().coins = response;
    }
  }

  static Future<void> buvidActive(Account account) async {
    // 这样线程不安全, 但仍按预期进行
    if (account.activated) return;
    account.activated = true;
    try {
      // final html = await Request().get(Api.dynamicSpmPrefix,
      //     options: Options(extra: {'account': account}));
      // final String spmPrefix = _spmPrefixExp.firstMatch(html.data)!.group(1)!;
      final String randPngEnd = base64.encode([
        ...Iterable<int>.generate(32, (_) => Utils.random.nextInt(256)),
        0,
        0,
        0,
        0,
        73,
        69,
        78,
        68,
        ...Iterable<int>.generate(4, (_) => Utils.random.nextInt(256)),
      ]);

      final jsonData = json.encode({
        '3064': 1,
        '39c8': '333.1387.fp.risk',
        '3c43': {
          'adca': 'Linux',
          'bfe9': randPngEnd.substring(randPngEnd.length - 50),
        },
      });

      await Request().post(
        Api.activateBuvidApi,
        data: {'payload': jsonData},
        options: Options(
          extra: {'account': account},
          contentType: Headers.jsonContentType,
        ),
      );
    } catch (_) {}
  }

  static Dio _cloneHttp11Dio() {
    final h11 = dio.clone(
      httpClientAdapter: _http2Adapter!.fallbackAdapter,
    );
    final interceptors = h11.interceptors;
    for (var i = 0; i < interceptors.length; i++) {
      final elem = interceptors[i];
      if (elem is RetryInterceptor) {
        interceptors[i] = elem.copyWith(client: h11);
        break;
      }
    }
    return h11;
  }

  static Timer? _networkChangeDebounce;

  static void _onConnectivityChanged(List<ConnectivityResult> result) {
    if (listEquals(result, const [ConnectivityResult.none])) {
      return;
    }
    _networkChangeDebounce?.cancel();
    _networkChangeDebounce = Timer(
      const Duration(milliseconds: 500),
      _resetAdaptersForNetworkChange,
    );
  }

  static void _watchConnectivity() {
    Connectivity().onConnectivityChanged.skip(1).listen(_onConnectivityChanged);
  }

  static (IOHttpClientAdapter, ConnectionManager?) _createPool() {
    final proxy = proxyConfig;
    final bool enableSystemProxy = proxy != null;
    final String proxyAddress = enableSystemProxy
        ? '${proxy.host}:${proxy.port}'
        : '';

    HttpClient createHttpClient() {
      final client = HttpClient()
        ..idleTimeout = const Duration(seconds: 15)
        ..autoUncompress = false; // Http2Adapter没有自动解压, 统一行为
      if (enableSystemProxy) {
        client.findProxy = (_) => 'PROXY $proxyAddress';
      }
      if (Pref.badCertificateCallback) {
        // 与 h2 通道的 onBadCertificate 保持一致：开启「忽略证书错误」时
        // 降级到 http/1.1 的请求（如空降助手）也要放行，不能只有 h2 放行。
        // 注意只有显式开启才放行：开代理不等于允许中间人证书
        client.badCertificateCallback = (cert, host, port) => true;
      }
      return client;
    }

    final http11Adapter = IOHttpClientAdapter(
      createHttpClient: createHttpClient,
    );

    final connectionManager = _enableHttp2
        ? ConnectionManager(
            idleTimeout: const Duration(seconds: 15),
            // 必须同时声明 http/1.1：dio_http2_adapter 默认只alpn声明 h2，
            // 严格实现 RFC 7301 的服务端（空降助手等仅提供 http/1.1 的第三方服务）
            // 会在 TLS 握手阶段直接回 no_application_protocol，抛 HandshakeException，
            // 此时 fallbackAdapter 根本没有机会接管，请求必然失败。
            // 声明 h2+http/1.1 后，协商到 http/1.1 会抛 DioH2NotSupportedException，
            // 由 Http2Adapter 自动降级到 fallbackAdapter。
            supportedProtocols: const ['h2', 'http/1.1'],
            onClientCreate: enableSystemProxy || Pref.badCertificateCallback
                ? (_, config) {
                    if (enableSystemProxy) {
                      config.proxy = Uri(
                        scheme: 'http',
                        host: proxy.host,
                        port: proxy.port,
                      );
                    }
                    if (Pref.badCertificateCallback) {
                      config.onBadCertificate = (_) => true;
                    }
                  }
                : null,
          )
        : null;
    return (http11Adapter, connectionManager);
  }

  @pragma('vm:notify-debugger-on-exception')
  static void _resetAdaptersForNetworkChange() {
    try {
      final (h11, connectionManager) = _createPool();
      final h2 = _http2Adapter;
      if (connectionManager != null && h2 != null) {
        h2
          ..connectionManager.close(force: true)
          ..connectionManager = connectionManager
          ..fallbackAdapter.close(force: true)
          ..fallbackAdapter = h11;
        // 换了网络，之前记下的 http/1.1 主机作废，重新协商
        _http11Hosts.clear();
        _http11Dio?.httpClientAdapter = h11;
      } else {
        dio
          ..httpClientAdapter.close(force: true)
          ..httpClientAdapter = h11;
      }
    } catch (_) {}
  }

  /*
   * config it and create
   */
  Request._internal() {
    //BaseOptions、Options、RequestOptions 都可以配置参数，优先级别依次递增，且可以根据优先级别覆盖参数
    BaseOptions options = BaseOptions(
      //请求基地址,可以包含子路径
      baseUrl: HttpString.apiBaseUrl,
      //连接服务器超时时间，单位是毫秒.
      connectTimeout: const Duration(milliseconds: 10000),
      //响应流上前后两次接受到数据的间隔，单位为毫秒。
      receiveTimeout: const Duration(milliseconds: 10000),
      //Http请求头.
      headers: {
        'user-agent': 'Dart/3.6 (dart:io)', // Http2Adapter不会自动添加标头
        if (!_enableHttp2) 'connection': 'keep-alive',
        'accept-encoding': 'br,gzip',
      },
      responseDecoder: _responseDecoder, // Http2Adapter没有自动解压
      persistentConnection: true,
    );

    final (h11, connectionManager) = _createPool();

    if (_enableHttp2) {
      final h2 = Http2Adapter(
        connectionManager,
        fallbackAdapter: h11,
        // ALPN 协商到 http/1.1 时 Http2Adapter 会抛 DioH2NotSupportedException
        // 并走这里：记下这个主机，后续请求直接用 http/1.1 客户端，
        // 不用每次都先白跑一遍注定失败的 h2 握手
        onNotSupported: (options, requestStream, cancelFuture, exception) {
          _http11Hosts.add(options.uri.host);
          return _http2Adapter!.fallbackAdapter.fetch(
            options,
            requestStream,
            cancelFuture,
          );
        },
      );
      _http2Adapter = h2;
      dio = Dio(options)..httpClientAdapter = h2;
    } else {
      dio = Dio(options)..httpClientAdapter = h11;
    }

    // 先于其他Interceptor
    if (Pref.retryCount != 0) {
      dio.interceptors.add(
        RetryInterceptor(dio, Pref.retryCount, Pref.retryDelay),
      );
    }

    // 日志拦截器 输出请求、响应内容
    if (kDebugMode) {
      dio.interceptors.add(
        LogInterceptor(
          request: false,
          requestHeader: false,
          responseHeader: false,
        ),
      );
    }

    dio
      ..transformer = BackgroundTransformer()
      ..options.validateStatus = (int? status) {
        return status != null && status >= 200 && status < 300;
      };

    if (Platform.isIOS) _watchConnectivity();
  }

  /*
   * get请求
   */
  Future<Response> get<T>(
    String url, {
    Map<String, dynamic>? queryParameters,
    Options? options,
    CancelToken? cancelToken,
  }) async {
    try {
      return await _dioFor(url).get<T>(
        url,
        queryParameters: queryParameters,
        options: options,
        cancelToken: cancelToken,
      );
    } on DioException catch (e) {
      return Response(
        data: {
          'message': await AccountManager.dioError(e),
        }, // 将自定义 Map 数据赋值给 Response 的 data 属性
        statusCode: e.response?.statusCode ?? -1,
        requestOptions: e.requestOptions,
      );
    }
  }

  /*
   * post请求
   */
  Future<Response> post<T>(
    String url, {
    Object? data,
    Map<String, dynamic>? queryParameters,
    Options? options,
    CancelToken? cancelToken,
  }) async {
    // if (kDebugMode) debugPrint('post-data: $data');
    try {
      return await _dioFor(url).post<T>(
        url,
        data: data,
        queryParameters: queryParameters,
        options: options,
        cancelToken: cancelToken,
      );
    } on DioException catch (e) {
      AccountManager.toast(e);
      return Response(
        data: {
          'message': await AccountManager.dioError(e),
        }, // 将自定义 Map 数据赋值给 Response 的 data 属性
        statusCode: e.response?.statusCode ?? -1,
        requestOptions: e.requestOptions,
      );
    }
  }

  Future<Response> request<T>(
    String url, {
    Map<String, dynamic>? queryParameters,
    Object? data,
    Options? options,
    CancelToken? cancelToken,
  }) async {
    try {
      return await _dioFor(url).request<T>(
        url,
        data: data,
        queryParameters: queryParameters,
        options: options,
        cancelToken: cancelToken,
      );
    } on DioException catch (e) {
      return Response(
        data: {
          'message': await AccountManager.dioError(e),
        }, // 将自定义 Map 数据赋值给 Response 的 data 属性
        statusCode: e.response?.statusCode ?? -1,
        requestOptions: e.requestOptions,
      );
    }
  }

  /*
   * 下载文件
   */
  Future<Response> downloadFile(
    String urlPath,
    String savePath, {
    CancelToken? cancelToken,
  }) async {
    try {
      return await _dioFor(urlPath).download(
        urlPath,
        savePath,
        cancelToken: cancelToken,
        // onReceiveProgress: (int count, int total) {
        // 进度
        // if (kDebugMode) debugPrint("$count $total");
        // },
      );
      // if (kDebugMode) debugPrint('downloadFile success: ${response.data}');
    } on DioException catch (e) {
      // if (kDebugMode) debugPrint('downloadFile error: $e');
      return Response(
        data: {
          'message': await AccountManager.dioError(e),
        },
        statusCode: e.response?.statusCode ?? -1,
        requestOptions: e.requestOptions,
      );
    }
  }

  static List<int> responseBytesDecoder(
    List<int> responseBytes,
    Map<String, List<String>> headers,
  ) => switch (headers['content-encoding']?.firstOrNull) {
    'gzip' => gzip.convert(responseBytes),
    'br' => brotli.convert(responseBytes),
    _ => responseBytes,
  };

  static String _responseDecoder(
    List<int> responseBytes,
    RequestOptions options,
    ResponseBody responseBody,
  ) => utf8.decode(
    responseBytesDecoder(responseBytes, responseBody.headers),
    allowMalformed: true,
  );
}
