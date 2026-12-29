import 'dart:math' as math;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/widgets.dart';

import '../config/content_controls.dart';
import '../config/render_icons.dart';
import '../config/render_shapes.dart';
import '../config/render_theme.dart';

/// 手指选区上方的分页工具条。滚动仅修改定位，不重置页码或重测文本。
class CupertinoSelectionToolbar extends StatefulWidget {
  const CupertinoSelectionToolbar({
    super.key,
    required this.selection,
    required this.viewportSize,
    required this.items,
  });

  final Rect selection;
  final Size viewportSize;
  final List<ContextMenuButtonItem> items;

  @override
  State<CupertinoSelectionToolbar> createState() => _PagedToolbarState();
}

class _PagedToolbarState extends State<CupertinoSelectionToolbar> {
  static const _padding = 8.0;
  static const _pointer = 8.0;
  int _page = 0;
  final _pages = <({double width, List<Widget> actions})>[];
  List<(ContextMenuButtonKind, String, bool)>? _actions;
  double _available = 0, _height = 0;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _actions = null;
  }

  void _paginate(double available, TextStyle style) {
    final actions = [
      for (final item in widget.items)
        (item.kind, selectionLabel(context, item), item.onPressed != null),
    ];
    if (_available == available && listEquals(_actions, actions)) return;
    _available = available;
    _actions = actions;
    _page = 0;
    _pages.clear();
    _height = 44;
    final widths = <double>[];
    final painter = TextPainter(
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
      maxLines: 1,
    );
    for (final (_, label, _) in actions) {
      painter.text = TextSpan(text: label, style: style);
      painter.layout();
      widths.add(math.max(44, painter.width.ceilToDouble() + 28));
      _height = math.max(_height, painter.height.ceilToDouble() + 16);
    }
    painter.dispose();
    final nav = math.min(44.0, available / 3);
    int index = 0;
    Widget arrow(bool next) => SizedBox(
      width: nav,
      child: SelectionPageAction(
        next: next,
        onTap: () => setState(
          () => _page = (_page + (next ? 1 : -1)).clamp(0, _pages.length - 1),
        ),
      ),
    );
    while (index < widths.length) {
      final start = index;
      final buttons = <Widget>[if (index > 0) arrow(false)];
      double total = index == 0 ? 0 : nav;
      while (index < widths.length) {
        final reserve = index + 1 == widths.length ? 0.0 : nav;
        final room = available - total - reserve;
        if (index > start && widths[index] > room) break;
        final i = index++;
        final width = math.min(widths[i], room);
        total += width;
        buttons.add(
          SizedBox(
            width: width,
            child: SelectionPageAction(
              buttonItem: widget.items[i].copyWith(label: actions[i].$2),
              onTap: actions[i].$3
                  ? () => widget.items[i].onPressed?.call()
                  : null,
            ),
          ),
        );
      }
      if (index < widths.length) {
        total += nav;
        buttons.add(arrow(true));
      }
      _pages.add((width: total, actions: buttons));
    }
  }

  @override
  Widget build(BuildContext context) {
    final viewport = (Offset.zero & widget.viewportSize).deflate(_padding);
    if (viewport.isEmpty || widget.items.isEmpty) {
      return const SizedBox.shrink();
    }
    final theme = RenderTheme.of(context);
    final colors = theme.colorScheme;
    final style = theme.textTheme.bodyMedium!.copyWith(
      fontSize: 15,
      color: colors.onSurface,
    );
    _paginate(viewport.width, style);
    final page = _pages[_page];
    final height = math.min(viewport.height, _height);
    final rect = widget.selection;
    final left = (rect.center.dx - page.width / 2).clamp(
      viewport.left,
      math.max(viewport.left, viewport.right - page.width),
    );
    final above = rect.top - height - _pointer * 2 >= viewport.top;
    final y = above
        ? rect.top - height - _pointer * 2
        : rect.bottom + _pointer * 2;
    final top = y.clamp(
      viewport.top,
      math.max(viewport.top, viewport.bottom - height),
    );
    final inset = math.min(22.0, page.width / 2);
    final tip = (rect.center.dx - left).clamp(inset, page.width - inset);
    final reduced =
        MediaQuery.disableAnimationsOf(context) ||
        MediaQuery.reduceMotionOf(context);
    final background = colors.surfaceContainerHigh;
    return Positioned(
      left: left.toDouble(),
      top: top.toDouble(),
      width: page.width,
      height: height,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          Positioned(
            left: tip - _pointer,
            top: above ? height - _pointer : -_pointer,
            child: Transform.rotate(
              angle: math.pi / 4,
              child: ColoredBox(
                color: background,
                child: const SizedBox.square(dimension: _pointer * 2),
              ),
            ),
          ),
          Positioned.fill(
            child: ContentSurface(
              elevation: 3,
              color: background,
              shape: RoundedSuperellipseBorder(
                borderRadius: context.renderShapes.borderRadius(16),
              ),
              clipBehavior: Clip.antiAlias,
              child: DefaultTextStyle(
                style: style,
                child: AnimatedSwitcher(
                  duration: reduced
                      ? Duration.zero
                      : const Duration(milliseconds: 150),
                  layoutBuilder: (current, outgoing) => Stack(
                    fit: StackFit.expand,
                    children: [
                      for (final child in outgoing)
                        IgnorePointer(
                          child: OverflowBox(
                            maxWidth: double.infinity,
                            child: child,
                          ),
                        ),
                      ?current,
                    ],
                  ),
                  child: Row(
                    key: ValueKey(_page),
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: page.actions,
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class SelectionPageAction extends StatelessWidget {
  const SelectionPageAction({
    super.key,
    this.buttonItem,
    this.next = false,
    required this.onTap,
  });
  final ContextMenuButtonItem? buttonItem;
  final bool next;
  final VoidCallback? onTap;
  @override
  Widget build(BuildContext context) {
    final host = ContentHost.maybeOf(context);
    final right = next == (Directionality.of(context) == TextDirection.ltr);
    final item = buttonItem;
    return Semantics(
      button: true,
      enabled: onTap != null,
      label: item != null
          ? null
          : next
          ? host?.moreLabel ?? 'More'
          : host?.backLabel ?? 'Back',
      child: ContentAction(
        onTap: onTap,
        child: Center(
          child: item == null
              ? RenderIcon(
                  right
                      ? FluxdoRenderGlyph.chevronRight
                      : FluxdoRenderGlyph.chevronLeft,
                  size: 18,
                  color: RenderTheme.of(context).colorScheme.onSurface,
                )
              : Text(item.label!, maxLines: 1, overflow: TextOverflow.ellipsis),
        ),
      ),
    );
  }
}
