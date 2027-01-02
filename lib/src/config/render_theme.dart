import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

/// 只读取正文和编辑器实际消费的角色。记录具有值语义，可以直接用作布局缓存键。
typedef RenderColorRoles = ({
  Color primary,
  Color onPrimary,
  Color primaryContainer,
  Color onPrimaryContainer,
  Color secondary,
  Color tertiary,
  Color surface,
  Color onSurface,
  Color onSurfaceVariant,
  Color surfaceContainerLow,
  Color surfaceContainerHigh,
  Color surfaceContainerHighest,
  Color outline,
  Color outlineVariant,
  Color error,
  Color errorContainer,
  Color onError,
});

typedef RenderTextStyles = ({
  TextStyle? bodyMedium,
  TextStyle? bodySmall,
  TextStyle? labelLarge,
  TextStyle? labelMedium,
  TextStyle? labelSmall,
  TextStyle? titleMedium,
  TextStyle? titleSmall,
});

/// 宿主可把这些扩展放在自己的主题里，也可以直接传给 [RenderThemeData]。
@immutable
abstract class RenderStyleExtension<T extends RenderStyleExtension<T>> {
  const RenderStyleExtension();
  T copyWith();
  T lerp(covariant T? other, double t);
}

/// 渲染器离线运行时使用的固定色。正文语义色由宿主扩展提供。
abstract final class RenderSwatches {
  static const transparent = Color(0x00000000);
  static const white = Color(0xFFFFFFFF);
  static const white54 = Color(0x8AFFFFFF);
  static const black = Color(0xFF000000);
  static const black26 = Color(0x42000000);
  static const black54 = Color(0x8A000000);
  static const blue = Color(0xFF2196F3);
  static const cyan = Color(0xFF00BCD4);
  static const teal = Color(0xFF009688);
  static const green = Color(0xFF4CAF50);
  static const orange = Color(0xFFFF9800);
  static const red = Color(0xFFF44336);
  static const purple = Color(0xFF9C27B0);
  static const grey = Color(0xFF9E9E9E);
  static const darkGrey = Color(0xFF424242);
  static const amber = Color(0xFFFFC107);
  static const blueGrey = Color(0xFF607D8B);
}

/// 主题是不可变快照。宿主可以直接传入当前帧的配色和排版。
@immutable
final class RenderThemeData {
  factory RenderThemeData({
    TargetPlatform? platform,
    Brightness brightness = Brightness.light,
    RenderColorRoles? colorScheme,
    RenderTextStyles? textTheme,
    Color? linkColor,
    Color? cardColor,
    Color? hoverColor,
    Color? dividerColor,
    Iterable<RenderStyleExtension> extensions = const [],
  }) {
    final colors = colorScheme ?? standardColors(brightness: brightness);
    return RenderThemeData._(
      platform: platform ?? defaultTargetPlatform,
      brightness: brightness,
      colorScheme: colors,
      textTheme: textTheme ?? _standardText(colors.onSurface),
      linkColor: linkColor,
      cardColor: cardColor,
      dividerColor: dividerColor ?? colors.outline,
      hoverColor:
          hoverColor ??
          (brightness == Brightness.dark
              ? const Color(0x0AFFFFFF)
              : const Color(0x0A000000)),
      extensions: extensions.isEmpty
          ? const {}
          : Map.unmodifiable({
              for (final extension in extensions)
                extension.runtimeType: extension,
            }),
    );
  }

  const RenderThemeData._({
    required this.platform,
    required this.brightness,
    required this.colorScheme,
    required this.textTheme,
    required Color? linkColor,
    required this.cardColor,
    required this.dividerColor,
    required this.hoverColor,
    required this.extensions,
  }) : _linkColor = linkColor;

  final TargetPlatform platform;
  final Brightness brightness;
  final RenderColorRoles colorScheme;
  final RenderTextStyles textTheme;
  final Color? _linkColor;

  /// 正文链接、提及与配套图标的前景。未指定时始终跟随当前主题主色。
  Color get linkColor => _linkColor ?? colorScheme.primary;

  final Color? cardColor;
  final Color dividerColor;
  final Color hoverColor;
  final Map<Type, RenderStyleExtension> extensions;
  T? extension<T extends RenderStyleExtension<dynamic>>() =>
      extensions[T] as T?;

  RenderThemeData copyWith({
    TargetPlatform? platform,
    RenderColorRoles? colorScheme,
    RenderTextStyles? textTheme,
    Color? linkColor,
    Color? cardColor,
    Color? dividerColor,
    Color? hoverColor,
    Iterable<RenderStyleExtension>? extensions,
  }) => RenderThemeData(
    brightness: brightness,
    platform: platform ?? this.platform,
    colorScheme: colorScheme ?? this.colorScheme,
    textTheme: textTheme ?? this.textTheme,
    linkColor: linkColor ?? _linkColor,
    cardColor: cardColor ?? this.cardColor,
    dividerColor: dividerColor ?? this.dividerColor,
    hoverColor: hoverColor ?? this.hoverColor,
    extensions: extensions ?? this.extensions.values,
  );

  static RenderColorRoles standardColors({
    Brightness brightness = Brightness.light,
    Color? primary,
  }) {
    final dark = brightness == Brightness.dark;
    return (
      primary:
          primary ?? (dark ? const Color(0xFFD0BCFF) : const Color(0xFF6750A4)),
      onPrimary: dark ? const Color(0xFF381E72) : const Color(0xFFFFFFFF),
      primaryContainer: dark
          ? const Color(0xFF4F378B)
          : const Color(0xFFEADDFF),
      onPrimaryContainer: dark
          ? const Color(0xFFEADDFF)
          : const Color(0xFF4F378B),
      secondary: dark ? const Color(0xFFCCC2DC) : const Color(0xFF625B71),
      tertiary: dark ? const Color(0xFFEFB8C8) : const Color(0xFF7D5260),
      surface: dark ? const Color(0xFF141218) : const Color(0xFFFEF7FF),
      onSurface: dark ? const Color(0xFFE6E0E9) : const Color(0xFF1D1B20),
      onSurfaceVariant: dark
          ? const Color(0xFFCAC4D0)
          : const Color(0xFF49454F),
      surfaceContainerLow: dark
          ? const Color(0xFF1D1B20)
          : const Color(0xFFF7F2FA),
      surfaceContainerHigh: dark
          ? const Color(0xFF2B2930)
          : const Color(0xFFECE6F0),
      surfaceContainerHighest: dark
          ? const Color(0xFF36343B)
          : const Color(0xFFE6E0E9),
      outline: dark ? const Color(0xFF938F99) : const Color(0xFF79747E),
      outlineVariant: dark ? const Color(0xFF49454F) : const Color(0xFFCAC4D0),
      error: dark ? const Color(0xFFF2B8B5) : const Color(0xFFB3261E),
      errorContainer: dark ? const Color(0xFF8C1D18) : const Color(0xFFF9DEDC),
      onError: dark ? const Color(0xFF601410) : const Color(0xFFFFFFFF),
    );
  }

  static RenderTextStyles _standardText(Color foreground) {
    TextStyle style(
      double size,
      double height,
      double spacing, {
      bool medium = false,
    }) => TextStyle(
      inherit: false,
      fontFamily: 'Roboto',
      color: foreground,
      fontSize: size,
      fontWeight: medium ? FontWeight.w500 : FontWeight.w400,
      letterSpacing: spacing,
      textBaseline: TextBaseline.alphabetic,
      height: height,
      leadingDistribution: TextLeadingDistribution.even,
      decoration: TextDecoration.none,
      decorationColor: foreground,
    );
    return (
      bodyMedium: style(14, 1.43, .25),
      bodySmall: style(12, 1.33, .4),
      labelLarge: style(14, 1.43, .1, medium: true),
      labelMedium: style(12, 1.33, .5, medium: true),
      labelSmall: style(11, 1.45, .5, medium: true),
      titleMedium: style(16, 1.5, .15, medium: true),
      titleSmall: style(14, 1.43, .1, medium: true),
    );
  }
}

/// 在内容的实际挂载点解析主题，使局部覆盖、浮层和内嵌编辑器能各自跟随宿主。
class RenderTheme extends InheritedTheme {
  const RenderTheme({
    super.key,
    required RenderThemeData this.data,
    required super.child,
  }) : resolve = null;
  const RenderTheme.resolve({
    super.key,
    required RenderThemeData Function(BuildContext) this.resolve,
    required super.child,
  }) : data = null;

  final RenderThemeData? data;
  final RenderThemeData Function(BuildContext context)? resolve;
  static final _defaults = <(TargetPlatform, Brightness), RenderThemeData>{};

  static RenderThemeData of(BuildContext context) {
    final theme = context.dependOnInheritedWidgetOfExactType<RenderTheme>();
    if (theme != null) return theme.data ?? theme.resolve!(context);
    final brightness =
        MediaQuery.maybePlatformBrightnessOf(context) ?? Brightness.light;
    final platform = defaultTargetPlatform;
    return _defaults.putIfAbsent((
      platform,
      brightness,
    ), () => RenderThemeData(platform: platform, brightness: brightness));
  }

  @override
  bool updateShouldNotify(RenderTheme oldWidget) =>
      oldWidget.data != data || oldWidget.resolve != resolve;

  @override
  Widget wrap(BuildContext context, Widget child) => data != null
      ? RenderTheme(data: data!, child: child)
      : RenderTheme.resolve(resolve: resolve!, child: child);
}
