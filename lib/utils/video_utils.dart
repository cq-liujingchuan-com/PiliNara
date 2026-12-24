import 'dart:async';

import 'package:PiliPlus/models/common/video/base_quality.dart';
import 'package:PiliPlus/models/common/video/cdn_type.dart';
import 'package:PiliPlus/models/common/video/video_decode_type.dart';
import 'package:PiliPlus/models/video/play/url.dart'
    show AudioItem, VideoItem, FormatItem;
import 'package:PiliPlus/models_new/live/live_room_play_info/codec.dart';
import 'package:PiliPlus/utils/cdn_node_store.dart';
import 'package:PiliPlus/utils/directed_cdn.dart';
import 'package:PiliPlus/utils/extension/iterable_ext.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart'
    show kDebugMode, debugPrint, visibleForTesting;

abstract final class VideoUtils {
  static CDNService cdnService = Pref.defaultCDNService;
  static String? customCDNUrl = Pref.customCDNUrl;

  /// 自动 CDN：开启后由卡顿测速选中节点，优先于自定义节点
  /// v2.4.6：自动测速已停用；保留只读字段供手动选路代码兼容。
  static bool autoCDN = false;
  static String? autoCdnHost = Pref.autoCdnHost;
  static String? liveCdnUrl = Pref.liveCdnUrl;
  static bool disableAudioCDN = Pref.disableAudioCDN;

  /// 定向流量模式：开启后仅在移动数据下接管点播/音频/直播/下载的选路，
  /// 优先使用 B 站官方云镜像，避开 PCDN 与不可靠的自建边缘节点。
  static bool directedTraffic = Pref.directedTraffic;

  /// 当前是否处于移动数据，由 [initDirectedTraffic] 订阅系统网络类型维护。
  static bool directedOnMobile = false;

  /// 测试注入网络类型；null 表示读取 [directedOnMobile]。
  @visibleForTesting
  static bool? debugDirectedMobile;

  static StreamSubscription<List<ConnectivityResult>>? _directedNetSub;
  static String? _directedCurrentHost;

  /// 定向模式此刻是否生效：开关打开且处于移动数据。WiFi 下免流不适用，
  /// 不接管选路，沿用用户原有 CDN 设置。
  static bool get directedActive =>
      directedTraffic && (debugDirectedMobile ?? directedOnMobile);

  static const _proxyTf = 'proxy-tf-all-ws.bilivideo.com';

  static final _mirrorRegex = RegExp(
    r'^https?://(?:upos-\w+-(?!302)\w+|(?:upos|proxy)-tf-[^/]+)\.(?:bilivideo|akamaized)\.(?:com|net)/upgcxcode',
  );

  static final _mCdnTfRegex = RegExp(
    r'^https?://(?:(?:(?:\d{1,3}\.){3}\d{1,3}|[^/]+\.mcdn\.bilivideo\.(?:com|cn|net))(?:\:\d{1,5})?/v\d/resource)',
  );

  static const _mediaHostSuffixes = [
    '.bilivideo.com',
    '.bilivideo.cn',
    '.acgvideo.com',
    '.akamaized.net',
  ];

  // host 首段为 API/上报类前缀的域名不参与自定义节点替换
  static final _blockedHostPrefix = RegExp(r'^(?:bvc|data|pbp|api)[\w-]*\.');

  static bool _isReplaceableMediaHost(String host) {
    final lower = host.toLowerCase();
    if (_blockedHostPrefix.hasMatch(lower)) {
      return false;
    }
    return lower == 'edge.mountaintoys.cn' ||
        _mediaHostSuffixes.any(lower.endsWith);
  }

  /// 完整 URL 提取 host；纯 host 不得含路径/查询/锚点；空白视为 null
  static String? normalizeCustomCDNHost(String? value) {
    final trimmed = value?.trim();
    if (trimmed == null || trimmed.isEmpty) {
      return null;
    }
    final uri = Uri.tryParse(trimmed);
    if (uri == null) {
      return null;
    }
    if (uri.hasScheme) {
      return uri.host.isEmpty ? null : uri.host;
    }
    if (trimmed.contains('/') ||
        trimmed.contains('?') ||
        trimmed.contains('#') ||
        trimmed.contains(' ')) {
      return null;
    }
    return trimmed;
  }

  /// 当前生效 CDN 的展示文本：自定义节点优先反查节点表标注地区运营商
  static String effectiveCdnDesc() {
    if (directedTraffic) {
      if (!directedActive) {
        return '定向流量待命（仅移动数据生效，WiFi 沿用原 CDN 设置）';
      }
      final host = _directedCurrentHost;
      return host == null
          ? '定向流量（移动数据·官方镜像）'
          : '定向流量：${CdnNodeStore.labelOf(host) ?? host}';
    }
    if (autoCDN) {
      final autoHost = autoCdnHost;
      return autoHost == null
          ? '自动（启动/卡顿时测速）'
          : '自动：${CdnNodeStore.labelOf(autoHost) ?? autoHost}';
    }
    final host = customCDNUrl;
    if (host == null) {
      return cdnService.desc;
    }
    return CdnNodeStore.labelOf(host) ?? '自定义：$host';
  }

  /// 切换定向流量模式；开启时刷新网络类型监听，关闭后恢复原有 CDN 设置。
  static void setDirectedTraffic(bool value) {
    directedTraffic = value;
    _directedCurrentHost = null;
    if (value) {
      CdnNodeStore.load();
      initDirectedTraffic();
    } else {
      directedOnMobile = false;
      _directedNetSub?.cancel();
      _directedNetSub = null;
    }
  }

  static bool _isMobileNetwork(List<ConnectivityResult> result) =>
      result.contains(ConnectivityResult.mobile) &&
      !result.contains(ConnectivityResult.wifi);

  /// 应用启动时调用：若定向模式已开启，刷新并监听当前网络类型。
  static void initDirectedTraffic() {
    if (!directedTraffic) {
      return;
    }
    unawaited(_refreshDirectedNetwork());
    _directedNetSub ??= Connectivity().onConnectivityChanged.listen((result) {
      directedOnMobile = _isMobileNetwork(result);
    });
  }

  static Future<void> _refreshDirectedNetwork() async {
    try {
      final result = await Connectivity().checkConnectivity();
      directedOnMobile = _isMobileNetwork(result);
    } catch (_) {
      // 平台不支持或测试环境：保守视为非移动数据，不接管选路。
      directedOnMobile = false;
    }
  }

  /// 供自动 CDN 在网络切换后立即刷新网络类型，避免沿用旧网络的判定。
  static Future<void> refreshNetworkType() => _refreshDirectedNetwork();

  /// 把已经取好的点播地址换到另一条 CDN：只改写可跨 host 复用的
  /// /upgcxcode/ 路径，签名、查询串与码率路径原样保留，端口统一回落 443。
  /// 不可移植的路径（如 /v1/resource）或非媒体地址原样返回。
  static String? switchCdnHost(String? url, String host) {
    if (url == null || url.isEmpty) {
      return url;
    }
    final uri = Uri.tryParse(url);
    if (uri == null || uri.host.isEmpty || host.isEmpty) {
      return url;
    }
    if (uri.host == host &&
        uri.scheme == 'https' &&
        (!uri.hasPort || uri.port == 443)) {
      return url;
    }
    // PCDN 的 /v1/resource/upgcxcode/... 虽含同一段字样，但路径与端口
    // 绑定边缘节点，不能搬到大盘镜像；只有以 /upgcxcode/ 开头的才可移植。
    if (!uri.path.startsWith('/upgcxcode/')) {
      return url;
    }
    return uri.replace(scheme: 'https', host: host, port: 443).toString();
  }

  /// 为自动测速生成某个节点可直接下载的地址：优先取服务端下发的可跨 host
  /// 复用 /upgcxcode/ 路径改写；Akamai 使用自己的签名地址，不参与改写。
  static String? urlForHost(Iterable<String> urls, String host) {
    if (host.isEmpty) {
      return null;
    }
    for (final url in urls) {
      final uri = Uri.tryParse(url);
      if (uri == null || uri.host.isEmpty) {
        continue;
      }
      if (uri.host == host &&
          uri.scheme == 'https' &&
          (!uri.hasPort || uri.port == 443)) {
        return url;
      }
      if (host == CDNService.akamai.host) {
        continue;
      }
      if (!uri.path.startsWith('/upgcxcode/') ||
          !_isReplaceableMediaHost(uri.host)) {
        continue;
      }
      return switchCdnHost(url, host);
    }
    return null;
  }

  /// 定向模式取址：
  /// 1. 优先保留服务端下发的官方镜像且非 PCDN 地址（https 443、/upgcxcode/、os 非 mcdn）；
  /// 2. 否则把可跨 host 复用的 /upgcxcode/ PCDN 地址改写到官方镜像并回落 443；
  /// 3. 都不可用时保留服务端原始首条地址，绝不落到 `-cu-` 自建节点。
  static String _pickDirectedUrl(
    Iterable<String> urls, {
    String? preferredHost,
  }) {
    final list = urls.toList();
    if (list.isEmpty) {
      _directedCurrentHost = null;
      return '';
    }
    Uri? standardFallback;
    for (final url in list) {
      final uri = Uri.tryParse(url);
      if (uri == null || uri.host.isEmpty) {
        continue;
      }
      final port = uri.hasPort ? uri.port : 443;
      if (DirectedCdn.isOfficialMirror(uri.host) &&
          uri.scheme == 'https' &&
          port == 443 &&
          uri.path.contains('/upgcxcode/') &&
          uri.queryParameters['os'] != 'mcdn') {
        if (preferredHost == null || uri.host == preferredHost) {
          _directedCurrentHost = uri.host;
          return url;
        }
        standardFallback ??= uri;
      }
    }
    // 尝试改写到指定官方镜像（首选通常来自官方镜像备选表）。
    // /upgcxcode/ 并不保证所有签名都能跨主机复用：v2.4.9 的原始候选保底
    // 必须直接使用服务端原串，不能经过本函数再次改写。
    if (preferredHost != null && standardFallback != null) {
      _directedCurrentHost = preferredHost;
      return standardFallback.replace(host: preferredHost).toString();
    }
    for (final url in list) {
      final uri = Uri.tryParse(url);
      if (uri == null || uri.host.isEmpty) {
        continue;
      }
      final host = uri.host.toLowerCase();
      // 只对 /upgcxcode/ 尝试跨 host 改写，并假设备选主机接受该签名；
      // /v1/resource 等 PCDN 路径保持原样，改写失败由播放器原始候选保底接住。
      if (!uri.path.contains('/upgcxcode/')) {
        continue;
      }
      if (!_isReplaceableMediaHost(host) && !_mirrorRegex.hasMatch(url)) {
        continue;
      }
      final target =
          preferredHost ??
          (DirectedCdn.isOfficialMirror(host)
              ? host
              : DirectedCdn.fallbackMirror);
      _directedCurrentHost = target;
      return uri.replace(scheme: 'https', host: target, port: 443).toString();
    }
    final first = list.first;
    final host = Uri.tryParse(first)?.host;
    _directedCurrentHost = (host == null || host.isEmpty) ? null : host;
    return first;
  }

  /// [customHost] 显式指定自定义节点（节点测速用）；未传时按 [applyCustomCDN]
  /// 决定是否采用全局自定义节点。全局自定义生效时完全旁路枚举语义。
  static String getCdnUrl(
    Iterable<String> urls, {
    CDNService? defaultCDNService,
    String? customHost,
    bool applyCustomCDN = true,
    bool isAudio = false,
    String? preferredHost,
  }) {
    final isDirectedCall =
        directedActive &&
        applyCustomCDN &&
        customHost == null &&
        defaultCDNService == null;
    if (isDirectedCall) {
      // 定向模式接管点播/音频/下载：忽略手动 CDN 与音频例外，但采用自动
      // CDN 在官方镜像里测出的最快节点（仅限官方镜像，守住免流范围）。
      final autoHost = autoCDN ? autoCdnHost : null;
      final automaticPreferred =
          autoHost != null && DirectedCdn.isOfficialMirror(autoHost)
          ? DirectedCdn.hostOf(autoHost)
          : null;
      // 播放器换线时显式传入官方镜像；只接受官方白名单，不能借此把定向
      // 流量改写到自建节点或非白名单主机。
      final requested = preferredHost == null
          ? null
          : DirectedCdn.hostOf(preferredHost);
      final preferred = requested != null && DirectedCdn.isOfficialMirror(requested)
          ? requested
          : automaticPreferred;
      return _pickDirectedUrl(urls, preferredHost: preferred);
    } else {
      defaultCDNService ??= cdnService;
      if (customHost == null && applyCustomCDN) {
        if (autoCDN) {
          // 旧版本可能存过海外/香港节点，自动选路不再使用。
          final host = autoCdnHost;
          if (host != null && !CdnNodeStore.isOverseasHost(host)) {
            customHost = host;
          }
        } else {
          customHost = customCDNUrl;
        }
      }
      if (isAudio && disableAudioCDN) {
        customHost = null;
      }
    }

    if (customHost == null && defaultCDNService == CDNService.baseUrl) {
      return urls.first;
    }

    if (defaultCDNService == CDNService.akamai &&
        !(isAudio && disableAudioCDN)) {
      // Akamai URLs have their own signature (e.g. hdnts). Replacing another
      // CDN's host preserves the wrong signature and results in HTTP 403.
      // Keep the API-provided URL intact, including its encoded query string.
      return urls.firstWhere(
        (url) => Uri.tryParse(url)?.host == CDNService.akamai.host,
        orElse: () => urls.first,
      );
    }

    String? mcdnTf;
    String? mcdnUpgcxcode;

    String last = '';
    for (final url in urls) {
      last = url;
      if (_mirrorRegex.hasMatch(url)) {
        final uri = Uri.parse(url);
        if (uri.queryParameters['os'] == 'mcdn') {
          // upos-sz-mirrorcoso1.bilivideo.com os=mcdn
          mcdnUpgcxcode = url;
        } else {
          if (customHost != null) {
            return uri.replace(host: customHost).toString();
          }
          if (defaultCDNService == CDNService.backupUrl ||
              (isAudio && disableAudioCDN)) {
            return url;
          }
          return uri.replace(host: defaultCDNService.host).toString();
        }
      }

      if (_mCdnTfRegex.hasMatch(url)) {
        mcdnTf = url;
        continue;
      }

      // upos-\w*-302.* & bcache & mcdn host but upgcxcode path
      if (url.contains('/upgcxcode/')) {
        mcdnUpgcxcode = url;
        continue;
      }

      // may be deprecated
      if (url.contains('szbdyd.com')) {
        final uri = Uri.parse(url);
        final hostname =
            (isDirectedCall ? customHost : uri.queryParameters['xy_usource']) ??
            customHost ??
            defaultCDNService.host;
        return uri
            .replace(scheme: 'https', host: hostname, port: 443)
            .toString();
      }

      if (kDebugMode) {
        debugPrint('unknown cdn type: $url');
      }
    }

    if (mcdnUpgcxcode != null) {
      final uri = Uri.parse(mcdnUpgcxcode);
      if (customHost != null && _isReplaceableMediaHost(uri.host)) {
        return uri.replace(host: customHost).toString();
      }
      // 定向模式不能落回阿里云兜底；无法替换的原始地址原样保留。
      if (isDirectedCall) {
        return mcdnUpgcxcode;
      }
      return uri
          .replace(host: defaultCDNService.host ?? CDNService.ali.host)
          .toString();
    }
    return mcdnTf == null
        ? last
        : Uri(
            scheme: 'https',
            host: _proxyTf,
            queryParameters: {'url': mcdnTf},
          ).toString();
  }

  static String getLiveCdnUrl(CodecItem e, {int index = 0}) {
    final urlInfo = e.urlInfo.getOrFirst(index);
    if (directedActive) {
      // 定向模式忽略手填直播 CDN，直接用服务端按当前网络调度的首个 host+extra；
      // 不再按 `-cu-` 线路重排，避免选中不可达的自建节点。
      return urlInfo.host + e.baseUrl + urlInfo.extra;
    }
    return (liveCdnUrl ?? urlInfo.host) + e.baseUrl + urlInfo.extra;
  }

  static VideoDecodeFormatType selectCodec(
    Iterable<String> codecs,
    List<VideoDecodeFormatType> preferCodecs,
  ) {
    if (preferCodecs.isNotEmpty) {
      int bestIndex = preferCodecs.length;
      for (final e in codecs) {
        for (int i = 0; i < bestIndex; i++) {
          if (preferCodecs[i].codes.any(e.startsWith)) {
            bestIndex = i;
            if (bestIndex == 0) {
              return preferCodecs[0];
            }
            break;
          }
        }
      }
      if (bestIndex < preferCodecs.length) {
        return preferCodecs[bestIndex];
      }
    }
    return VideoDecodeFormatType.fromString(codecs.first);
  }

  static int _findAvailableVideoQuality(
    List<VideoItem> videoList,
    List<int>? acceptQuality,
    int preferQuality,
  ) {
    final highestVideoQa = videoList.first.id;
    if (preferQuality >= highestVideoQa) {
      return highestVideoQa;
    }

    if (acceptQuality != null && acceptQuality.isNotEmpty) {
      return acceptQuality.findTargetMedia((e) => e, preferQuality);
    }

    return videoList.findTargetMedia((e) => e.id, preferQuality).quality.code;
  }

  static (
    int targetQuality,
    FormatItem targetFormat,
    VideoDecodeFormatType targetDecode,
    VideoItem targetVideo,
  )
  findTargetVideo(
    List<VideoItem> videoList,
    int preferQuality,
    List<int>? acceptQuality,
    List<FormatItem> supportFormats,
    List<VideoDecodeFormatType> preferCodecs,
  ) {
    assert(videoList.isNotEmpty);

    final targetQuality = _findAvailableVideoQuality(
      videoList,
      acceptQuality,
      preferQuality,
    );

    final targetFormat = supportFormats.firstWhere(
      (e) => e.quality == targetQuality,
      orElse: () => supportFormats.first,
    );

    final targetDecode = VideoUtils.selectCodec(
      targetFormat.codecs!,
      preferCodecs,
    );

    final targetQaVideoList = videoList
        .where((e) => e.id == targetQuality)
        .toList();

    final targetVideo = targetQaVideoList.firstWhere(
      (e) => targetDecode.codes.any(e.codecs!.startsWith),
      orElse: () => targetQaVideoList.first,
    );

    return (targetVideo.id, targetFormat, targetDecode, targetVideo);
  }

  static AudioItem findTargetAudio(
    List<AudioItem> audioList,
    int preferQuality,
  ) {
    assert(audioList.isNotEmpty);

    final preferredRank = AudioQuality.fromCode(preferQuality).rank;
    return audioList.findTargetMedia(
      (audio) => AudioQuality.fromCode(audio.id).rank,
      preferredRank,
    );
  }
}
