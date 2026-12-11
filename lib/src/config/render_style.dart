import 'package:material_ui/material_ui.dart';

/// 表格视觉风格。
enum FluxdoTableStyle {
  /// 极简横线（默认）：无外框与列竖线，仅以 1px 横线分隔。
  minimal,

  /// 卡片网格：圆角外框、灰底表头与通高列分隔竖线。
  card,
}

/// 表格列宽分配方式。
enum FluxdoTableWidthMode {
  /// 自适应（默认）：按浏览器 `table-layout: auto` 根据内容与视口分配列宽。
  auto,

  /// 固定限宽：单列限制在紧凑宽度范围内，超宽时横向滚动。
  fixed,
}

/// 渲染引擎的排版风格：标题字体、引用块外观、表格风格等随宿主主题变化的版式。
///
/// 宿主通过 `ThemeData.extensions` 注入；未注入时取默认值，外观与引入
/// 本类之前一致。子包只依赖 Flutter，不感知宿主的主题系统。
@immutable
class FluxdoRenderStyle extends ThemeExtension<FluxdoRenderStyle> {
  const FluxdoRenderStyle({
    this.headingFontFamily,
    this.headingFontFamilyFallback,
    this.quoteBackground = true,
    this.quoteBarWidth = 4,
    this.tableStyle = FluxdoTableStyle.minimal,
    this.tableWidthMode = FluxdoTableWidthMode.auto,
  });

  static const FluxdoRenderStyle standard = FluxdoRenderStyle();

  /// 正文标题（h1–h6）字体，null 跟随正文。
  final String? headingFontFamily;

  /// 标题字体的回退链（补标题字体缺的字），null 跟随正文。
  final List<String>? headingFontFamilyFallback;

  /// 引用块是否带浅色底；关闭时只留左侧竖条。
  final bool quoteBackground;

  /// 引用块左侧竖条宽度。
  final double quoteBarWidth;

  /// 表格视觉风格。
  final FluxdoTableStyle tableStyle;

  /// 表格列宽分配方式。
  final FluxdoTableWidthMode tableWidthMode;

  /// [theme] 注入的排版风格，未注入时为 [standard]。
  static FluxdoRenderStyle of(ThemeData theme) =>
      theme.extension<FluxdoRenderStyle>() ?? standard;

  /// 给标题样式套上标题字体。
  TextStyle applyHeading(TextStyle style) {
    final family = headingFontFamily;
    if (family == null) return style;
    return style.copyWith(
      fontFamily: family,
      fontFamilyFallback: [
        ...?headingFontFamilyFallback,
        ?style.fontFamily,
        ...?style.fontFamilyFallback,
      ],
    );
  }

  @override
  FluxdoRenderStyle copyWith({
    String? headingFontFamily,
    List<String>? headingFontFamilyFallback,
    bool? quoteBackground,
    double? quoteBarWidth,
    FluxdoTableStyle? tableStyle,
    FluxdoTableWidthMode? tableWidthMode,
  }) => FluxdoRenderStyle(
    headingFontFamily: headingFontFamily ?? this.headingFontFamily,
    headingFontFamilyFallback:
        headingFontFamilyFallback ?? this.headingFontFamilyFallback,
    quoteBackground: quoteBackground ?? this.quoteBackground,
    quoteBarWidth: quoteBarWidth ?? this.quoteBarWidth,
    tableStyle: tableStyle ?? this.tableStyle,
    tableWidthMode: tableWidthMode ?? this.tableWidthMode,
  );

  /// 版式是离散选择，主题切换时整体换档。
  @override
  FluxdoRenderStyle lerp(covariant FluxdoRenderStyle? other, double t) =>
      other == null || t < 0.5 ? this : other;

  @override
  bool operator ==(Object other) =>
      other is FluxdoRenderStyle &&
      other.headingFontFamily == headingFontFamily &&
      _listEquals(other.headingFontFamilyFallback, headingFontFamilyFallback) &&
      other.quoteBackground == quoteBackground &&
      other.quoteBarWidth == quoteBarWidth &&
      other.tableStyle == tableStyle &&
      other.tableWidthMode == tableWidthMode;

  @override
  int get hashCode => Object.hash(
    headingFontFamily,
    headingFontFamilyFallback == null
        ? null
        : Object.hashAll(headingFontFamilyFallback!),
    quoteBackground,
    quoteBarWidth,
    tableStyle,
    tableWidthMode,
  );

  static bool _listEquals(List<String>? a, List<String>? b) {
    if (identical(a, b)) return true;
    if (a == null || b == null || a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}
