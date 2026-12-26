import 'dart:async';
import 'dart:io';

import 'package:PiliPlus/http/browser_ua.dart';
import 'package:PiliPlus/http/init.dart';
import 'package:PiliPlus/utils/page_utils.dart';
import 'package:PiliPlus/utils/share_utils.dart';
import 'package:PiliPlus/utils/update_mirror.dart';
import 'package:PiliPlus/utils/utils.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart'
    show ValueNotifier, debugPrint, kDebugMode;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

/// 应用内下载更新安装包（iOS 侧载 ipa）。
///
/// 以前点「下载 IPA」只是把 GitHub 链接丢给系统浏览器：在 Gnoix 沙盒里
/// 外部打开经常没有任何反应；就算浏览器打开了，ipa 也只会静默存进
/// 「文件」App，应用里既看不到进度，也不知道存到哪，更不会引导安装。
/// 这里改成应用内流式下载：进度弹窗（阶段/百分比/速度/保存路径）→ 完成后
/// 弹出保存位置和「安装 / 用其他应用打开」（系统分享面板，交给 Feather、
/// ESign、SideStore 这类签名安装工具）。
abstract final class UpdateDownloader {
  static const _progressTag = 'update-download-progress';
  static const _resultTag = 'update-download-result';
  static const _errorTag = 'update-download-error';

  static bool _downloading = false;

  /// 开始下载并走完「下载 → 保存 → 引导安装」流程。
  ///
  /// [url] 为 Release 附件的原始 GitHub 下载地址；[fileName] 为附件名。
  static Future<void> start({
    required String url,
    required String fileName,
  }) async {
    if (_downloading) {
      SmartDialog.showToast('安装包正在下载中');
      return;
    }
    _downloading = true;
    final state = _DownloadState();
    try {
      // 关掉「发现新版本」弹窗，换成带进度的下载弹窗
      await SmartDialog.dismiss();
      final name = _safeName(fileName, url);
      final dir = Directory(
        path.join((await getApplicationDocumentsDirectory()).path, 'updates'),
      );
      if (!dir.existsSync()) {
        dir.createSync(recursive: true);
      }
      final targetPath = path.join(dir.path, name);

      SmartDialog.show(
        tag: _progressTag,
        clickMaskDismiss: false,
        backType: SmartBackType.block,
        maskColor: Colors.black.withValues(alpha: 0.35),
        builder: (_) => _ProgressDialog(
          state: state,
          fileName: name,
          targetPath: targetPath,
          onCancel: () => _cancel(state),
        ),
      );

      final result = await _download(state, url: url, targetPath: targetPath);
      await SmartDialog.dismiss(tag: _progressTag);
      if (result.cancelled) {
        SmartDialog.showToast('已取消下载');
        return;
      }
      if (result.error != null) {
        _showError(url: url, fileName: name, message: result.error!);
        return;
      }
      final file = File(targetPath);
      if (!file.existsSync()) {
        _showError(url: url, fileName: name, message: '下载完成但找不到文件');
        return;
      }
      final size = await file.length();
      // 下载成功后再清掉上一版安装包：下载失败/取消时保留旧包，避免白下
      await _cleanupOldFiles(dir, name);
      _showResult(filePath: targetPath, fileName: name, size: size);
    } catch (e) {
      await SmartDialog.dismiss(tag: _progressTag);
      if (kDebugMode) debugPrint('update download failed: $e');
      _showError(url: url, fileName: fileName, message: _describe(e));
    } finally {
      _downloading = false;
    }
  }

  static Future<void> _cleanupOldFiles(Directory dir, String keepName) async {
    try {
      await for (final entity in dir.list()) {
        if (entity is File && path.basename(entity.path) != keepName) {
          try {
            await entity.delete();
          } catch (_) {}
        }
      }
    } catch (_) {}
  }

  static void _cancel(_DownloadState state) {
    if (state.cancelled) return;
    state.cancelled = true;
    if (!state.cancelToken.isCancelled) {
      state.cancelToken.cancel('user cancelled');
    }
  }

  static Future<({bool cancelled, String? error})> _download(
    _DownloadState state, {
    required String url,
    required String targetPath,
  }) async {
    state.progress.value = const _DownloadProgress(phase: '正在检测下载线路…');
    final viaProxy = Request.proxyConfig != null;
    // 直连 release 附件在国内常常只有几十 KB/s：先探镜像，探到就走镜像，
    // 镜像下载失败再退回 GitHub 直连。开了代理则相反：优先经代理直连
    // GitHub（软件更新要走代理才能下），代理失败再退回镜像。
    final mirror = await UpdateMirror.pickAsset(url);
    if (state.cancelled) return (cancelled: true, error: null);
    // 首选探测通过/上次成功的镜像，其余镜像依次兜底，最后才回退 GitHub 直连；
    // 探测失败也保留镜像候选，不让一次探测抖动把大文件直接打回慢速直连。
    final sources = UpdateMirror.downloadSources(
      url,
      viaProxy: viaProxy,
      preferred: mirror,
    );
    String? lastError;
    for (final source in sources) {
      if (state.cancelled) return (cancelled: true, error: null);
      final fromMirror = source != url;
      state.progress.value = _DownloadProgress(
        phase: fromMirror
            ? '正在从镜像线路下载…'
            : viaProxy
            ? '正在通过代理从 GitHub 下载…'
            : '正在从 GitHub 下载…',
      );
      try {
        await _downloadFrom(state, source, targetPath);
        return (cancelled: false, error: null);
      } on _CancelledException {
        return (cancelled: true, error: null);
      } catch (e) {
        if (state.cancelled) return (cancelled: true, error: null);
        lastError = _describe(e);
        if (kDebugMode) debugPrint('update download failed from $source: $e');
        // 这条镜像刚失败：清掉缓存，下个版本重新探测，别一直认定它可用/不可用
        if (fromMirror) UpdateMirror.reset();
      }
    }
    return (cancelled: false, error: lastError ?? '下载失败');
  }

  static Future<void> _downloadFrom(
    _DownloadState state,
    String url,
    String targetPath,
  ) async {
    // 底层 dio 是 late final，先确保单例已经建过
    Request();
    final partFile = File('$targetPath.part');
    if (partFile.existsSync()) partFile.deleteSync();
    final sink = partFile.openWrite();
    var sinkClosed = false;
    Future<void> closeSink() async {
      if (sinkClosed) return;
      sinkClosed = true;
      try {
        await sink.close();
      } catch (_) {}
    }

    try {
      final res = await Request.http11Dio.get<ResponseBody>(
        url,
        cancelToken: state.cancelToken,
        options: Options(
          responseType: ResponseType.stream,
          followRedirects: true,
          connectTimeout: const Duration(seconds: 15),
          sendTimeout: const Duration(seconds: 15),
          receiveTimeout: const Duration(seconds: 30),
          validateStatus: (status) =>
              status != null && status >= 200 && status < 300,
          headers: {
            'user-agent': BrowserUa.mob,
            // 不让代理压缩，否则 content-length 与实际写入字节对不上
            'accept-encoding': 'identity',
          },
        ),
      );
      final body = res.data;
      if (body == null) {
        throw StateError('服务器没有返回内容');
      }
      final total = body.contentLength > 0 ? body.contentLength : -1;
      final stopwatch = Stopwatch()..start();
      var received = 0;
      var lastTick = 0;
      var magicChecked = false;
      final head = <int>[];

      await for (final chunk in body.stream) {
        if (state.cancelled) throw const _CancelledException();
        if (chunk.isEmpty) continue;
        if (!magicChecked) {
          head.addAll(chunk.take(4));
          if (head.length >= 2) {
            magicChecked = true;
            if (!_looksLikePackage(head)) {
              throw StateError('返回的不是安装包（可能被镜像换成了网页）');
            }
          }
        }
        sink.add(chunk);
        received += chunk.length;
        final now = stopwatch.elapsedMilliseconds;
        if (now - lastTick >= 150) {
          lastTick = now;
          _report(state, received, total, stopwatch);
        }
      }
      await closeSink();
      if (state.cancelled) throw const _CancelledException();
      if (!magicChecked || !_looksLikePackage(head)) {
        throw StateError('下载内容不是安装包');
      }
      if (received < 1024) {
        throw StateError('下载内容不完整（仅 $received 字节）');
      }
      final target = File(targetPath);
      if (target.existsSync()) target.deleteSync();
      await partFile.rename(targetPath);
      _report(state, received, total, stopwatch, done: true);
    } catch (e) {
      await closeSink();
      try {
        if (partFile.existsSync()) partFile.deleteSync();
      } catch (_) {}
      if (state.cancelled && e is! _CancelledException) {
        throw const _CancelledException();
      }
      rethrow;
    }
  }

  static void _report(
    _DownloadState state,
    int received,
    int total,
    Stopwatch stopwatch, {
    bool done = false,
  }) {
    final elapsed = stopwatch.elapsedMilliseconds;
    final speed = elapsed > 0 ? received * 1000 ~/ elapsed : 0;
    state.progress.value = state.progress.value.copyWith(
      received: received,
      total: total,
      speed: speed,
      phase: done ? '下载完成' : null,
    );
  }

  /// ipa / apk 都是 zip 容器：开头两字节必须是 PK
  static bool _looksLikePackage(List<int> head) {
    if (head.length < 2) return false;
    return head[0] == 0x50 && head[1] == 0x4B;
  }

  static String _safeName(String fileName, String url) {
    var name = fileName.trim();
    if (name.isEmpty) {
      try {
        name = Uri.parse(url).pathSegments.last;
      } catch (_) {}
    }
    name = path.basename(name.replaceAll('\\', '/'));
    if (name.isEmpty || name == '.' || name == '..') {
      name = 'PiliNara_update.ipa';
    }
    return name;
  }

  static String _describe(Object e) {
    if (e is DioException) {
      final status = e.response?.statusCode;
      if (status != null) return '下载失败（HTTP $status）';
      return switch (e.type) {
        DioExceptionType.connectionTimeout ||
        DioExceptionType.sendTimeout ||
        DioExceptionType.receiveTimeout => '下载超时，请检查网络后重试',
        DioExceptionType.connectionError => '网络连接失败，请检查网络后重试',
        DioExceptionType.cancel => '已取消下载',
        _ => e.message ?? '下载失败',
      };
    }
    if (e is StateError) return e.message;
    return e.toString();
  }

  static String _formatSize(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';
  }

  static Future<void> _shareFile(String filePath, String fileName) async {
    try {
      await SharePlus.instance.share(
        ShareParams(
          files: [
            XFile(
              filePath,
              name: fileName,
              mimeType: 'application/octet-stream',
            ),
          ],
          sharePositionOrigin: await ShareUtils.sharePositionOrigin,
        ),
      );
    } catch (e) {
      SmartDialog.showToast('无法打开分享面板：$e');
    }
  }

  static void _showResult({
    required String filePath,
    required String fileName,
    required int size,
  }) {
    SmartDialog.show(
      tag: _resultTag,
      builder: (context) {
        final theme = Theme.of(context);
        final noteStyle = TextStyle(
          fontSize: 12,
          color: theme.colorScheme.onSurfaceVariant,
        );
        return AlertDialog(
          title: const Text('安装包下载完成'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  fileName,
                  style: const TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w500,
                  ),
                ),
                const SizedBox(height: 6),
                Text('大小：${_formatSize(size)}', style: noteStyle),
                const SizedBox(height: 12),
                Text('保存位置：', style: noteStyle),
                const SizedBox(height: 4),
                SelectableText(
                  filePath,
                  style: TextStyle(
                    fontSize: 12,
                    color: theme.colorScheme.onSurface,
                  ),
                ),
                const SizedBox(height: 12),
                Text(
                  '点「安装 / 用其他应用打开」，在系统分享面板里选择签名安装工具'
                  '（Feather、ESign、SideStore 等）即可安装；也可以选「存储到文件」'
                  '保存到系统「文件」App。',
                  style: noteStyle,
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => SmartDialog.dismiss(tag: _resultTag),
              child: Text(
                '关闭',
                style: TextStyle(color: theme.colorScheme.outline),
              ),
            ),
            TextButton(
              onPressed: () => Utils.copyText(filePath),
              child: const Text('复制路径'),
            ),
            FilledButton(
              onPressed: () => _shareFile(filePath, fileName),
              child: const Text('安装 / 用其他应用打开'),
            ),
          ],
        );
      },
    );
  }

  static void _showError({
    required String url,
    required String fileName,
    required String message,
  }) {
    SmartDialog.show(
      tag: _errorTag,
      builder: (context) {
        final theme = Theme.of(context);
        return AlertDialog(
          title: const Text('下载失败'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(message),
              const SizedBox(height: 8),
              Text(
                Request.proxyConfig == null
                    ? '可以重试；GitHub 直连不畅时，可在「设置 → 更多设置 → 设置代理」'
                          '填写代理并开启后再试，也可以用浏览器打开原始链接手动下载。'
                    : '可以重试，或检查代理是否可用；也可以用浏览器打开原始链接手动下载。',
                style: TextStyle(
                  fontSize: 12,
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () {
                SmartDialog.dismiss(tag: _errorTag);
                PageUtils.launchURL(url);
              },
              child: Text(
                '用浏览器打开',
                style: TextStyle(color: theme.colorScheme.primary),
              ),
            ),
            TextButton(
              onPressed: () {
                SmartDialog.dismiss(tag: _errorTag);
                unawaited(start(url: url, fileName: fileName));
              },
              child: const Text('重试'),
            ),
            TextButton(
              onPressed: () => SmartDialog.dismiss(tag: _errorTag),
              child: Text(
                '关闭',
                style: TextStyle(color: theme.colorScheme.outline),
              ),
            ),
          ],
        );
      },
    );
  }
}

class _CancelledException implements Exception {
  const _CancelledException();
}

class _DownloadState {
  final progress = ValueNotifier<_DownloadProgress>(const _DownloadProgress());
  final cancelToken = CancelToken();
  bool cancelled = false;
}

class _DownloadProgress {
  const _DownloadProgress({
    this.phase = '正在检测下载线路…',
    this.received = 0,
    this.total = -1,
    this.speed = 0,
  });

  final String phase;
  final int received;
  final int total;
  final int speed;

  _DownloadProgress copyWith({
    String? phase,
    int? received,
    int? total,
    int? speed,
  }) {
    return _DownloadProgress(
      phase: phase ?? this.phase,
      received: received ?? this.received,
      total: total ?? this.total,
      speed: speed ?? this.speed,
    );
  }
}

class _ProgressDialog extends StatelessWidget {
  const _ProgressDialog({
    required this.state,
    required this.fileName,
    required this.targetPath,
    required this.onCancel,
  });

  final _DownloadState state;
  final String fileName;
  final String targetPath;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AlertDialog(
      title: const Text('正在下载安装包'),
      content: SizedBox(
        width: 320,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              fileName,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w500),
            ),
            const SizedBox(height: 14),
            ValueListenableBuilder<_DownloadProgress>(
              valueListenable: state.progress,
              builder: (_, p, _) {
                final hasTotal = p.total > 0;
                final ratio = hasTotal
                    ? (p.received / p.total).clamp(0.0, 1.0).toDouble()
                    : null;
                final phase = StringBuffer(p.phase);
                if (hasTotal) {
                  phase.write(' ${(ratio! * 100).toStringAsFixed(0)}%');
                }
                final detail = StringBuffer();
                if (p.received > 0) {
                  detail.write(UpdateDownloader._formatSize(p.received));
                  if (hasTotal) {
                    detail.write(' / ${UpdateDownloader._formatSize(p.total)}');
                  }
                  if (p.speed > 0) {
                    detail.write(
                      ' · ${UpdateDownloader._formatSize(p.speed)}/s',
                    );
                  }
                }
                return Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    ClipRRect(
                      borderRadius: BorderRadius.circular(4),
                      child: LinearProgressIndicator(
                        value: ratio,
                        minHeight: 6,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      phase.toString(),
                      style: TextStyle(
                        fontSize: 13,
                        color: theme.colorScheme.onSurface,
                      ),
                    ),
                    if (detail.isNotEmpty) ...[
                      const SizedBox(height: 4),
                      Text(
                        detail.toString(),
                        style: TextStyle(
                          fontSize: 12,
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ],
                );
              },
            ),
            const SizedBox(height: 12),
            Text(
              '保存到：$targetPath',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 11, color: theme.colorScheme.outline),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: onCancel,
          child: Text(
            '取消下载',
            style: TextStyle(color: theme.colorScheme.outline),
          ),
        ),
      ],
    );
  }
}
