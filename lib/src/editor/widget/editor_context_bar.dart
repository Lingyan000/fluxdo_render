/// 编辑器移动端上下文动作条(复制/剪切/粘贴/全选)。
///
/// 复用阅读选区的菜单和安全区约束。滚动时只补偿定位变化。
/// 与选区手柄配套(拖手柄时上层 hide,松手 show);定位 clamp 进
/// 键盘上方安全区。
library;

import 'dart:math' as math;

import '../../config/content_controls.dart';
import '../../config/render_theme.dart';
import '../../selection/cupertino_selection_toolbar.dart';
import '../../selection/material_selection_toolbar.dart';
import 'package:flutter/widgets.dart';

class EditorContextBar {
  EditorContextBar({required this.context, this.tapRegionGroupId});

  final BuildContext context;

  /// 与编辑器选区层同 groupId:点条不触发 onTapOutside 清选区。
  final Object? tapRegionGroupId;

  static const double _barHeight = 44;

  OverlayEntry? _entry;
  Rect? _anchorGlobal;
  double _yComp = 0;
  List<ContextMenuButtonItem> _items = const [];

  bool get isShowing => _entry != null;

  /// 在 [selectionBounds](全局)上方显示。重复调用复用现有 OverlayEntry。
  void show({
    required Rect selectionBounds,
    required List<ContextMenuButtonItem> items,
  }) {
    _anchorGlobal = selectionBounds;
    _items = items;
    _yComp = 0;
    final existing = _entry;
    if (existing != null) {
      existing.markNeedsBuild();
      return;
    }
    final overlay = Overlay.maybeOf(context);
    if (overlay == null) return;
    _entry = OverlayEntry(builder: _build);
    overlay.insert(_entry!);
  }

  /// 滚动跟随([yCompensation] = 本帧 scroll delta,消一帧几何滞后)。
  void reposition({Rect? selectionBounds, double yCompensation = 0}) {
    final entry = _entry;
    if (entry == null) return;
    if (selectionBounds != null) _anchorGlobal = selectionBounds;
    _yComp = yCompensation;
    entry.markNeedsBuild();
  }

  void hide() {
    final entry = _entry;
    _entry = null;
    if (entry != null) {
      entry.remove();
      entry.dispose();
    }
  }

  Widget _build(BuildContext ctx) {
    final anchor = _anchorGlobal;
    if (anchor == null || _items.isEmpty) return const SizedBox.shrink();
    final overlayBox =
        Overlay.maybeOf(ctx)?.context.findRenderObject() as RenderBox?;
    if (overlayBox == null || !overlayBox.attached) {
      return const SizedBox.shrink();
    }

    final tl = overlayBox.globalToLocal(anchor.topLeft);
    final selRect = Rect.fromLTWH(
      tl.dx,
      tl.dy - _yComp,
      anchor.width,
      anchor.height,
    );

    final mq = MediaQuery.maybeOf(ctx);
    final screenH = mq?.size.height ?? overlayBox.size.height;
    final minTop = (mq?.viewPadding.top ?? 0) + contentToolbarHeight;
    // 软键盘弹出时 viewInsets.bottom 已覆盖底部安全区，取较大值消除双重扣减。
    final bottomObstruction = math.max(
      mq?.viewInsets.bottom ?? 0.0,
      mq?.viewPadding.bottom ?? 0.0,
    );
    final safeBottom = screenH - bottomObstruction;

    // 选区条按锚点定位(primary 上方优先,
    // 放不下翻 secondary 下方);锚点竖直 clamp 进安全区。
    final primary = Offset(
      selRect.center.dx,
      selRect.top.clamp(minTop, math.max(minTop, safeBottom - _barHeight)),
    );
    final secondary = Offset(
      selRect.center.dx,
      selRect.bottom.clamp(minTop, math.max(minTop, safeBottom - _barHeight)),
    );

    final bar = EditorSelectionToolbar(
      anchors: TextSelectionToolbarAnchors(
        primaryAnchor: primary,
        secondaryAnchor: secondary,
      ),
      buttonItems: _items,
    );

    final child = tapRegionGroupId == null
        ? bar
        : TapRegion(groupId: tapRegionGroupId, child: bar);

    return Positioned.fill(child: child);
  }
}

class EditorSelectionToolbar extends StatelessWidget {
  const EditorSelectionToolbar({
    super.key,
    required this.anchors,
    required this.buttonItems,
  });
  final TextSelectionToolbarAnchors anchors;
  final List<ContextMenuButtonItem> buttonItems;

  @override
  Widget build(BuildContext context) {
    if (buttonItems.isEmpty) return const SizedBox.shrink();
    final media = MediaQuery.of(context);
    final viewport = (media.padding + media.viewInsets).deflateRect(
      Offset.zero & media.size,
    );
    final rect = Rect.fromPoints(
      anchors.primaryAnchor,
      anchors.secondaryAnchor ?? anchors.primaryAnchor,
    ).shift(-viewport.topLeft);
    final widget = RenderTheme.of(context).platform == TargetPlatform.iOS
        ? CupertinoSelectionToolbar(
            selection: rect,
            viewportSize: viewport.size,
            items: buttonItems,
          )
        : MaterialSelectionToolbar(
            selection: rect,
            viewportSize: viewport.size,
            items: buttonItems,
            fromTouch: true,
          );
    return Stack(
      children: [
        Positioned.fromRect(
          rect: viewport,
          child: Stack(fit: StackFit.expand, children: [widget]),
        ),
      ],
    );
  }
}
