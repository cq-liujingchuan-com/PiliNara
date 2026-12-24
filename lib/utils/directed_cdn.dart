/// 定向流量模式的选路策略。
///
/// 运营商的定向流量按目标域名/IP 白名单计费，并不按「哪家运营商的线路」判定：
/// `-cu-` 只是联通线路上的 B 站自建/边缘节点，不等于免流；而且这类节点常只
/// 在特定省份联通网内可解析，跨网/跨省很容易 DNS 失败或连接超时。
///
/// 所以这里不再枚举 `-cu-` 节点，只承认 B 站官方云镜像域名（`upos-*`）：
/// 服务端下发的地址里优先保留官方且非 PCDN 的那条，其余情况再由调用方
/// 改写到官方镜像。
///
/// 注意：是否真正计入定向流量由运营商按实际访问域名/IP 判定，优先走官方
/// 镜像也不承诺 100% 免流。v2.4.8 真机实测发现，服务端只下发 PCDN 地址时，
/// 改写到官方主机可能全部返回 403；因此 v2.4.9 在官方镜像耗尽后允许
/// 原样回退服务端候选保播放，但会明确提示原始线路可能不计入定向流量。
abstract final class DirectedCdn {
  /// B 站官方国内云镜像，与 [CDNService] 中的国内厂商节点一致。
  static const officialMirrors = <String>[
    'upos-sz-mirrorali.bilivideo.com',
    'upos-sz-mirroralib.bilivideo.com',
    'upos-sz-mirroralio1.bilivideo.com',
    'upos-sz-mirrorcos.bilivideo.com',
    'upos-sz-mirrorcosb.bilivideo.com',
    'upos-sz-mirrorcoso1.bilivideo.com',
    'upos-sz-mirrorhw.bilivideo.com',
    'upos-sz-mirrorhwb.bilivideo.com',
    'upos-sz-mirrorhwo1.bilivideo.com',
    'upos-sz-mirror08c.bilivideo.com',
    'upos-sz-mirror08ct.bilivideo.com',
    'upos-tf-all-hw.bilivideo.com',
    'upos-tf-all-tx.bilivideo.com',
  ];

  /// PCDN 地址改写到官方镜像时的兜底主机。
  static const fallbackMirror = 'upos-sz-mirrorali.bilivideo.com';

  /// 兜底镜像打开失败后的备选顺序：先换云厂商，避免在同一个镜像上原地重开。
  /// 只列官方国内镜像；是否真正计入定向流量仍由运营商判定。
  static const recoveryMirrors = <String>[
    'upos-sz-mirrorhwo1.bilivideo.com',
    'upos-sz-mirrorcoso1.bilivideo.com',
    'upos-sz-mirror08c.bilivideo.com',
    'upos-sz-mirroralio1.bilivideo.com',
    'upos-sz-mirrorhw.bilivideo.com',
    'upos-sz-mirrorcos.bilivideo.com',
    'upos-sz-mirroralib.bilivideo.com',
    'upos-sz-mirrorcosb.bilivideo.com',
    'upos-sz-mirrorhwb.bilivideo.com',
    'upos-sz-mirror08ct.bilivideo.com',
    'upos-tf-all-hw.bilivideo.com',
    'upos-tf-all-tx.bilivideo.com',
  ];

  static final _officialSet = officialMirrors.toSet();

  /// 从完整 URL 或 host 中提取小写主机名，非法输入返回空串。
  static String hostOf(String value) {
    final trimmed = value.trim().toLowerCase();
    if (trimmed.isEmpty) {
      return '';
    }
    final uri = Uri.tryParse(
      trimmed.contains('://')
          ? trimmed
          : trimmed.startsWith('//')
          ? 'https:$trimmed'
          : 'https://$trimmed',
    );
    return uri?.host ?? '';
  }

  /// 是否为 B 站官方国内云镜像主机。
  static bool isOfficialMirror(String hostOrUrl) =>
      _officialSet.contains(hostOf(hostOrUrl));

  /// 生成官方镜像的换线顺序：优先本次服务端实际下发的其他官方地址，
  /// 再用 [recoveryMirrors] 补足；[exclude] 中的主机不重复尝试。
  static List<String> recoveryHostsFor(
    Iterable<String> originalUrls, {
    Iterable<String> exclude = const [],
  }) {
    final excluded = exclude.map(hostOf).where((h) => h.isNotEmpty).toSet();
    final result = <String>[];
    void addIfAvailable(String host) {
      if (host.isEmpty || excluded.contains(host) || result.contains(host)) {
        return;
      }
      if (isOfficialMirror(host)) result.add(host);
    }

    for (final url in originalUrls) {
      addIfAvailable(hostOf(url));
    }
    for (final host in recoveryMirrors) {
      addIfAvailable(host);
    }
    return result;
  }

  /// 官方镜像全部失败后的最后一道保底：原样返回服务端下发的候选地址，
  /// 不替换 host、端口或签名。只在 [exclude] 之外挑选，避免重试已经失败的主机。
  ///
  /// 有音频候选时，视频与音频成对给出；两边数量不同就循环取较短的一组。
  /// 这里只负责选原始地址，不判断它是否属于定向流量，也不做任何测速。
  static List<({String video, String? audio})> originalPlaybackSources({
    required Iterable<String>? videoUrls,
    Iterable<String>? audioUrls,
    Iterable<String> exclude = const [],
  }) {
    final blocked = exclude.map(hostOf).where((h) => h.isNotEmpty).toSet();
    bool available(String url) {
      final uri = Uri.tryParse(url);
      return uri != null &&
          (uri.scheme == 'http' || uri.scheme == 'https') &&
          uri.host.isNotEmpty &&
          !blocked.contains(uri.host.toLowerCase());
    }

    final videos = (videoUrls ?? const <String>[]).where(available).toList();
    if (videos.isEmpty) return const [];
    final needsAudio = audioUrls != null && audioUrls.isNotEmpty;
    if (!needsAudio) {
      return [for (final video in videos) (video: video, audio: null)];
    }
    final audios = audioUrls.where(available).toList();
    if (audios.isEmpty) return const [];

    final count = videos.length > audios.length
        ? videos.length
        : audios.length;
    final result = <({String video, String? audio})>[];
    final seen = <String>{};
    for (var i = 0; i < count; i++) {
      final video = videos[i % videos.length];
      final audio = audios[i % audios.length];
      if (seen.add('$video\n$audio')) {
        result.add((video: video, audio: audio));
      }
    }
    return result;
  }
}
