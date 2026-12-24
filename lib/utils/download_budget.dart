/// 一组下载共享的字节预算。
///
/// 测速的 `maxBytes` 只限制单条请求；一轮选路会同时发出许多条请求。
/// 这里按实际从网络收到的字节统一记账，预算耗尽后所有并发请求一起停，
/// 不再开始新的请求，避免异常重试或触发风暴把流量放大到 GB 级。
class DownloadBudget {
  DownloadBudget(this.limitBytes)
      : assert(limitBytes > 0),
        usedBytes = 0;

  /// 允许从网络读取的字节总数。
  final int limitBytes;

  /// 已收到的字节数；同一预算对象被多个测速器共享时是合计值。
  int usedBytes;

  bool get exhausted => usedBytes >= limitBytes;
  int get remainingBytes => limitBytes - usedBytes;

  /// 记入刚从网络读到的 [bytes]。超出预算时返回 false（已读的这一块也记账）。
  bool consume(int bytes) {
    if (bytes <= 0) return !exhausted;
    if (bytes > remainingBytes) {
      usedBytes = limitBytes;
      return false;
    }
    usedBytes += bytes;
    return true;
  }
}
