/// 选区放大镜在一次拖动期间复用浮层，只更新手指、光标和视口几何。
library;

import 'package:flutter/widgets.dart';

import '../config/render_theme.dart';

class _MagnifierInfoNotifier extends ValueNotifier<MagnifierInfo> {
  _MagnifierInfoNotifier(super.value);

  /// 值相等时显式重新派发通知，交由平台放大镜组件按自身几何阈值决定是否显示。
  void refresh() => notifyListeners();
}

/// 横向移动直接跟手，只在换行时插值纵向位置。
class LineMagnifier extends StatelessWidget {
  const LineMagnifier({super.key, required this.magnifierInfo});
  final ValueNotifier<MagnifierInfo> magnifierInfo;

  @override
  Widget build(BuildContext context) {
    final reduced =
        MediaQuery.disableAnimationsOf(context) ||
        MediaQuery.reduceMotionOf(context);
    return ValueListenableBuilder(
      valueListenable: magnifierInfo,
      builder: (context, info, _) {
        final line = info.currentLineBoundaries;
        final x = info.globalGesturePosition.dx.clamp(line.left, line.right);
        return TweenAnimationBuilder<double>(
          duration: reduced ? Duration.zero : const Duration(milliseconds: 70),
          tween: Tween(end: info.caretRect.center.dy),
          curve: Curves.easeOut,
          builder: (context, y, _) => _Lens(
            target: Offset(x, y),
            center: Offset(x, y - info.caretRect.height / 2 - 30),
            size: const Size(77.37, 37.9),
          ),
        );
      },
    );
  }
}

/// 行内选区需要允许指尖上下避让。当指尖越过当前行 48 个逻辑像素后渐隐。
class InlineMagnifier extends StatefulWidget {
  const InlineMagnifier({
    super.key,
    required this.controller,
    required this.magnifierInfo,
  });
  final MagnifierController controller;
  final ValueNotifier<MagnifierInfo> magnifierInfo;

  @override
  State<InlineMagnifier> createState() => _InlineMagnifierState();
}

class _InlineMagnifierState extends State<InlineMagnifier>
    with SingleTickerProviderStateMixin {
  late final _visibility = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 150),
  );
  static const _limit = 48.0;
  bool _reduced = false;

  @override
  void initState() {
    super.initState();
    widget.controller.animationController = _visibility;
    widget.magnifierInfo.addListener(_follow);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reduced =
        MediaQuery.disableAnimationsOf(context) ||
        MediaQuery.reduceMotionOf(context);
    _visibility.duration = _reduced
        ? Duration.zero
        : const Duration(milliseconds: 150);
    _follow();
  }

  @override
  void didUpdateWidget(InlineMagnifier oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.animationController = null;
      widget.controller.animationController = _visibility;
    }
    if (oldWidget.magnifierInfo != widget.magnifierInfo) {
      oldWidget.magnifierInfo.removeListener(_follow);
      widget.magnifierInfo.addListener(_follow);
      _follow();
    }
  }

  void _follow() {
    final info = widget.magnifierInfo.value;
    final show =
        (info.globalGesturePosition.dy - info.caretRect.center.dy).abs() <=
        _limit;
    if (_reduced) {
      _visibility.value = show ? 1 : 0;
    } else if (show && !_visibility.isForwardOrCompleted) {
      _visibility.forward();
    } else if (!show && _visibility.isForwardOrCompleted) {
      _visibility.reverse();
    }
  }

  @override
  void dispose() {
    widget.magnifierInfo.removeListener(_follow);
    if (widget.controller.animationController == _visibility) {
      widget.controller.animationController = null;
    }
    _visibility.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final color = RenderTheme.of(context).colorScheme.primary;
    return ListenableBuilder(
      listenable: Listenable.merge([_visibility, widget.magnifierInfo]),
      builder: (context, _) {
        final info = widget.magnifierInfo.value;
        final caret = info.caretRect.center;
        final delta = (info.globalGesturePosition.dy - caret.dy).clamp(
          -_limit,
          _limit,
        );
        return _Lens(
          target: caret,
          center: Offset(caret.dx, info.caretRect.top - 33 + delta * .25),
          size: const Size(80, 47.5),
          border: BorderSide(color: color, width: 2),
          opacity: Curves.easeOut.transform(_visibility.value),
        );
      },
    );
  }
}

class _Lens extends StatelessWidget {
  const _Lens({
    required this.center,
    required this.target,
    required this.size,
    this.opacity = 1,
    this.border = BorderSide.none,
  });
  final Offset center;
  final Offset target;
  final Size size;
  final double opacity;
  final BorderSide border;

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    final bounds = (media.padding + media.viewInsets).deflateRect(
      Offset.zero & media.size,
    );
    if (bounds.width < size.width || bounds.height < size.height) {
      return const SizedBox.shrink();
    }
    final origin = MagnifierController.shiftWithinBounds(
      rect: Rect.fromCenter(
        center: center,
        width: size.width,
        height: size.height,
      ),
      bounds: bounds,
    );
    return Positioned.fromRect(
      rect: origin,
      child: IgnorePointer(
        child: RawMagnifier(
          clipBehavior: Clip.antiAlias,
          size: size,
          magnificationScale: 1.25,
          focalPointOffset: target - origin.center,
          decoration: MagnifierDecoration(
            opacity: opacity,
            shape: StadiumBorder(side: border),
            shadows: const [
              BoxShadow(
                color: RenderSwatches.black26,
                blurRadius: 5,
                offset: Offset(0, 2),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class SelectionMagnifier {
  static TextMagnifierConfiguration defaultConfiguration =
      const TextMagnifierConfiguration(
        magnifierBuilder: _buildLens,
        shouldDisplayHandlesInMagnifier: false,
      );

  static Widget? _buildLens(
    BuildContext context,
    MagnifierController controller,
    ValueNotifier<MagnifierInfo> info,
  ) => switch (RenderTheme.of(context).platform) {
    TargetPlatform.iOS => InlineMagnifier(
      controller: controller,
      magnifierInfo: info,
    ),
    TargetPlatform.android => LineMagnifier(magnifierInfo: info),
    _ => null,
  };

  SelectionMagnifier(this.context, {TextMagnifierConfiguration? configuration})
    : _configuration = configuration;

  final BuildContext context;
  final TextMagnifierConfiguration? _configuration;

  final MagnifierController _controller = MagnifierController();

  /// 平台放大镜自己监听它重定位(LineMagnifier/InlineMagnifier 内部
  /// addListener),show 后每帧只需更新 value,零重插。
  final _MagnifierInfoNotifier _info = _MagnifierInfoNotifier(
    MagnifierInfo.empty,
  );

  bool _disposed = false;
  bool _hiding = false;
  int _lifecycleToken = 0;

  bool get isShowing => !_disposed && _controller.overlayEntry != null;
  bool get isDisposed => _disposed;

  /// 显示/更新放大镜。
  ///
  /// - [gestureGlobal]:拖拽点全局坐标(镜子 X 跟它;iOS 下拖过远自动隐藏)。
  /// - [caretRect]:被拖端点的 caret 全局矩形(焦点锁其**行中心**,对齐 SDK
  ///   MagnifierInfo.caretRect —— 焦点指文字,不指手指)。
  /// - [currentLineBoundaries]:被拖端所在行的全局矩形(Material 镜子 X 夹在
  ///   行首尾之间)。
  /// - [fieldBounds]:内容区全局矩形(Material 焦点 X 不出内容区)。
  /// - [below]:插到该 OverlayEntry 之下(Android 传托柄 entry → 镜内不映
  ///   托柄,对齐 shouldDisplayHandlesInMagnifier=false;iOS 传 null)。
  void show({
    required Offset gestureGlobal,
    required Rect caretRect,
    required Rect currentLineBoundaries,
    required Rect fieldBounds,
    OverlayEntry? below,
  }) {
    if (_disposed || !context.mounted) return;
    final wasHiding = _hiding;
    _lifecycleToken++;
    _hiding = false;

    final nextInfo = MagnifierInfo(
      globalGesturePosition: gestureGlobal,
      caretRect: caretRect,
      currentLineBoundaries: currentLineBoundaries,
      fieldBounds: fieldBounds,
    );
    final unchanged = _info.value == nextInfo;
    _info.value = nextInfo;
    if (_controller.overlayEntry != null) {
      // 若镜体仍在 overlay 且此前由 hide() 进入退出动画，同时新旧 info 相等
      // 导致 ValueNotifier 未通知镜体，则显式派发通知，由平台放大镜组件自己按
      // 几何阈值（如 iOS 48dp 越界自动隐藏）决定是否恢复显示，绝不绕过阈值强拉。
      if (wasHiding && unchanged) {
        _info.refresh();
      }
      return;
    }

    if (Overlay.maybeOf(context, rootOverlay: true) == null) return;

    // 统一读取同一份放大镜配置（支持自定义覆盖 shouldDisplayHandlesInMagnifier）。
    final config = _configuration ?? defaultConfiguration;

    // 按平台构建;桌面返回 null → 不显示(对齐 SDK showMagnifier 的预构建判空)。
    final magnifier = config.magnifierBuilder(context, _controller, _info);
    if (magnifier == null) return;

    _controller.show(
      context: context,
      below: config.shouldDisplayHandlesInMagnifier ? null : below,
      builder: (_) => magnifier,
    );
  }

  /// 暂时隐藏放大镜（可复用，供失焦/拖动结束/`deactivate` 后再次显示）。
  void hide() {
    if (_disposed || _controller.overlayEntry == null) return;
    if (_hiding) return;
    final token = ++_lifecycleToken;
    // 无退出动画控制器（Android，或 iOS 首次 pump 前尚未挂载）：同步摘除并释放。
    if (_controller.animationController == null) {
      _removeOverlaySynchronously();
      return;
    }
    _hiding = true;
    final entry = _controller.overlayEntry;
    _controller.hide(removeFromOverlay: false).then((_) {
      if (_disposed ||
          _lifecycleToken != token ||
          !identical(_controller.overlayEntry, entry)) {
        return;
      }
      _hiding = false;
      _removeOverlaySynchronously();
    });
  }

  /// 终态销毁放大镜：立即同步摘除活跃的 OverlayEntry（不等待退场动画），
  /// 释放内部 [_info] 通知器并阻断后续迟到调用。重复调用幂等安全。
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _hiding = false;
    _lifecycleToken++;
    _removeOverlaySynchronously();
    _info.dispose();
  }

  /// 通过清空 [MagnifierController.animationController] 走公开的同步摘除路径，
  /// 确保 0 悬空窗口、释放 OverlayEntry 且停止在途退出动画。
  void _removeOverlaySynchronously() {
    final anim = _controller.animationController;
    _controller.animationController = null;
    anim?.stop(canceled: true);
    if (_controller.overlayEntry != null) {
      _controller.hide();
    }
  }
}
