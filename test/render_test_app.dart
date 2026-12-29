import 'package:flutter/widgets.dart';
import 'package:fluxdo_render/src/config/render_theme.dart';

/// 与宿主无关的测试窗口。主题和 Navigator 都在测试组件外面，浮层共享上下文。
class RenderTestApp extends StatelessWidget {
  const RenderTestApp({
    super.key,
    required this.home,
    this.theme,
    this.builder,
  });
  final Widget home;
  final RenderThemeData? theme;
  final TransitionBuilder? builder;

  @override
  Widget build(BuildContext context) => WidgetsApp(
    debugShowCheckedModeBanner: false,
    color: const Color(0xFF6750A4),
    home: home,
    pageRouteBuilder: <T>(settings, builder) =>
        testPageRoute<T>(builder: builder, settings: settings),
    builder: (context, child) {
      final data = theme ?? RenderTheme.of(context);
      final build = builder;
      return RenderTheme(
        data: data,
        child: DefaultTextStyle(
          style: data.textTheme.bodyMedium!,
          child: DefaultSelectionStyle(
            cursorColor: data.colorScheme.primary,
            selectionColor: data.colorScheme.primary.withValues(alpha: .25),
            child: IconTheme(
              data: IconThemeData(size: 24, color: data.colorScheme.onSurface),
              child: ScrollConfiguration(
                behavior: const _RenderTestScrollBehavior(),
                child: build == null
                    ? child!
                    : Builder(builder: (context) => build(context, child)),
              ),
            ),
          ),
        ),
      );
    },
  );
}

PageRoute<T> testPageRoute<T>({
  required WidgetBuilder builder,
  RouteSettings? settings,
}) => PageRouteBuilder<T>(
  settings: settings,
  pageBuilder: (context, _, _) => builder(context),
);

/// 页面区按松约束从左上角排布，避免撑大用于测量的正文。
class RenderTestPage extends StatelessWidget {
  const RenderTestPage({
    super.key,
    this.body,
    this.appBar,
    this.resizeToAvoidBottomInset = true,
  });
  final Widget? body;
  final Widget? appBar;
  final bool resizeToAvoidBottomInset;

  @override
  Widget build(BuildContext context) {
    final theme = RenderTheme.of(context);
    final inset = resizeToAvoidBottomInset
        ? MediaQuery.viewInsetsOf(context).bottom
        : 0.0;
    return ColoredBox(
      color: theme.colorScheme.surface,
      child: ScrollNotificationObserver(
        child: Padding(
          padding: EdgeInsets.only(bottom: inset),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ?appBar,
              Expanded(
                child: Align(alignment: Alignment.topLeft, child: body),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _RenderTestScrollBehavior extends ScrollBehavior {
  const _RenderTestScrollBehavior();

  @override
  TargetPlatform getPlatform(BuildContext context) =>
      RenderTheme.of(context).platform;

  @override
  Widget buildOverscrollIndicator(
    BuildContext context,
    Widget child,
    ScrollableDetails details,
  ) {
    if (getPlatform(context) != TargetPlatform.android) return child;
    return StretchingOverscrollIndicator(
      axisDirection: details.direction,
      child: child,
    );
  }
}
