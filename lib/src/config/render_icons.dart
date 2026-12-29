import 'package:flutter/widgets.dart';
import 'render_theme.dart';

/// 宿主按内容含义提供图标。未注入主题扩展时沿用渲染器原来的字形。
enum FluxdoRenderGlyph {
  about(IconData(0xf816, fontFamily: 'MaterialIcons')),
  add(
    IconData(0xf537, fontFamily: 'MaterialIcons'),
    IconData(0xe047, fontFamily: 'MaterialIcons'),
  ),
  addPhoto(IconData(0xee48, fontFamily: 'MaterialIcons')),
  alignCenter(IconData(0xf785, fontFamily: 'MaterialIcons')),
  alignLeft(IconData(0xf787, fontFamily: 'MaterialIcons')),
  alignRight(IconData(0xf788, fontFamily: 'MaterialIcons')),
  article(
    IconData(0xf0172, fontFamily: 'MaterialIcons', matchTextDirection: true),
  ),
  audio(IconData(0xf593, fontFamily: 'MaterialIcons')),
  back(IconData(0xf572, fontFamily: 'MaterialIcons', matchTextDirection: true)),
  blockSpoiler(IconData(0xf4a0, fontFamily: 'MaterialIcons')),
  bold(IconData(0xe2af, fontFamily: 'MaterialIcons')),
  boxChecked(IconData(0xf633, fontFamily: 'MaterialIcons')),
  boxUnchecked(IconData(0xf632, fontFamily: 'MaterialIcons')),
  cancelCircle(IconData(0xf647, fontFamily: 'MaterialIcons')),
  carousel(IconData(0xf491, fontFamily: 'MaterialIcons')),
  check(IconData(0xf636, fontFamily: 'MaterialIcons')),
  checkCircle(IconData(0xf635, fontFamily: 'MaterialIcons')),
  chevronDown(
    IconData(0xf720, fontFamily: 'MaterialIcons'),
    IconData(0xe098, fontFamily: 'MaterialIcons'),
  ),
  chevronLeft(
    IconData(0xf63a, fontFamily: 'MaterialIcons', matchTextDirection: true),
  ),
  chevronRight(
    IconData(0xf63b, fontFamily: 'MaterialIcons', matchTextDirection: true),
    IconData(0xe15f, fontFamily: 'MaterialIcons', matchTextDirection: true),
  ),
  clock(IconData(0xf012b, fontFamily: 'MaterialIcons')),
  compose(IconData(0xf00d, fontFamily: 'MaterialIcons')),
  copy(IconData(0xf66c, fontFamily: 'MaterialIcons')),
  debug(IconData(0xf5f1, fontFamily: 'MaterialIcons')),
  down(IconData(0xf575, fontFamily: 'MaterialIcons')),
  download(IconData(0xe551, fontFamily: 'MaterialIcons')),
  dragHandle(IconData(0xe207, fontFamily: 'MaterialIcons')),
  expand(IconData(0xf0032, fontFamily: 'MaterialIcons')),
  film(IconData(0xf8e7, fontFamily: 'MaterialIcons')),
  folder(IconData(0xf091, fontFamily: 'MaterialIcons')),
  forward(
    IconData(0xf57a, fontFamily: 'MaterialIcons', matchTextDirection: true),
  ),
  grid(IconData(0xf7c4, fontFamily: 'MaterialIcons')),
  hash(IconData(0xf0216, fontFamily: 'MaterialIcons')),
  help(IconData(0xf7e5, fontFamily: 'MaterialIcons', matchTextDirection: true)),
  idea(IconData(0xf03a0, fontFamily: 'MaterialIcons')),
  imageBroken(IconData(0xeeff, fontFamily: 'MaterialIcons')),
  italic(IconData(0xe2b6, fontFamily: 'MaterialIcons')),
  lab(IconData(0xf85e, fontFamily: 'MaterialIcons', matchTextDirection: true)),
  lightning(IconData(0xf68b, fontFamily: 'MaterialIcons')),
  listView(
    IconData(0xe2b8, fontFamily: 'MaterialIcons', matchTextDirection: true),
  ),
  moreHoriz(IconData(0xf8d9, fontFamily: 'MaterialIcons')),
  network(
    IconData(0xf00c6, fontFamily: 'MaterialIcons'),
    IconData(0xe4f0, fontFamily: 'MaterialIcons'),
  ),
  note(IconData(0xf030f, fontFamily: 'MaterialIcons')),
  numberedList(IconData(0xe2b9, fontFamily: 'MaterialIcons')),
  openInNew(
    IconData(0xf0034, fontFamily: 'MaterialIcons', matchTextDirection: true),
  ),
  photo(IconData(0xf120, fontFamily: 'MaterialIcons')),
  play(IconData(0xf00a0, fontFamily: 'MaterialIcons')),
  playCircle(IconData(0xf00a2, fontFamily: 'MaterialIcons')),
  poll(IconData(0xf5a9, fontFamily: 'MaterialIcons')),
  quote(
    IconData(0xf796, fontFamily: 'MaterialIcons'),
    IconData(0xe2bc, fontFamily: 'MaterialIcons'),
  ),
  sourceCode(
    IconData(0xf653, fontFamily: 'MaterialIcons'),
    IconData(0xe176, fontFamily: 'MaterialIcons'),
  ),
  strikethrough(IconData(0xe611, fontFamily: 'MaterialIcons')),
  tableOfContents(
    IconData(0xf023e, fontFamily: 'MaterialIcons', matchTextDirection: true),
  ),
  tag(IconData(0xf353, fontFamily: 'MaterialIcons')),
  textLines(
    IconData(0xf01eb, fontFamily: 'MaterialIcons', matchTextDirection: true),
  ),
  todo(IconData(0xf635, fontFamily: 'MaterialIcons')),
  trash(IconData(0xf696, fontFamily: 'MaterialIcons')),
  up(IconData(0xf57e, fontFamily: 'MaterialIcons')),
  video(IconData(0xf488, fontFamily: 'MaterialIcons')),
  warning(IconData(0xf02a0, fontFamily: 'MaterialIcons'));

  const FluxdoRenderGlyph(this._icon, [this._plain]);
  final IconData _icon;
  final IconData? _plain;
}

typedef FluxdoRenderIconBuilder =
    Widget Function(FluxdoRenderGlyph glyph, {double? size, Color? color});

/// 通过 ThemeData.extensions 统一替换阅读和编辑界面的内置图标。
@immutable
class FluxdoRenderIcons extends RenderStyleExtension<FluxdoRenderIcons> {
  const FluxdoRenderIcons({required this.builder});

  final FluxdoRenderIconBuilder builder;

  @override
  FluxdoRenderIcons copyWith({FluxdoRenderIconBuilder? builder}) =>
      FluxdoRenderIcons(builder: builder ?? this.builder);

  @override
  FluxdoRenderIcons lerp(FluxdoRenderIcons? other, double t) =>
      other == null || t < .5 ? this : other;
}

/// 在实际挂载位置读主题，缓存的 WidgetSpan 也能跟随宿主主题切换。
class RenderIcon extends StatelessWidget {
  const RenderIcon(
    this.glyph, {
    super.key,
    this.size,
    this.color,
    this.applyTextScaling,
    this.plain = false,
  });

  final FluxdoRenderGlyph glyph;
  final double? size;
  final Color? color;
  final bool? applyTextScaling;

  /// 仅影响独立运行时的默认字形，不改变宿主收到的图标含义。
  final bool plain;

  @override
  Widget build(BuildContext context) {
    final icons = RenderTheme.of(context).extension<FluxdoRenderIcons>();
    if (icons != null) return icons.builder(glyph, size: size, color: color);
    return Icon(
      plain ? glyph._plain ?? glyph._icon : glyph._icon,
      size: size,
      color: color,
      applyTextScaling: applyTextScaling,
    );
  }
}
