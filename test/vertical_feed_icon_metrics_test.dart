import 'package:PiliPlus/pages/vertical_feed/widgets/feed_icon_button.dart';
import 'package:PiliPlus/plugin/pl_player/models/fullscreen_layout.dart';
import 'package:PiliPlus/plugin/pl_player/widgets/player_control_face.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

Widget _host(Widget child) => MaterialApp(
  home: Scaffold(body: Center(child: child)),
);

Icon _icon(WidgetTester tester) =>
    tester.widget<Icon>(find.byType(Icon).last);

void main() {
  group('竖屏控制图标与横屏同一套尺寸', () {
    testWidgets('顶栏：42×34，返回 15，搜索/更多 19', (tester) async {
      await tester.pumpWidget(_host(FeedTopIconButton(
        icon: Icons.search,
        tooltip: '搜索',
        onTap: () {},
      )));
      expect(tester.getSize(find.byType(FeedTopIconButton)), const Size(42, 34));
      expect(_icon(tester).size, 19);

      await tester.pumpWidget(_host(FeedTopIconButton(
        icon: Icons.arrow_back,
        iconSize: 15,
        tooltip: '返回',
        onTap: () {},
      )));
      expect(_icon(tester).size, 15);
    });

    testWidgets('右侧栏：图标 18；有计数和无计数槽高都是 46', (tester) async {
      await tester.pumpWidget(_host(FeedRailIconButton(
        icon: Icons.star,
        onTap: () {},
      )));
      expect(tester.getSize(find.byType(FeedRailIconButton)), const Size(42, 46));
      expect(_icon(tester).size, 18);

      await tester.pumpWidget(_host(FeedRailIconButton(
        icon: Icons.thumb_up,
        label: '1.2万',
        onTap: () {},
      )));
      expect(tester.getSize(find.byType(FeedRailIconButton)), const Size(42, 46));
      expect(_icon(tester).size, 18);
      expect(find.text('1.2万'), findsOneWidget);
    });

    testWidgets('底部栏：42×30，普通 22，退出竖屏 24', (tester) async {
      await tester.pumpWidget(_host(FeedBottomIconButton(
        icon: Icons.picture_in_picture_alt_outlined,
        semanticLabel: '画中画',
        onTap: () {},
      )));
      expect(tester.getSize(find.byType(FeedBottomIconButton)), const Size(42, 30));
      expect(_icon(tester).size, 22);

      await tester.pumpWidget(_host(FeedBottomIconButton(
        icon: Icons.fullscreen_exit,
        iconSize: 24,
        semanticLabel: '退出竖屏',
        onTap: () {},
      )));
      expect(_icon(tester).size, 24);
    });
  });

  group('横屏控制面基准尺寸不被改漂', () {
    testWidgets('顶栏 42×34/19，操作 42×34/18，底部 42×30/22', (tester) async {
      await tester.pumpWidget(_host(const PlayerControlFace(
        control: PlayerLayoutControl.pin,
      )));
      expect(tester.getSize(find.byType(PlayerControlFace)), const Size(42, 34));
      expect(_icon(tester).size, 19);

      await tester.pumpWidget(_host(const PlayerControlFace(
        control: PlayerLayoutControl.like,
      )));
      expect(tester.getSize(find.byType(PlayerControlFace)), const Size(42, 34));
      expect(_icon(tester).size, 18);

      await tester.pumpWidget(_host(const PlayerControlFace(
        control: PlayerLayoutControl.viewPoints,
      )));
      expect(tester.getSize(find.byType(PlayerControlFace)), const Size(42, 30));
      expect(_icon(tester).size, 22);
    });
  });
}