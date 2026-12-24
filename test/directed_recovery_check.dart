// 纯 Dart 检查，不依赖 Flutter 绑定：
// dart test/directed_recovery_check.dart
import '../lib/utils/directed_cdn.dart';

void check(bool condition, String message) {
  if (!condition) throw StateError(message);
}

void main() {
  const ali = 'upos-sz-mirrorali.bilivideo.com';
  check(DirectedCdn.fallbackMirror == ali, '兜底镜像应保持 ali');
  check(DirectedCdn.recoveryMirrors.toSet().length == DirectedCdn.recoveryMirrors.length, '备选不能重复');
  check(!DirectedCdn.recoveryMirrors.contains(ali), '备选不能再包含刚失败的 ali');
  for (final host in DirectedCdn.recoveryMirrors) {
    check(DirectedCdn.isOfficialMirror(host), '备选必须是官方镜像: $host');
  }

  // 线上 #3/#4：服务端候选没有官方镜像，实际视频/音频都改写到 ali 后 403。
  final smoke = DirectedCdn.recoveryHostsFor(
    const [
      'https://xy223x247x68x138xy.mcdn.bilivideo.cn/upgcxcode/a.m4s',
      'https://b-baaa9i31dolg49uwpj3u2qiz4d.edge.mountaintoys.cn:8080/upgcxcode/a.m4s',
    ],
    exclude: const [ali, ali],
  );
  check(smoke.first == 'upos-sz-mirrorhwo1.bilivideo.com', 'ali 失败后应换到另一家官方镜像');
  check(smoke.toSet().length == smoke.length, '换线候选不能重复');
  check(!smoke.contains(ali), '失败主机不能再被选回');
  check(smoke.every(DirectedCdn.isOfficialMirror), '换线候选必须全为官方镜像');

  // 优先使用服务端实际下发的其他官方地址，再补备选表，大小写与重复去重。
  final mixed = DirectedCdn.recoveryHostsFor(
    const [
      'https://UPOS-SZ-MIRRORCOSO1.bilivideo.com/upgcxcode/a.m4s',
      'https://upos-sz-mirrorhwo1.bilivideo.com/upgcxcode/a.m4s',
      'https://b-baaa9i31dolg49uwpj3u2qiz4d.edge.mountaintoys.cn:8080/upgcxcode/a.m4s',
      'https://upos-sz-mirrorcoso1.bilivideo.com/upgcxcode/b.m4s',
    ],
    exclude: const ['upos-sz-mirrorali.bilivideo.com', 'https://upos-sz-mirrorcoso1.bilivideo.com/upgcxcode/x'],
  );
  check(mixed.first == 'upos-sz-mirrorhwo1.bilivideo.com', '首选服务端下发的其他官方地址');
  check(!mixed.contains('upos-sz-mirrorcoso1.bilivideo.com'), '排除主机不进入候选');
  check(mixed.toSet().length == mixed.length, '去重后不应有重复');
  check(mixed.length == DirectedCdn.recoveryMirrors.length - 1, '补足其余备选且不重复');

  // 排除所有官方镜像时返回空，由调用方停止而不是原地重开。
  final none = DirectedCdn.recoveryHostsFor(const [], exclude: DirectedCdn.officialMirrors);
  check(none.isEmpty, '没有可换的官方主机应返回空');
  print('PASS directed recovery check: ${smoke.length} fallback hosts');
}
