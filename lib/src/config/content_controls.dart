import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'render_shapes.dart';
import 'render_theme.dart';

const contentTouchTarget = 48.0;
const contentToolbarHeight = 56.0;

/// 宿主负责窗口内的操作样式、弹层与本地化。独立预览使用下方的轻量实现。
class ContentHost extends InheritedTheme {
  const ContentHost({
    super.key,
    required this.control,
    required this.menu,
    required this.prompt,
    required this.deleteLabel,
    required this.backLabel,
    required this.moreLabel,
    required super.child,
  });

  final Widget Function(BuildContext, ContentControl) control;
  final Future<String?> Function(BuildContext, EditorMenu) menu;
  final Future<String?> Function(BuildContext, WidgetBuilder) prompt;
  final String deleteLabel;
  final String backLabel;
  final String moreLabel;

  static ContentHost? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<ContentHost>();

  @override
  bool updateShouldNotify(ContentHost oldWidget) =>
      control != oldWidget.control ||
      menu != oldWidget.menu ||
      prompt != oldWidget.prompt ||
      deleteLabel != oldWidget.deleteLabel ||
      backLabel != oldWidget.backLabel ||
      moreLabel != oldWidget.moreLabel;

  @override
  Widget wrap(BuildContext context, Widget child) => ContentHost(
    control: control,
    menu: menu,
    prompt: prompt,
    deleteLabel: deleteLabel,
    backLabel: backLabel,
    moreLabel: moreLabel,
    child: child,
  );
}

String selectionLabel(BuildContext context, ContextMenuButtonItem item) {
  if (item.label != null) return item.label!;
  final labels = WidgetsLocalizations.of(context);
  return switch (item.kind) {
    ContextMenuButtonKind.copy => labels.copyButtonLabel,
    ContextMenuButtonKind.cut => labels.cutButtonLabel,
    ContextMenuButtonKind.paste => labels.pasteButtonLabel,
    ContextMenuButtonKind.selectAll => labels.selectAllButtonLabel,
    ContextMenuButtonKind.share => labels.shareButtonLabel,
    ContextMenuButtonKind.searchWeb => labels.searchWebButtonLabel,
    ContextMenuButtonKind.lookUp => labels.lookUpButtonLabel,
    ContextMenuButtonKind.delete =>
      ContentHost.maybeOf(context)?.deleteLabel ?? 'Delete',
    _ => item.kind.name,
  };
}

/// 业务层只描述操作和局部约束。宿主渲染时没有额外状态、手势或绘制层。
sealed class ContentControl extends StatelessWidget {
  const ContentControl({super.key});

  @override
  Widget build(BuildContext context) =>
      ContentHost.maybeOf(context)?.control(context, this) ??
      standalone(context);

  Widget standalone(BuildContext context);
}

final class ContentTooltip extends ContentControl {
  const ContentTooltip({
    super.key,
    required this.message,
    this.waitDuration,
    required this.child,
  });
  final String message;
  final Duration? waitDuration;
  final Widget child;

  @override
  Widget standalone(BuildContext context) {
    final theme = RenderTheme.of(context);
    return RawTooltip(
      semanticsTooltip: message,
      ignorePointer: true,
      positionDelegate: (p) => positionDependentBox(
        size: p.overlaySize,
        childSize: p.tooltipSize,
        target: p.target,
        verticalOffset: p.targetSize.height / 2 + 6,
        preferBelow: true,
      ),
      hoverDelay: waitDuration ?? const Duration(milliseconds: 500),
      tooltipBuilder: (context, animation) => FadeTransition(
        opacity: animation,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          decoration: BoxDecoration(
            color: theme.colorScheme.onSurface,
            borderRadius: context.renderShapes.borderRadius(6),
          ),
          child: Text(
            message,
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.surface,
            ),
          ),
        ),
      ),
      child: child,
    );
  }
}

class ContentSurface extends StatelessWidget {
  const ContentSurface({
    super.key,
    required this.child,
    this.color,
    this.shape,
    this.clipBehavior = Clip.none,
    this.elevation = 0,
  });
  final Widget child;
  final Color? color;
  final ShapeBorder? shape;
  final Clip clipBehavior;
  final double elevation;

  @override
  Widget build(BuildContext context) {
    if (shape == null && elevation == 0 && clipBehavior == Clip.none) {
      return color == null ? child : ColoredBox(color: color!, child: child);
    }
    final border = shape ?? const RoundedRectangleBorder();
    if (border is OutlinedBorder && border.side == BorderSide.none) {
      return PhysicalShape(
        color: color ?? RenderSwatches.transparent,
        elevation: elevation,
        clipBehavior: clipBehavior,
        clipper: ShapeBorderClipper(
          shape: border,
          textDirection: Directionality.of(context),
        ),
        child: child,
      );
    }
    final content = clipBehavior == Clip.none
        ? child
        : ClipPath(
            clipBehavior: clipBehavior,
            clipper: ShapeBorderClipper(
              shape: border,
              textDirection: Directionality.of(context),
            ),
            child: child,
          );
    return DecoratedBox(
      decoration: ShapeDecoration(
        color: color,
        shape: border,
        shadows: elevation <= 0
            ? null
            : [
                BoxShadow(
                  color: RenderSwatches.black26,
                  blurRadius: elevation * 2,
                  offset: Offset(0, elevation / 2),
                ),
              ],
      ),
      child: content,
    );
  }
}

final class ContentAction extends ContentControl {
  const ContentAction({
    super.key,
    required this.onTap,
    this.onLongPress,
    this.onSecondaryTap,
    this.onSecondaryTapUp,
    this.shape,
    this.borderRadius,
    this.hoverColor,
    this.focusNode,
    required this.child,
  });
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final VoidCallback? onSecondaryTap;
  final GestureTapUpCallback? onSecondaryTapUp;
  final ShapeBorder? shape;
  final BorderRadiusGeometry? borderRadius;
  final Color? hoverColor;
  final FocusNode? focusNode;
  final Widget child;

  @override
  Widget standalone(BuildContext context) => _ContentHitRegion(this);
}

class _ContentHitRegion extends StatefulWidget {
  const _ContentHitRegion(this.action);
  final ContentAction action;
  @override
  State<_ContentHitRegion> createState() => _ContentHitRegionState();
}

class _ContentHitRegionState extends State<_ContentHitRegion> {
  bool _hover = false, _focus = false, _pressed = false;
  void _press(bool active) {
    if (_pressed != active) setState(() => _pressed = active);
  }

  @override
  Widget build(BuildContext context) {
    final a = widget.action;
    final enabled =
        a.onTap != null ||
        a.onLongPress != null ||
        a.onSecondaryTap != null ||
        a.onSecondaryTapUp != null;
    if (!enabled) return a.child;
    final theme = RenderTheme.of(context);
    final color = _pressed || _focus
        ? theme.colorScheme.primary.withValues(alpha: .14)
        : _hover
        ? a.hoverColor ?? theme.hoverColor
        : null;
    return FocusableActionDetector(
      focusNode: a.focusNode,
      mouseCursor: SystemMouseCursors.click,
      onShowHoverHighlight: (v) => setState(() => _hover = v),
      onShowFocusHighlight: (v) => setState(() => _focus = v),
      actions: {
        if (a.onTap != null)
          ActivateIntent: CallbackAction<ActivateIntent>(
            onInvoke: (_) => a.onTap!(),
          ),
      },
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: (_) => _press(true),
        onTapUp: (_) => _press(false),
        onTapCancel: () => _press(false),
        onTap: a.onTap,
        onLongPress: a.onLongPress,
        onSecondaryTap: a.onSecondaryTap,
        onSecondaryTapUp: a.onSecondaryTapUp,
        child: DecoratedBox(
          position: DecorationPosition.foreground,
          decoration: ShapeDecoration(
            color: color,
            shape:
                a.shape ??
                RoundedRectangleBorder(
                  borderRadius: a.borderRadius ?? BorderRadius.zero,
                ),
          ),
          child: a.child,
        ),
      ),
    );
  }
}

final class ContentButton extends ContentControl {
  const ContentButton({
    super.key,
    required this.onPressed,
    this.icon,
    this.child,
    this.tooltip,
    this.focusNode,
    this.isSelected,
    this.filled = false,
    this.outlined = false,
    this.minimumSize,
    this.maximumSize,
    this.constraints,
    this.padding,
    this.backgroundColor,
    this.foregroundColor,
    this.shape,
    this.side,
  }) : assert(icon != null || child != null);

  final VoidCallback? onPressed;
  final Widget? icon;
  final Widget? child;
  final String? tooltip;
  final FocusNode? focusNode;
  final bool? isSelected;
  final bool filled;
  final bool outlined;
  final Size? minimumSize;
  final Size? maximumSize;
  final BoxConstraints? constraints;
  final EdgeInsetsGeometry? padding;
  final Color? backgroundColor;
  final Color? foregroundColor;
  final OutlinedBorder? shape;
  final BorderSide? side;

  @override
  Widget standalone(BuildContext context) {
    final theme = RenderTheme.of(context);
    final colors = theme.colorScheme;
    final foreground = onPressed == null
        ? colors.onSurface.withValues(alpha: .38)
        : foregroundColor ??
              (filled
                  ? colors.onPrimary
                  : child == null
                  ? colors.onSurfaceVariant
                  : colors.primary);
    final bg = backgroundColor ?? (filled ? colors.primary : null);
    final outline = (shape ?? const StadiumBorder()).copyWith(
      side:
          side ?? (outlined ? BorderSide(color: colors.outline) : shape?.side),
    );
    final min =
        minimumSize ??
        (child == null ? const Size.square(40) : const Size(48, 40));
    final limit =
        constraints ??
        BoxConstraints(
          minWidth: min.width,
          minHeight: min.height,
          maxWidth: maximumSize?.width ?? double.infinity,
          maxHeight: maximumSize?.height ?? double.infinity,
        );
    Widget result = Semantics(
      button: true,
      selected: isSelected,
      enabled: onPressed != null,
      child: ContentAction(
        focusNode: focusNode,
        onTap: onPressed,
        shape: outline,
        child: Container(
          decoration: ShapeDecoration(shape: outline, color: bg),
          constraints: limit,
          padding:
              padding ??
              (child == null
                  ? EdgeInsets.zero
                  : const EdgeInsets.symmetric(horizontal: 12)),
          child: Center(
            heightFactor: 1,
            widthFactor: 1,
            child: IconTheme.merge(
              data: IconThemeData(color: foreground, size: 24),
              child: DefaultTextStyle.merge(
                style: theme.textTheme.labelLarge?.copyWith(color: foreground),
                child: icon == null
                    ? child!
                    : child == null
                    ? icon!
                    : Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          icon!,
                          const SizedBox(width: 8),
                          Flexible(child: child!),
                        ],
                      ),
              ),
            ),
          ),
        ),
      ),
    );
    if (tooltip != null) {
      result = ContentTooltip(message: tooltip!, child: result);
    }
    return result;
  }
}

class ContentAvatar extends StatelessWidget {
  const ContentAvatar({
    super.key,
    required this.radius,
    required this.backgroundColor,
    required this.child,
  });
  final double radius;
  final Color backgroundColor;
  final Widget child;
  @override
  Widget build(BuildContext context) => SizedBox.square(
    dimension: 2 * radius,
    child: DecoratedBox(
      decoration: BoxDecoration(shape: BoxShape.circle, color: backgroundColor),
      child: Center(child: child),
    ),
  );
}

final class ContentProgress extends ContentControl {
  const ContentProgress({super.key, this.strokeWidth = 2});
  final double strokeWidth;
  @override
  Widget standalone(BuildContext context) => _ProgressRing(this);
}

class _ProgressRing extends StatefulWidget {
  const _ProgressRing(this.progress);
  final ContentProgress progress;
  @override
  State<_ProgressRing> createState() => _ProgressRingState();
}

class _ProgressRingState extends State<_ProgressRing>
    with SingleTickerProviderStateMixin {
  late final _animation = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 1),
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MediaQuery.disableAnimationsOf(context) ||
        MediaQuery.reduceMotionOf(context)) {
      _animation.stop();
    } else if (!_animation.isAnimating) {
      _animation.repeat();
    }
  }

  @override
  void dispose() {
    _animation.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => RotationTransition(
    turns: _animation,
    child: CustomPaint(
      painter: _ProgressArc(
        widget.progress.strokeWidth,
        RenderTheme.of(context).colorScheme.primary,
      ),
    ),
  );
}

class _ProgressArc extends CustomPainter {
  const _ProgressArc(this.width, this.color);
  final double width;
  final Color color;
  @override
  void paint(Canvas canvas, Size size) => canvas.drawArc(
    (Offset.zero & size).deflate(width / 2),
    0,
    math.pi * 1.45,
    false,
    Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = width
      ..strokeCap = StrokeCap.round,
  );
  @override
  bool shouldRepaint(_ProgressArc oldDelegate) =>
      color != oldDelegate.color || width != oldDelegate.width;
}

/// 行内编辑保留外部控制器和焦点。图片说明等临时输入允许局部持有状态。
final class ContentField extends ContentControl {
  const ContentField({
    super.key,
    this.controller,
    this.focusNode,
    this.initialValue,
    this.style,
    this.autofocus = false,
    this.enabled = true,
    this.inputFormatters,
    this.maxLines = 1,
    this.minLines,
    this.onChanged,
    this.onSubmitted,
    this.hintText,
    this.hintStyle,
    this.contentPadding = EdgeInsets.zero,
    this.shape,
  });
  final TextEditingController? controller;
  final FocusNode? focusNode;
  final String? initialValue;
  final TextStyle? style;
  final bool autofocus;
  final bool enabled;
  final List<TextInputFormatter>? inputFormatters;
  final int? maxLines;
  final int? minLines;
  final ValueChanged<String>? onChanged;
  final ValueChanged<String>? onSubmitted;
  final String? hintText;
  final TextStyle? hintStyle;
  final EdgeInsetsGeometry contentPadding;
  final OutlinedBorder? shape;
  @override
  Widget standalone(BuildContext context) => _InlineInput(this);
}

class _InlineInput extends StatefulWidget {
  const _InlineInput(this.field);
  final ContentField field;
  @override
  State<_InlineInput> createState() => _InlineInputState();
}

class _InlineInputState extends State<_InlineInput>
    implements TextSelectionGestureDetectorBuilderDelegate {
  @override
  final editableTextKey = GlobalKey<EditableTextState>();
  @override
  bool get forcePressEnabled => false;
  @override
  bool get selectionEnabled => widget.field.enabled;
  late final _gestures = TextSelectionGestureDetectorBuilder(delegate: this);
  TextEditingController? _controller;
  FocusNode? _focus;

  @override
  void dispose() {
    _controller?.dispose();
    _focus?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final f = widget.field;
    final theme = RenderTheme.of(context);
    final controller =
        f.controller ??
        (_controller ??= TextEditingController(text: f.initialValue));
    Widget input = _gestures.buildGestureDetector(
      behavior: HitTestBehavior.translucent,
      child: EditableText(
        key: editableTextKey,
        controller: controller,
        focusNode: f.focusNode ?? (_focus ??= FocusNode()),
        autofocus: f.autofocus,
        readOnly: !f.enabled,
        rendererIgnoresPointer: true,
        inputFormatters: f.inputFormatters,
        style: DefaultTextStyle.of(context).style.merge(f.style),
        minLines: f.minLines,
        maxLines: f.maxLines,
        keyboardType: f.maxLines == 1
            ? TextInputType.text
            : TextInputType.multiline,
        backgroundCursorColor: theme.colorScheme.onSurfaceVariant,
        cursorColor: theme.colorScheme.primary,
        selectionColor: theme.colorScheme.primary.withValues(alpha: .28),
        onChanged: f.onChanged,
        onSubmitted: f.onSubmitted,
      ),
    );
    if (f.hintText != null) {
      input = ValueListenableBuilder(
        valueListenable: controller,
        child: input,
        builder: (_, value, child) => Stack(
          alignment: AlignmentDirectional.centerStart,
          children: [
            child!,
            if (value.text.isEmpty)
              IgnorePointer(
                child: Text(f.hintText!, style: f.hintStyle, maxLines: 1),
              ),
          ],
        ),
      );
    }
    return Container(
      decoration: f.shape == null ? null : ShapeDecoration(shape: f.shape!),
      padding: f.contentPadding,
      child: input,
    );
  }
}

/// 图片布局的互斥选项，保留值的业务类型，宿主只消费索引。
final class ContentChoice extends ContentControl {
  const ContentChoice({
    super.key,
    required this.selected,
    required this.items,
    required this.onChanged,
  });
  final int selected;
  final List<({Widget icon, String label})> items;
  final ValueChanged<int> onChanged;

  @override
  Widget standalone(BuildContext context) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      for (final (i, item) in items.indexed)
        ContentButton(
          icon: item.icon,
          isSelected: selected == i,
          backgroundColor: selected == i
              ? RenderTheme.of(context).colorScheme.primaryContainer
              : null,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          onPressed: () => onChanged(i),
          child: Text(item.label),
        ),
    ],
  );
}

class EditorMenuItem {
  const EditorMenuItem({
    required String this.value,
    required Widget this.child,
    this.enabled = true,
    this.height = 48,
  });
  const EditorMenuItem.divider({this.height = 8})
    : value = null,
      child = null,
      enabled = false;
  final String? value;
  final Widget? child;
  final bool enabled;
  final double height;
}

typedef EditorMenu = ({
  RelativeRect position,
  List<EditorMenuItem> items,
  Color? color,
  ShapeBorder? shape,
});

Future<String?> showEditorMenu({
  required BuildContext context,
  required RelativeRect position,
  required List<EditorMenuItem> items,
  ShapeBorder? shape,
  Color? color,
}) {
  final host = ContentHost.maybeOf(context);
  if (host != null) {
    return host.menu(context, (
      position: position,
      items: items,
      color: color,
      shape: shape,
    ));
  }
  final theme = RenderTheme.of(context);
  final colors = theme.colorScheme;
  return showEditorPrompt(
    context: context,
    builder: (context) => CustomSingleChildLayout(
      delegate: _MenuAnchor(position, MediaQuery.paddingOf(context)),
      child: ContentSurface(
        elevation: 5,
        color: color ?? colors.surfaceContainerLow,
        shape:
            shape ??
            RoundedSuperellipseBorder(
              borderRadius: context.renderShapes.borderRadius(12),
            ),
        clipBehavior: Clip.antiAlias,
        child: SingleChildScrollView(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final item in items)
                if (item.value == null)
                  SizedBox(
                    height: item.height,
                    child: Center(
                      child: Container(color: colors.outlineVariant, height: 1),
                    ),
                  )
                else
                  ContentAction(
                    onTap: item.enabled
                        ? () => Navigator.pop(context, item.value)
                        : null,
                    child: ConstrainedBox(
                      constraints: BoxConstraints(minHeight: item.height),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        child: Align(
                          alignment: AlignmentDirectional.centerStart,
                          child: DefaultTextStyle(
                            style: theme.textTheme.bodyMedium!.copyWith(
                              color: item.enabled
                                  ? colors.onSurface
                                  : colors.onSurfaceVariant,
                            ),
                            child: item.child!,
                          ),
                        ),
                      ),
                    ),
                  ),
            ],
          ),
        ),
      ),
    ),
  );
}

class _MenuAnchor extends SingleChildLayoutDelegate {
  const _MenuAnchor(this.position, this.padding);
  final RelativeRect position;
  final EdgeInsets padding;
  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) =>
      BoxConstraints(
        maxWidth: (constraints.maxWidth - padding.horizontal - 16).clamp(
          0.0,
          240.0,
        ),
        maxHeight: math.max(0, constraints.maxHeight - padding.vertical - 16),
      );

  @override
  Offset getPositionForChild(Size size, Size childSize) => Offset(
    position.left.clamp(
      padding.left + 8,
      math.max(
        padding.left + 8,
        size.width - padding.right - childSize.width - 8,
      ),
    ),
    position.top.clamp(
      padding.top + 8,
      math.max(
        padding.top + 8,
        size.height - padding.bottom - childSize.height - 8,
      ),
    ),
  );
  @override
  bool shouldRelayout(_MenuAnchor oldDelegate) =>
      oldDelegate.position != position || oldDelegate.padding != padding;
}

Future<String?> showEditorPrompt({
  required BuildContext context,
  required WidgetBuilder builder,
}) {
  final host = ContentHost.maybeOf(context);
  if (host != null) return host.prompt(context, builder);
  final navigator = Navigator.of(context);
  final themes = InheritedTheme.capture(from: context, to: navigator.context);
  return navigator.push(
    RawDialogRoute<String>(
      barrierDismissible: true,
      barrierLabel: 'Dismiss',
      pageBuilder: (_, _, _) => themes.wrap(Builder(builder: builder)),
    ),
  );
}

final class EditorPrompt extends ContentControl {
  const EditorPrompt({
    super.key,
    required this.title,
    required this.content,
    this.actions = const [],
  });
  final Widget title;
  final Widget content;
  final List<Widget> actions;
  @override
  Widget standalone(BuildContext context) {
    final theme = RenderTheme.of(context);
    return SafeArea(
      child: Padding(
        padding: MediaQuery.viewInsetsOf(context) + const EdgeInsets.all(24),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: ContentSurface(
              color: theme.colorScheme.surfaceContainerHigh,
              shape: RoundedSuperellipseBorder(
                borderRadius: context.renderShapes.borderRadius(24),
              ),
              child: DefaultTextStyle(
                style: theme.textTheme.bodyMedium!,
                child: SingleChildScrollView(
                  padding: const EdgeInsets.all(20),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      DefaultTextStyle(
                        style: theme.textTheme.titleMedium!,
                        child: title,
                      ),
                      const SizedBox(height: 16),
                      content,
                      const SizedBox(height: 16),
                      Wrap(alignment: WrapAlignment.end, children: actions),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
