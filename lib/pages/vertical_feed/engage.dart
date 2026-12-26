import 'dart:async';

import 'package:PiliPlus/http/loading_state.dart';
import 'package:PiliPlus/http/video.dart';
import 'package:PiliPlus/models_new/fav/fav_folder/data.dart';
import 'package:PiliPlus/pages/common/common_intro_controller.dart';
import 'package:PiliPlus/pages/video/introduction/ugc/widgets/triple_mixin.dart';
import 'package:PiliPlus/pages/vertical_feed/models/feed_video.dart';
import 'package:PiliPlus/utils/accounts.dart';
import 'package:PiliPlus/utils/global_data.dart';
import 'package:PiliPlus/utils/id_utils.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 竖屏流的互动控制器：投币、收藏、点赞全部复用横屏视频页那一套
/// [TripleMixin] + [FavMixin]，弹出的自然就是同一个 [PayCoinsPage]
/// 和 [FavPanel]，不再靠跳回视频页凑数。
///
/// 状态跟着当前这一条走：切页时 [bind] 一次，投币/收藏数量就地回填到
/// [FeedVideo] 上，列表刷新由 [onChanged] 通知外面。
///
/// 所有异步回调都只改发起请求时那一条 [FeedVideo] 的模型字段；
/// 只有它仍是当前台前的这一条时才同步共享的 Rx，避免「投币/点赞请求
/// 还在路上用户已经滑走」时把上一条的状态串到下一条头上。
class FeedEngageController extends GetxController
    with GetSingleTickerProviderStateMixin, TripleMixin, FavMixin {
  /// 投币/收藏/点赞后让竖屏流刷新当前页（右侧栏文字要跟着变）
  void Function()? onChanged;

  FeedVideo? video;

  /// 本次收藏操作针对的是哪一条：FavMixin 回填计数时 `video` 可能已经切走
  FeedVideo? _favTarget;

  String? get bvid => video?.bvid;
  int? get aid => video?.aid;

  /// 切到某一条时同步互动状态，并丢掉上一条的收藏夹缓存
  void bind(FeedVideo? value) {
    if (identical(video, value)) return;
    // 先把当前这条的互动状态落回模型，切回来时还是原样
    final prev = video;
    if (prev != null) {
      prev
        ..liked = hasLike.value
        ..coinNum = coinNum.value.toInt()
        ..hasFav = hasFav.value;
    }
    video = value;
    hasLike.value = value?.liked ?? false;
    coinNum.value = value?.coinNum ?? 0;
    hasFav.value = value?.hasFav ?? false;
    favIds = null;
    quickFavId = null;
    favFolderData.value = FavFolderData();
  }

  @override
  bool get isLogin => Accounts.main.isLogin;

  @override
  int get copyright => video?.copyright ?? 1;

  @override
  (Object, int) get getFavRidType => (aid!, 2);

  @override
  void showFavBottomSheet(BuildContext context, {bool isLongPress = false}) {
    _favTarget = video;
    super.showFavBottomSheet(context, isLongPress: isLongPress);
  }

  @override
  void updateFavCount(int count) {
    final target = _favTarget ?? video;
    if (target == null) return;
    target.favCount += count;
    // FavMixin 紧接着会改共享的 hasFav；请求期间切走的话按当前这条回填回来
    if (!identical(target, video)) {
      scheduleMicrotask(() {
        final cur = video;
        if (cur != null) hasFav.value = cur.hasFav;
      });
    }
    onChanged?.call();
  }

  /// 投币：接口与回填逻辑和横屏视频页保持同一套
  @override
  Future<void> onPayCoin(int coin, bool coinWithLike) async {
    final video = this.video;
    final bvid = video?.bvid;
    if (video == null || bvid == null) return;
    final res = await VideoHttp.coinVideo(
      aid: IdUtils.bv2av(bvid),
      multiply: coin,
      selectLike: coinWithLike ? 1 : 0,
      referer: 'https://www.bilibili.com/video/$bvid',
    );
    if (res.isSuccess) {
      SmartDialog.showToast('投币成功');
      video
        ..coinNum += coin
        ..addCoinCount(coin);
      GlobalData().afterCoin(coin);
      if (coinWithLike && !video.liked) {
        video.liked = true;
        video.likeCount = (video.likeCount ?? 0) + 1;
      }
      if (identical(video, this.video)) {
        coinNum.value = video.coinNum;
        hasLike.value = video.liked;
      }
      onChanged?.call();
    } else {
      res.toast();
    }
  }

  @override
  Future<void> actionTriple() async {
    final video = this.video;
    final bvid = video?.bvid;
    if (video == null || bvid == null) return;
    if (!isLogin) {
      SmartDialog.showToast('账号未登录');
      return;
    }
    if (video.liked && video.coinNum != 0 && video.hasFav) {
      SmartDialog.showToast('已三连');
      return;
    }
    final res = await VideoHttp.ugcTriple(bvid: bvid);
    if (res case Success(:final response)) {
      if (response.like == true && !video.liked) {
        video.liked = true;
        video.likeCount = (video.likeCount ?? 0) + 1;
      }
      if (response.coin == true && video.coinNum == 0) {
        video
          ..coinNum = 2
          ..addCoinCount(2);
        GlobalData().afterCoin(2);
      }
      if (response.fav == true && !video.hasFav) {
        video
          ..hasFav = true
          ..favCount += 1;
      }
      if (identical(video, this.video)) {
        hasLike.value = video.liked;
        coinNum.value = video.coinNum;
        hasFav.value = video.hasFav;
      }
      onChanged?.call();
    } else {
      res.toast();
    }
  }

  @override
  Future<void> actionLikeVideo() async {
    final video = this.video;
    final bvid = video?.bvid;
    if (video == null || bvid == null) return;
    if (!isLogin) {
      SmartDialog.showToast('账号未登录');
      return;
    }
    final newVal = !video.liked;
    final res = await VideoHttp.likeVideo(bvid: bvid, type: newVal);
    if (res case Success(:final response)) {
      SmartDialog.showToast(newVal ? response : '取消赞');
      video.liked = newVal;
      final likeCount = (video.likeCount ?? 0) + (newVal ? 1 : -1);
      video.likeCount = likeCount < 0 ? 0 : likeCount;
      if (identical(video, this.video)) hasLike.value = newVal;
      onChanged?.call();
    } else {
      res.toast();
    }
  }
}
