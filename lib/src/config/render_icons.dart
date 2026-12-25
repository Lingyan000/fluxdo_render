import 'package:material_ui/material_ui.dart';

/// 宿主按内容含义提供图标。未注入主题扩展时沿用渲染器原来的字形。
enum FluxdoRenderGlyph {
  about(Icons.info_rounded),
  add(Icons.add_rounded, Icons.add),
  addPhoto(Icons.add_photo_alternate_outlined),
  alignCenter(Icons.format_align_center_rounded),
  alignLeft(Icons.format_align_left_rounded),
  alignRight(Icons.format_align_right_rounded),
  article(Icons.short_text_rounded),
  audio(Icons.audiotrack_rounded),
  back(Icons.arrow_back_rounded),
  blockSpoiler(Icons.visibility_off_outlined),
  bold(Icons.format_bold),
  boxChecked(Icons.check_box_rounded),
  boxUnchecked(Icons.check_box_outline_blank_rounded),
  cancelCircle(Icons.close_rounded),
  carousel(Icons.view_carousel_outlined),
  check(Icons.check_rounded),
  checkCircle(Icons.check_circle_rounded),
  chevronDown(Icons.expand_more_rounded, Icons.arrow_drop_down),
  chevronLeft(Icons.chevron_left_rounded),
  chevronRight(Icons.chevron_right_rounded, Icons.chevron_right),
  clock(Icons.schedule_rounded),
  compose(Icons.edit_outlined),
  copy(Icons.copy_rounded),
  debug(Icons.bug_report_rounded),
  down(Icons.arrow_downward_rounded),
  download(Icons.save_alt),
  dragHandle(Icons.drag_indicator),
  expand(Icons.open_in_full_rounded),
  film(Icons.movie_rounded),
  folder(Icons.folder_outlined),
  forward(Icons.arrow_forward_rounded),
  grid(Icons.grid_view_rounded),
  hash(Icons.tag_rounded),
  help(Icons.help_rounded),
  idea(Icons.tips_and_updates_rounded),
  imageBroken(Icons.broken_image_outlined),
  italic(Icons.format_italic),
  lab(Icons.list_rounded),
  lightning(Icons.dangerous_rounded),
  listView(Icons.format_list_bulleted),
  moreHoriz(Icons.more_horiz_rounded),
  network(Icons.public_rounded, Icons.public),
  note(Icons.edit_note_rounded),
  numberedList(Icons.format_list_numbered),
  openInNew(Icons.open_in_new_rounded),
  photo(Icons.image_outlined),
  play(Icons.play_arrow_rounded),
  playCircle(Icons.play_circle_outline_rounded),
  poll(Icons.bar_chart_rounded),
  quote(Icons.format_quote_rounded, Icons.format_quote),
  sourceCode(Icons.code_rounded, Icons.code),
  strikethrough(Icons.strikethrough_s),
  tableOfContents(Icons.toc_rounded),
  tag(Icons.sell_outlined),
  textLines(Icons.subject_rounded),
  todo(Icons.check_circle_rounded),
  trash(Icons.delete_outline_rounded),
  up(Icons.arrow_upward_rounded),
  video(Icons.video_library_outlined),
  warning(Icons.warning_amber_rounded);

  const FluxdoRenderGlyph(this._icon, [this._plain]);
  final IconData _icon;
  final IconData? _plain;
}

typedef FluxdoRenderIconBuilder =
    Widget Function(FluxdoRenderGlyph glyph, {double? size, Color? color});

/// 通过 ThemeData.extensions 统一替换阅读和编辑界面的内置图标。
@immutable
class FluxdoRenderIcons extends ThemeExtension<FluxdoRenderIcons> {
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
    final icons = Theme.of(context).extension<FluxdoRenderIcons>();
    if (icons != null) return icons.builder(glyph, size: size, color: color);
    return Icon(
      plain ? glyph._plain ?? glyph._icon : glyph._icon,
      size: size,
      color: color,
      applyTextScaling: applyTextScaling,
    );
  }
}
