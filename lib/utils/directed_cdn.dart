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
/// 注意：是否真正计入定向流量由运营商按实际访问域名/IP 判定，本策略只保证
/// 使用官方镜像线路，不承诺 100% 免流。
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
}
