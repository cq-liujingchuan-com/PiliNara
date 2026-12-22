import 'dart:io' show Platform;

import 'package:collection/collection.dart';
import 'package:PiliPlus/build_config.dart';
import 'package:PiliPlus/common/constants.dart';
import 'package:PiliPlus/http/init.dart';
import 'package:PiliPlus/utils/page_utils.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:PiliPlus/utils/update_downloader.dart';
import 'package:PiliPlus/utils/update_mirror.dart';
import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:material_ui/material_ui.dart';

abstract final class Update {
  // 检查更新
  static Future<void> checkUpdate([bool isAuto = true]) async {
    if (kDebugMode) return;
    // 手动检查时网络慢、要等直连和镜像逐个超时，先给个转圈，别让按钮像没反应。
    // 自动检查是延迟到启动后发起的，此时用户可能已经打开了别的弹窗，
    // 不能无条件 dismiss，否则会把用户正在看的界面关掉。
    if (!isAuto) {
      SmartDialog.dismiss();
      SmartDialog.showLoading(msg: '检查更新中');
    }
    try {
      // 直连优先、镜像兜底，见 UpdateMirror
      final res = await UpdateMirror.getReleases();
      if (!isAuto) await SmartDialog.dismiss();
      if (res.data is Map || res.data.isEmpty) {
        if (!isAuto) {
          SmartDialog.showToast('检查更新失败，GitHub接口未返回数据，请检查网络');
        }
        return;
      }
      final bool includePreRelease = Pref.preReleaseUpdate;
      final data = (res.data as List).firstWhere(
        (e) => includePreRelease || e['prerelease'] != true,
        orElse: () => null,
      );
      if (data == null) {
        if (!isAuto) {
          SmartDialog.showToast('已是最新版本');
        }
        return;
      }
      if (!_hasUpdate(data)) {
        if (!isAuto) {
          SmartDialog.showToast('已是最新版本');
        }
      } else if (isAuto && Pref.skipVersion == data['tag_name']) {
        // 用户已选择跳过此版本，静默忽略
      } else {
        Map<String, dynamic>? bestAsset;
        if (Platform.isAndroid || Platform.isIOS) {
          bestAsset = await _findBestAsset(data);
        }
        SmartDialog.show(
          animationType: SmartAnimationType.centerFade_otherSlide,
          builder: (context) {
            final colorScheme = ColorScheme.of(context);
            Widget downloadBtn(
              String text, {
              String? ext,
              String? url,
              String? name,
            }) => TextButton(
              onPressed: () => onDownload(data, ext: ext, url: url, name: name),
              child: Text(text),
            );
            return AlertDialog(
              title: const Text('🎉 发现新版本 '),
              content: SizedBox(
                height: 280,
                child: SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '${data['tag_name']}',
                        style: const TextStyle(fontSize: 20),
                      ),
                      const SizedBox(height: 8),
                      Text('${data['body']}'),
                      TextButton(
                        onPressed: () => PageUtils.launchURL(
                          '${Constants.selfRepoUrl}/commits/main',
                        ),
                        child: Text(
                          "点此查看完整更新(即commit)内容",
                          style: TextStyle(color: colorScheme.primary),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              actions: [
                if (isAuto)
                  TextButton(
                    onPressed: () {
                      SmartDialog.dismiss();
                      GStorage.setting.put(
                        SettingBoxKey.skipVersion,
                        data['tag_name'],
                      );
                    },
                    child: Text(
                      '不再提醒',
                      style: TextStyle(color: colorScheme.outline),
                    ),
                  ),
                TextButton(
                  onPressed: SmartDialog.dismiss,
                  child: Text(
                    '取消',
                    style: TextStyle(color: colorScheme.outline),
                  ),
                ),
                if (Platform.isWindows) ...[
                  downloadBtn('zip', ext: 'zip'),
                  downloadBtn('exe', ext: 'exe'),
                ] else if (Platform.isLinux) ...[
                  downloadBtn('rpm', ext: 'rpm'),
                  downloadBtn('deb', ext: 'deb'),
                  downloadBtn('targz', ext: 'tar.gz'),
                ] else if (bestAsset != null)
                  downloadBtn(
                    Platform.isIOS
                        ? '下载 IPA (${bestAsset['name']})'
                        : '下载 APK (${bestAsset['name']})',
                    url: bestAsset['browser_download_url'],
                    name: bestAsset['name']?.toString(),
                  )
                else
                  downloadBtn('Github'),
              ],
            );
          },
        );
      }
    } catch (e) {
      if (!isAuto) {
        await SmartDialog.dismiss();
        if (kDebugMode) debugPrint('failed to check update: $e');
        // getReleases 全部线路失败会抛异常；以前这里静默吞掉，手动点检查更新
        // 遇到断网/镜像全挂时界面毫无反应，用户只会以为按钮坏了
        SmartDialog.showToast(
          Request.proxyConfig == null
              ? '检查更新失败，请检查网络，或到「设置 → 更多设置 → 设置代理」配置代理后重试'
              : '检查更新失败，请检查网络或代理后重试',
        );
      } else if (kDebugMode) {
        debugPrint('failed to check update: $e');
      }
    }
  }

  /// 是否有新版本：优先按版本号比较（release 的 tag_name 对 pubspec 的 version）。
  /// 不能拿 release 的 created_at 跟构建时间比：release 总是在安装包构建完成
  /// 之后才创建，等于装了最新版也永远提示「发现新版本」。
  /// 版本号解析不出来（如本地构建的 SNAPSHOT）才退回构建时间兜底。
  static bool _hasUpdate(Map data) {
    final latest = _parseVersion(data['tag_name']?.toString());
    final current = _parseVersion(BuildConfig.versionName);
    if (latest != null && current != null) {
      return _compareVersion(latest, current) > 0;
    }
    final createdAt = DateTime.tryParse('${data['created_at']}');
    if (createdAt == null) return false;
    return BuildConfig.buildTime < createdAt.millisecondsSinceEpoch ~/ 1000;
  }

  /// 'v2.3.3' / '2.3.3' / '2.3.3-beta.1' → [2, 3, 3]；解析失败返回 null
  static List<int>? _parseVersion(String? raw) {
    if (raw == null) return null;
    final match = RegExp(r'(\d+)(?:\.(\d+))?(?:\.(\d+))?').firstMatch(raw);
    if (match == null) return null;
    return [
      int.parse(match.group(1)!),
      int.tryParse(match.group(2) ?? '') ?? 0,
      int.tryParse(match.group(3) ?? '') ?? 0,
    ];
  }

  /// a 比 b 新返回正数，相同返回 0
  static int _compareVersion(List<int> a, List<int> b) {
    for (var i = 0; i < 3; i++) {
      final diff = a[i] - b[i];
      if (diff != 0) return diff;
    }
    return 0;
  }

  // 下载适用于当前系统的安装包
  static Future<void> onDownload(
    Map data, {
    String? ext,
    String? url,
    String? name,
  }) async {
    SmartDialog.dismiss();
    if (url != null) {
      await _handleAsset(url, name);
      return;
    }
    try {
      Future<void> download(String plat) async {
        final assets = data['assets'];
        if (assets is List && assets.isNotEmpty) {
          for (final i in assets) {
            if (i is! Map) continue;
            final String assetName = '${i['name'] ?? ''}';
            if (assetName.contains(plat) &&
                (ext == null || ext.isEmpty ? true : assetName.endsWith(ext))) {
              await _handleAsset('${i['browser_download_url']}', assetName);
              return;
            }
          }
          throw UnsupportedError('platform not found: $plat');
        }
      }

      if (Platform.isAndroid) {
        // 获取设备信息
        AndroidDeviceInfo androidInfo = await DeviceInfoPlugin().androidInfo;
        // [arm64-v8a]
        await download(androidInfo.supportedAbis.first);
      } else {
        await download(Platform.operatingSystem);
      }
    } catch (e) {
      if (kDebugMode) debugPrint('download error: $e');
      PageUtils.launchURL('${Constants.selfRepoUrl}/releases');
    }
  }

  /// iOS 上系统浏览器下载 ipa 只会静默存进「文件」App，应用里看不到进度，
  /// 也不知道存到哪、怎么装；Gnoix 沙盒里外部打开甚至毫无反应。
  /// 所以 iOS 改走应用内下载 + 保存位置提示 + 分享面板安装。
  static Future<void> _handleAsset(String url, String? name) async {
    if (Platform.isIOS) {
      String fallbackName = 'PiliNara_update.ipa';
      try {
        final last = Uri.parse(url).pathSegments.last;
        if (last.isNotEmpty) fallbackName = last;
      } catch (_) {}
      await UpdateDownloader.start(
        url: url,
        fileName: name ?? fallbackName,
      );
      return;
    }
    await _openAsset(url);
  }

  /// 附件先探一遍线路：直连 release 附件在国内常常只有几十 KB/s，
  /// 镜像通了就换成镜像地址，全不通才用原始 GitHub 地址。
  static Future<void> _openAsset(String url) async {
    SmartDialog.showToast('正在检测下载线路…');
    final real = await UpdateMirror.pickAsset(url);
    if (kDebugMode) debugPrint('download: $real');
    await PageUtils.launchURL(real);
  }

  static Future<Map<String, dynamic>?> _findBestAsset(Map data) async {
    final assets = data['assets'];
    if (assets is! List || assets.isEmpty) return null;

    if (Platform.isIOS) {
      // iOS 侧载包由 CI 以 .ipa 附件发布
      return assets.firstWhereOrNull(
        (e) => e is Map && e['name'].toString().toLowerCase().endsWith('.ipa'),
      );
    }

    if (Platform.isAndroid) {
      final AndroidDeviceInfo androidInfo =
          await DeviceInfoPlugin().androidInfo;
      final List<String> abis = androidInfo.supportedAbis;
      for (final String abi in abis) {
        final asset = assets.firstWhereOrNull(
          (e) =>
              e is Map &&
              e['name'].toString().toLowerCase().contains(abi.toLowerCase()),
        );
        if (asset != null) return asset;
      }
      // fallback to universal if available
      return assets.firstWhereOrNull(
        (e) =>
            e is Map &&
            e['name'].toString().toLowerCase().contains('universal'),
      );
    }
    return null;
  }
}
