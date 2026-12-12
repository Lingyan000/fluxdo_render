import 'package:flutter/widgets.dart';

import '../node/node.dart';

/// 同一纵向列表中的各行组共享横向位置。解析节点可被多页复用，
/// 不能把控制器存在节点或全局解析缓存里。
class TableScrollLink {
  static final _lists = Expando<Expando<TableScrollLink>>();

  static TableScrollLink? of(BuildContext context, TableNode node) {
    if (node is! TableSliceNode) return null;
    final owner = Scrollable.maybeOf(context, axis: Axis.vertical);
    if (owner == null) return null;
    final tables = _lists[owner] ??= Expando<TableScrollLink>();
    return tables[node.wholeTable] ??= TableScrollLink();
  }

  final _positions = <_TablePosition>{};
  double _offset = 0;
  BuildContext? _forwardingTo;

  // 转发的通知只供各自视口的边缘效果使用，外层帖子列表只处理一次滚动起止。
  bool isForwarded(ScrollNotification notification) =>
      _forwardingTo != null && identical(notification.context, _forwardingTo);

  ScrollController controller() => _TableController(this);

  // 窗口变宽时滚动范围会收缩，优先采用已布局的分段修正后的位置。
  double get _initialPixels {
    for (final position in _positions) {
      if (position.hasContentDimensions) return _clamped(position);
    }
    return _offset;
  }

  double _clamped(ScrollPosition position) =>
      position.pixels.clamp(position.minScrollExtent, position.maxScrollExtent);

  void _move(_TablePosition source) {
    if (!source.hasContentDimensions) return;
    // 共享当前回弹位移，但新挂载的分段不从越界处起步。
    _offset = _clamped(source);
    for (final other in _positions) {
      if (!identical(source, other) && other.hasContentDimensions) {
        other.follow(source.pixels);
      }
    }
  }
}

class _TableController extends ScrollController {
  _TableController(this.link) : super(keepScrollOffset: false);

  final TableScrollLink link;

  @override
  ScrollPosition createScrollPosition(
    ScrollPhysics physics,
    ScrollContext context,
    ScrollPosition? oldPosition,
  ) => _TablePosition(
    physics: physics,
    context: context,
    oldPosition: oldPosition,
    initialPixels: link._initialPixels,
    link: link,
  );

  @override
  void attach(ScrollPosition position) {
    super.attach(position);
    link._positions.add(position as _TablePosition);
  }

  @override
  void detach(ScrollPosition position) {
    if (position.hasContentDimensions) link._offset = link._clamped(position);
    link._positions.remove(position);
    super.detach(position);
  }
}

class _TablePosition extends ScrollPositionWithSingleContext {
  _TablePosition({
    required super.physics,
    required super.context,
    required super.oldPosition,
    required super.initialPixels,
    required this.link,
  }) : super(keepScrollOffset: false);

  final TableScrollLink link;

  // Android 在到达边界后不再改变 pixels，拉伸和回弹由滚动通知驱动。
  // 沿用主动分段的活动，让每个视口收到相同的手势详情、惯性速度和结束时机。
  void _notifyPeers(void Function(ScrollMetrics, BuildContext) send) {
    try {
      for (final other in link._positions) {
        if (identical(other, this) || !other.hasContentDimensions) continue;
        final target = other.context.notificationContext;
        if (target == null || !target.mounted) continue;
        link._forwardingTo = target;
        send(other.copyWith(), target);
      }
    } finally {
      link._forwardingTo = null;
    }
  }

  @override
  void didStartScroll() {
    // 换到另一行接手拖动时，先停止原先的惯性，即使已经抵达边界没有位移。
    for (final other in link._positions) {
      if (!identical(other, this) && other.isScrollingNotifier.value) {
        other.goIdle();
      }
    }
    _notifyPeers(activity!.dispatchScrollStartNotification);
    super.didStartScroll();
  }

  @override
  void didOverscrollBy(double value) {
    _notifyPeers(
      (metrics, target) =>
          activity!.dispatchOverscrollNotification(metrics, target, value),
    );
    super.didOverscrollBy(value);
  }

  @override
  void didEndScroll() {
    _notifyPeers(activity!.dispatchScrollEndNotification);
    super.didEndScroll();
  }

  @override
  void didUpdateScrollPositionBy(double delta) {
    link._move(this);
    super.didUpdateScrollPositionBy(delta);
  }

  // 从动分段不反复 jumpTo，避免每帧触发滚动起止和独立的惯性动画。
  // 保留位移通知，让跨行组选区的托柄能随各自的横向视口移动。
  void follow(double next) {
    if (isScrollingNotifier.value) goIdle();
    final delta = next - pixels;
    if (delta == 0) return;
    forcePixels(next);
    super.didUpdateScrollPositionBy(delta);
  }
}
