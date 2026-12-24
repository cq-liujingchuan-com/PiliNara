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

  // 线上第二份日志：原始候选全为 PCDN；四个官方镜像都 403 后，原样回退候选。
  const rawVideo = [
    'http://xy118x212x136x254xy.mcdn.bilivideo.cn:8080/upgcxcode/v.m4s?token=a%2Fb&x=1',
    'https://r6iv589a.edge.mountaintoys.cn:8443/upgcxcode/v.m4s?token=v2',
    'https://b-baaa93cg2y85fbm6d2wwavz6ydx6f.edge.mountaintoys.cn/upgcxcode/v.m4s?token=v3',
  ];
  const rawAudio = [
    'http://xy58x19x174x154xy.mcdn.bilivideo.cn:8080/upgcxcode/a.m4s?token=a%2Fb&x=1',
    'https://r6iv589a.edge.mountaintoys.cn:8443/upgcxcode/a.m4s?token=a2',
    'https://v9e169o.edge.mountaintoys.cn/upgcxcode/a.m4s?token=a3',
  ];
  final originals = DirectedCdn.originalPlaybackSources(
    videoUrls: rawVideo,
    audioUrls: rawAudio,
    exclude: const [ali, 'upos-sz-mirrorhwo1.bilivideo.com', 'upos-sz-mirrorcoso1.bilivideo.com', 'upos-sz-mirror08c.bilivideo.com'],
  );
  check(originals.length == 3, '三个原始视频/音频候选应成对保留');
  check(originals.first.video == rawVideo.first, '视频原串必须逐字符保留，不改协议、端口、查询串');
  check(originals.first.audio == rawAudio.first, '音频原串必须逐字符保留');
  check(originals.every((p) => p.video.contains('/upgcxcode/') && p.audio!.contains('/upgcxcode/')), '不能改写原始候选');
  check(originals.every((p) => !DirectedCdn.isOfficialMirror(Uri.parse(p.video).host)), 'PCDN 回退不是官方镜像换线');
  check(originals[1].video == rawVideo[1] && originals[1].audio == rawAudio[1], '顺序应按服务端原始候选配对');

  // 已实际失败的主机不能再作为保底；其他 PCDN 原始主机仍可回退。
  final partial = DirectedCdn.originalPlaybackSources(
    videoUrls: rawVideo,
    audioUrls: rawAudio,
    exclude: const ['r6iv589a.edge.mountaintoys.cn'],
  );
  check(partial.length == 2, '按主机名排除已尝试的原始候选');
  check(partial.first.video == rawVideo[0] && partial.first.audio == rawAudio[0], '首组不受排除影响');
  check(partial[1].video == rawVideo[2] && partial[1].audio == rawAudio[2], '两组都含失败主机时应整组跳过');

  final noAudio = DirectedCdn.originalPlaybackSources(videoUrls: rawVideo.take(1));
  check(noAudio.length == 1 && noAudio.first.audio == null && noAudio.first.video == rawVideo.first, '没有独立音频时保留原视频，不伪造音频');
  final missingAudio = DirectedCdn.originalPlaybackSources(videoUrls: rawVideo, audioUrls: const []);
  check(missingAudio.length == 3 && missingAudio.every((p) => p.audio == null), '空音频列表按视频点播处理');
  final blockedAudio = DirectedCdn.originalPlaybackSources(videoUrls: rawVideo, audioUrls: rawAudio, exclude: const ['r6iv589a.edge.mountaintoys.cn', 'xy58x19x174x154xy.mcdn.bilivideo.cn', 'v9e169o.edge.mountaintoys.cn']);
  check(blockedAudio.isEmpty, '需要音频却无可用原始音频时不能返回半边方案');
  final noneOriginal = DirectedCdn.originalPlaybackSources(videoUrls: rawVideo, audioUrls: rawAudio, exclude: [...rawVideo.map(Uri.parse).map((u) => u.host), ...rawAudio.map(Uri.parse).map((u) => u.host)]);
  check(noneOriginal.isEmpty, '全部原始主机都试过时返回空以便停止');
  final malformed = DirectedCdn.originalPlaybackSources(videoUrls: const ['not a url', 'ftp://host/a.m4s', 'https:///a.m4s']);
  check(malformed.isEmpty, '非 http(s) 或缺少主机的候选不进播放器');

  // 数量不等时循环配对并去重；一个视频两个音频可依次测试，但不能生成重复组。
  final uneven = DirectedCdn.originalPlaybackSources(videoUrls: rawVideo.take(1), audioUrls: rawAudio.take(2));
  check(uneven.length == 2, '不同长度应覆盖较长一侧');
  check(uneven[0].video == rawVideo[0] && uneven[1].video == rawVideo[0] && uneven[0].audio == rawAudio[0] && uneven[1].audio == rawAudio[1], '短侧循环时保持各自原串');
  final repeated = DirectedCdn.originalPlaybackSources(videoUrls: rawVideo.take(2), audioUrls: rawAudio.take(1));
  check(repeated.length == 2 && repeated[0].audio == rawAudio[0] && repeated[1].audio == rawAudio[0], '两个视频可复用唯一音频，仍需逐组测试');
  print('PASS directed recovery check: ${smoke.length} fallback hosts, ${originals.length} original pairs');
}
