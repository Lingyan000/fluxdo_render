import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../config/render_theme.dart';

const contentHandleSize = 22.0;
final contentSelectionControls = _ContentControls(inline: false);
final inlineSelectionControls = _ContentControls(inline: true);

TextSelectionControls contentHandlesFor(TargetPlatform platform) =>
    platform == TargetPlatform.iOS
    ? inlineSelectionControls
    : contentSelectionControls;

/// 所有锚点都以行底为基准。命中范围由外层选区手势负责。
class _ContentControls extends TextSelectionControls
    with TextSelectionHandleControls {
  _ContentControls({required this.inline});
  final bool inline;
  static const _knob = 12.0;
  static const _overlap = 1.5;

  @override
  Size getHandleSize(double textLineHeight) => inline
      ? Size(_knob, textLineHeight + _knob - _overlap)
      : const Size.square(contentHandleSize);

  @override
  Offset getHandleAnchor(TextSelectionHandleType type, double textLineHeight) {
    if (inline) {
      final excess = _knob - _overlap;
      return Offset(
        _knob / 2,
        textLineHeight +
            switch (type) {
              TextSelectionHandleType.left => excess,
              TextSelectionHandleType.right => 0.0,
              TextSelectionHandleType.collapsed => excess / 2,
            },
      );
    }
    return switch (type) {
      TextSelectionHandleType.left => const Offset(contentHandleSize, 0),
      TextSelectionHandleType.right => Offset.zero,
      TextSelectionHandleType.collapsed => const Offset(
        contentHandleSize / 2,
        -contentHandleSize / 2 * (math.sqrt2 - 1),
      ),
    };
  }

  @override
  Widget buildHandle(
    BuildContext context,
    TextSelectionHandleType type,
    double textLineHeight, [
    VoidCallback? onTap,
  ]) {
    final size = getHandleSize(textLineHeight);
    // 行内光标由 EditableText 自己绘制。空手柄保留框架的拖动热区。
    if (inline && type == TextSelectionHandleType.collapsed) {
      return SizedBox.fromSize(size: size);
    }
    final color =
        DefaultSelectionStyle.of(context).cursorColor ??
        RenderTheme.of(context).colorScheme.primary;
    final left = type == TextSelectionHandleType.left;
    Widget marker;
    if (inline) {
      final edge = left ? Alignment.topCenter : Alignment.bottomCenter;
      marker = Stack(
        fit: StackFit.expand,
        children: [
          Center(
            child: ColoredBox(
              color: color,
              child: SizedBox(width: 2, height: size.height - _knob / 2),
            ),
          ),
          Align(
            alignment: edge,
            child: DecoratedBox(
              decoration: BoxDecoration(color: color, shape: BoxShape.circle),
              child: const SizedBox.square(dimension: _knob),
            ),
          ),
        ],
      );
    } else {
      const round = Radius.circular(contentHandleSize / 2);
      marker = DecoratedBox(
        decoration: BoxDecoration(
          color: color,
          borderRadius: BorderRadius.only(
            topLeft: left ? round : Radius.zero,
            topRight: left ? Radius.zero : round,
            bottomRight: round,
            bottomLeft: round,
          ),
        ),
      );
      // 将右手柄的尖端转到正上方，和光标下端对齐，外层拖动热区保持不变。
      if (type == TextSelectionHandleType.collapsed) {
        marker = Transform.rotate(angle: math.pi / 4, child: marker);
      }
    }
    final handle = SizedBox.fromSize(size: size, child: marker);
    return onTap == null
        ? handle
        : GestureDetector(onTap: onTap, child: handle);
  }
}
