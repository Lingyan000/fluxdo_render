import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:fluxdo_render/fluxdo_render.dart';
import 'package:fluxdo_render/preview.dart';

PageRoute<T> galleryRoute<T>({
  required WidgetBuilder builder,
  RouteSettings? settings,
}) => PageRouteBuilder<T>(
  settings: settings,
  pageBuilder: (context, _, _) => Builder(builder: builder),
  transitionsBuilder: (context, animation, _, page) =>
      FadeTransition(opacity: animation, child: page),
);

class GalleryFrame extends StatefulWidget {
  const GalleryFrame({
    super.key,
    required this.appBar,
    required this.body,
    this.backgroundColor,
  });
  final Widget appBar;
  final Widget body;
  final Color? backgroundColor;

  static void notify(BuildContext context, String message) =>
      context.findAncestorStateOfType<_GalleryFrameState>()?._notify(message);

  @override
  State<GalleryFrame> createState() => _GalleryFrameState();
}

class _GalleryFrameState extends State<GalleryFrame> {
  Timer? _timer;
  String? _message;

  void _notify(String message) {
    _timer?.cancel();
    setState(() => _message = message);
    _timer = Timer(
      const Duration(seconds: 3),
      () => setState(() => _message = null),
    );
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = RenderTheme.of(context);
    final colors = theme.colorScheme;
    return DefaultTextStyle(
      style: theme.textTheme.bodyMedium!,
      child: IconTheme(
        data: IconThemeData(color: colors.onSurface, size: 22),
        child: ColoredBox(
          color: widget.backgroundColor ?? colors.surface,
          child: SafeArea(
            child: Padding(
              padding: MediaQuery.viewInsetsOf(context),
              child: ScrollNotificationObserver(
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        widget.appBar,
                        Expanded(child: widget.body),
                      ],
                    ),
                    if (_message case final message?)
                      Positioned(
                        bottom: 20,
                        left: 20,
                        right: 20,
                        child: Center(
                          child: Semantics(
                            liveRegion: true,
                            child: Container(
                              decoration: BoxDecoration(
                                color: colors.onSurface,
                                borderRadius: context.renderShapes.borderRadius(
                                  12,
                                ),
                              ),
                              padding: const EdgeInsets.all(12),
                              child: Text(
                                message,
                                style: TextStyle(color: colors.surface),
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
        ),
      ),
    );
  }
}

class GalleryTitle extends StatelessWidget {
  const GalleryTitle({
    super.key,
    required this.title,
    this.actions = const [],
    this.backgroundColor,
    this.foregroundColor,
  });
  final Widget title;
  final List<Widget> actions;
  final Color? backgroundColor, foregroundColor;

  @override
  Widget build(BuildContext context) {
    final theme = RenderTheme.of(context);
    final back = ModalRoute.of(context)?.impliesAppBarDismissal ?? false;
    return ColoredBox(
      color: backgroundColor ?? theme.colorScheme.surfaceContainerLow,
      child: SizedBox(
        height: 56,
        child: Row(
          children: [
            if (back)
              ContentButton(
                tooltip: 'Back',
                icon: Icon(
                  const IconData(
                    0xf572,
                    fontFamily: 'MaterialIcons',
                    matchTextDirection: true,
                  ),
                  color: foregroundColor,
                ),
                onPressed: () => Navigator.maybePop(context),
              )
            else
              const SizedBox(width: 16),
            Expanded(
              child: DefaultTextStyle(
                style: theme.textTheme.titleMedium!.copyWith(
                  color: foregroundColor,
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                child: title,
              ),
            ),
            ...actions,
            const SizedBox(width: 8),
          ],
        ),
      ),
    );
  }
}

class GallerySource extends StatelessWidget {
  const GallerySource(this.source, {super.key, required this.style});
  final String source;
  final TextStyle style;
  @override
  Widget build(BuildContext context) => SelectableRegion(
    selectionControls: RenderTheme.of(context).platform == TargetPlatform.iOS
        ? inlineSelectionControls
        : contentSelectionControls,
    contextMenuBuilder: (_, state) => EditorSelectionToolbar(
      anchors: state.contextMenuAnchors,
      buttonItems: state.contextMenuButtonItems,
    ),
    child: Text(source, style: style),
  );
}
