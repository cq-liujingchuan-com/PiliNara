import 'package:PiliPlus/grpc/bilibili/main/community/reply/v1.pb.dart'
    show MainListReply;
import 'package:PiliPlus/grpc/reply.dart';
import 'package:PiliPlus/http/loading_state.dart';
import 'package:PiliPlus/pages/common/reply/fold/reply_fold_mixin.dart';
import 'package:PiliPlus/pages/common/reply/reply_controller.dart';
import 'package:get/get.dart';

class MainReplyController extends ReplyController<MainListReply>
    with BaseReplyFoldMixin<MainListReply>, ReplyFoldMixin {
  MainReplyController({int? oid, int? replyType, this.heroTag})
    : targetOid = oid,
      targetReplyType = replyType;

  /// 调用方直接指定评论目标时用（竖屏流的底部抽屉就复用本页）；
  /// 都为空时仍从 /mainReply 的路由参数取，原有用法不变。
  final int? targetOid;
  final int? targetReplyType;

  @override
  late final int oid;
  @override
  late final int replyType;
  final String? heroTag;

  @override
  int get sourceId => oid;

  @override
  void onInit() {
    super.onInit();
    final args = Get.arguments;
    final params = args is Map ? args : const <String, dynamic>{};
    oid = targetOid ?? params['oid'] as int? ?? 0;
    replyType = targetReplyType ?? params['replyType'] as int? ?? 1;

    queryData();
  }

  @override
  Future<LoadingState<MainListReply>> customGetData() => ReplyGrpc.mainList(
    type: replyType,
    oid: oid,
    mode: mode,
    offset: nextOffset,
  );
}
