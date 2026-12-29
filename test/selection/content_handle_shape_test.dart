import 'package:fluxdo_render/src/selection/content_selection_controls.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('插入点水滴尖端与行底对齐，选区两端保留方向，行内光标不重复绘制', (tester) async {
    const line = 24.0;
    final controls = contentHandlesFor(TargetPlatform.android);
    final size = controls.getHandleSize(line);
    for (final type in TextSelectionHandleType.values) {
      var taps = 0;
      await tester.pumpWidget(
        DefaultSelectionStyle(
          cursorColor: const Color(0xff3388ff),
          child: Center(
            child: Builder(
              builder: (context) =>
                  controls.buildHandle(context, type, line, () => taps++),
            ),
          ),
        ),
      );
      final marker = find.byType(DecoratedBox);
      final decoration =
          tester.widget<DecoratedBox>(marker).decoration as BoxDecoration;
      final radii = decoration.borderRadius! as BorderRadius;
      final left = type == TextSelectionHandleType.left;
      expect(left ? radii.topRight : radii.topLeft, Radius.zero);
      final box = tester.renderObject<RenderBox>(marker);
      final tip = box.localToGlobal(Offset(left ? size.width : 0, 0));
      final center = tester.getCenter(find.byType(GestureDetector));
      final expected =
          center -
          size.center(Offset.zero) +
          controls.getHandleAnchor(type, line);
      expect((tip - expected).distance, lessThan(.001));
      await tester.tapAt(center);
      expect(taps, 1);
    }
    await tester.pumpWidget(
      Builder(
        builder: (context) => contentHandlesFor(
          TargetPlatform.iOS,
        ).buildHandle(context, TextSelectionHandleType.collapsed, line),
      ),
    );
    expect(find.byType(DecoratedBox), findsNothing);
  });
}
