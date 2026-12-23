/// 定向流量模式的选路策略：只按节点归属排序，不发起任何网络请求。
///
/// 优先级固定为：
/// 1. 联通边缘节点（`-cu-`）；
/// 2. 阿里云、华为云、腾讯云等主流厂商镜像；
/// 3. 其他国内线路；
/// 4. 海外/港澳与移动线路（兜底，尽量避免）。
///
/// 注意：是否真正计入定向流量由运营商按实际访问域名判定，本策略只保证「优先」
/// 使用联通线路，不承诺 100% 免流。
enum DirectedTier {
  unicom('联通线路'),
  majorCloud('主流云厂商'),
  otherDomestic('其他国内线路'),
  overseasOrMobile('海外/移动线路');

  final String desc;

  const DirectedTier(this.desc);
}

abstract final class DirectedCdn {
  /// 主流厂商镜像：阿里、腾讯、华为（含 estg / tf 系列）。
  /// 海外变体（aliov/cosov/hwov/cf1ov/akamai）会先被海外规则拦下。
  static final _majorRegex = RegExp(
    r'^upos-(?:[a-z0-9]+-)?(?:mirror(?:ali|cos|hw|08c|08h|08ct)|tf-all-(?:hw|tx)|estg(?:cos|hw))',
  );

  /// 海外/港澳节点：akamai、ov 变体、--ov- 外建、香港 cn-hk。
  static final _overseasRegex = RegExp(
    r'(?:akamai|akamaized|mirrorakam|(?:ali|cos|hw|cf\d*)ov(?:[-.]|$)|--ov-|cn-hk|(?:^|[.-])hk(?:[._-]|$))',
  );

  static const _overseasRegions = {'海外', '香港'};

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

  static Map<String, String> _regionIndex(Map<String, List<String>>? nodes) {
    final index = <String, String>{};
    if (nodes == null) {
      return index;
    }
    for (final entry in nodes.entries) {
      for (final host in entry.value) {
        index[hostOf(host)] = entry.key;
      }
    }
    return index;
  }

  static DirectedTier _classify(String host, String? region) {
    if (host.contains('-cu-')) {
      return DirectedTier.unicom;
    }
    if (_overseasRegex.hasMatch(host)) {
      return DirectedTier.overseasOrMobile;
    }
    if (_majorRegex.hasMatch(host)) {
      return DirectedTier.majorCloud;
    }
    if (region != null && _overseasRegions.contains(region)) {
      return DirectedTier.overseasOrMobile;
    }
    if (host.contains('-cm-')) {
      return DirectedTier.overseasOrMobile;
    }
    return DirectedTier.otherDomestic;
  }

  /// 判断单个 host/URL 的线路档位；[nodes] 用于按节点表的地区补充判断。
  static DirectedTier tierOf(
    String hostOrUrl, {
    Map<String, List<String>>? nodes,
  }) {
    final host = hostOf(hostOrUrl);
    if (host.isEmpty) {
      return DirectedTier.otherDomestic;
    }
    if (nodes == null) {
      return _classify(host, null);
    }
    String? region;
    for (final entry in nodes.entries) {
      if (entry.value.any((item) => hostOf(item) == host)) {
        region = entry.key;
        break;
      }
    }
    return _classify(host, region);
  }

  /// 按档位稳定排序：同档位保持传入顺序，便于调用方把签名原始地址放前面。
  static List<T> sortByTier<T>(
    Iterable<T> items,
    String Function(T item) hostOfItem, {
    Map<String, List<String>>? nodes,
  }) {
    final source = items.toList();
    final regions = _regionIndex(nodes);
    final indexed = [
      for (var i = 0; i < source.length; i++) (i, source[i]),
    ];
    final sorted = indexed
      ..sort((a, b) {
        final ta = _classify(
          hostOf(hostOfItem(a.$2)),
          regions[hostOf(hostOfItem(a.$2))],
        );
        final tb = _classify(
          hostOf(hostOfItem(b.$2)),
          regions[hostOf(hostOfItem(b.$2))],
        );
        final byTier = ta.index.compareTo(tb.index);
        return byTier != 0 ? byTier : a.$1.compareTo(b.$1);
      });
    return [for (final item in sorted) item.$2];
  }

  /// 纯 host 列表按档位稳定排序，保留原始字符串。
  static List<String> rankHosts(
    Iterable<String> hosts, {
    Map<String, List<String>>? nodes,
  }) => sortByTier(hosts, (host) => host, nodes: nodes);

  /// 生成定向模式的候选节点全表：节点表在前，内置厂商镜像补位，去重后按档位排序。
  static List<String> planHosts({
    Map<String, List<String>>? nodes,
    Iterable<String> extraHosts = const [],
  }) {
    final seen = <String>{};
    final all = <String>[];
    void add(String raw) {
      final host = hostOf(raw);
      if (host.isNotEmpty && seen.add(host)) {
        all.add(raw.trim());
      }
    }

    if (nodes != null) {
      for (final hosts in nodes.values) {
        hosts.forEach(add);
      }
    }
    extraHosts.forEach(add);
    return rankHosts(all, nodes: nodes);
  }

  /// 统计某档位在候选表中的数量，供上层在首选档位内挑选/测算。
  static int countTier(
    Iterable<String> hosts,
    DirectedTier tier, {
    Map<String, List<String>>? nodes,
  }) => hosts.where((host) => tierOf(host, nodes: nodes) == tier).length;
}
