import 'package:flutter/widgets.dart';
import 'package:fluxdo_render/preview.dart';

import 'gallery_frame.dart';
import 'package:fluxdo_render/fluxdo_render.dart';

import 'editor_demo_page.dart';

void main() {
  runApp(const GalleryApp());
}

class GalleryApp extends StatefulWidget {
  const GalleryApp({super.key});

  @override
  State<GalleryApp> createState() => _GalleryAppState();
}

class _GalleryAppState extends State<GalleryApp> {
  final _hero = HeroController();
  Brightness? _override;

  void toggle(Brightness current) {
    setState(
      () => _override = current == Brightness.light
          ? Brightness.dark
          : Brightness.light,
    );
  }

  @override
  Widget build(BuildContext context) {
    return WidgetsApp(
      title: 'fluxdo_render gallery',
      color: const Color(0xFF6750A4),
      debugShowCheckedModeBanner: false,
      navigatorObservers: [_hero],
      pageRouteBuilder: <T>(settings, builder) =>
          galleryRoute<T>(builder: builder, settings: settings),
      builder: (context, child) => RenderTheme(
        data: RenderThemeData(
          brightness: _override ?? MediaQuery.platformBrightnessOf(context),
        ),
        child: child!,
      ),
      home: const GalleryPage(),
    );
  }
}

class GalleryPage extends StatefulWidget {
  const GalleryPage({super.key});

  @override
  State<GalleryPage> createState() => _GalleryPageState();
}

class _GalleryPageState extends State<GalleryPage> {
  late final Map<String, List<FixtureEntry>> _grouped;
  FixtureEntry? _selected;

  @override
  void initState() {
    super.initState();
    _grouped = groupByNodeType(allFixtures);
    final sortedKeys = _grouped.keys.toList()..sort();
    if (sortedKeys.isNotEmpty) {
      _selected = _grouped[sortedKeys.first]!.first;
    }
  }

  @override
  Widget build(BuildContext context) {
    final brightness = RenderTheme.of(context).brightness;
    return GalleryFrame(
      appBar: GalleryTitle(
        title: Text('fluxdo_render gallery · ${allFixtures.length} fixtures'),
        actions: [
          ContentButton(
            tooltip: '编辑内核 M1 demo',
            icon: const Icon(IconData(0xf04f6, fontFamily: 'MaterialIcons')),
            onPressed: () => Navigator.of(
              context,
            ).push(galleryRoute(builder: (_) => const EditorDemoPage())),
          ),
          ContentButton(
            tooltip: 'Toggle theme',
            icon: Icon(
              brightness == Brightness.light
                  ? const IconData(0xe1b0, fontFamily: 'MaterialIcons')
                  : const IconData(0xe37a, fontFamily: 'MaterialIcons'),
            ),
            onPressed: () => context
                .findAncestorStateOfType<_GalleryAppState>()!
                .toggle(brightness),
          ),
        ],
      ),
      body: Row(
        children: [
          SizedBox(
            width: 260,
            child: _FixtureNav(
              grouped: _grouped,
              selected: _selected,
              onSelect: (f) => setState(() => _selected = f),
            ),
          ),
          Container(
            width: 1,
            color: RenderTheme.of(context).colorScheme.outlineVariant,
          ),
          Expanded(
            child: _selected == null
                ? const Center(child: Text('Select a fixture'))
                : _FixtureDetail(fixture: _selected!),
          ),
        ],
      ),
    );
  }
}

class _FixtureNav extends StatelessWidget {
  const _FixtureNav({
    required this.grouped,
    required this.selected,
    required this.onSelect,
  });

  final Map<String, List<FixtureEntry>> grouped;
  final FixtureEntry? selected;
  final ValueChanged<FixtureEntry> onSelect;

  @override
  Widget build(BuildContext context) {
    final theme = RenderTheme.of(context);
    final groupKeys = grouped.keys.toList()..sort();
    return ListView(
      children: [
        for (final key in groupKeys) ...[
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
            child: Text(
              '$key · ${grouped[key]!.length}',
              style: theme.textTheme.labelMedium?.copyWith(
                color: theme.colorScheme.primary,
                fontWeight: FontWeight.bold,
              ),
            ),
          ),
          for (final f in grouped[key]!)
            Semantics(
              selected: identical(f, selected),
              button: true,
              child: ContentAction(
                onTap: () => onSelect(f),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 10,
                  ),
                  color: identical(f, selected)
                      ? theme.colorScheme.primaryContainer
                      : null,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        f.relativePath.split('/').last.replaceAll('.html', ''),
                        style: const TextStyle(fontSize: 13),
                      ),
                      if (f.edgeCase)
                        const Text(
                          'edge case',
                          style: TextStyle(
                            fontSize: 11,
                            color: RenderSwatches.orange,
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ],
    );
  }
}

class _FixtureDetail extends StatefulWidget {
  const _FixtureDetail({required this.fixture});

  final FixtureEntry fixture;

  @override
  State<_FixtureDetail> createState() => _FixtureDetailState();
}

class _FixtureDetailState extends State<_FixtureDetail> {
  final _parser = ParagraphParser();

  late List<BlockNode> _nodes;
  int _parseUs = 0;

  @override
  void initState() {
    super.initState();
    _reparse();
  }

  @override
  void didUpdateWidget(covariant _FixtureDetail oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.fixture.relativePath != widget.fixture.relativePath) {
      _reparse();
    }
  }

  void _reparse() {
    final sw = Stopwatch()..start();
    _nodes = _parser.parse(widget.fixture.html);
    sw.stop();
    _parseUs = sw.elapsedMicroseconds;
  }

  @override
  Widget build(BuildContext context) {
    final theme = RenderTheme.of(context);
    final f = widget.fixture;
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Text(
          f.relativePath,
          style: theme.textTheme.titleMedium?.copyWith(fontSize: 22),
        ),
        const SizedBox(height: 4),
        if (f.notes.isNotEmpty) ...[
          Text(
            f.notes,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
              fontStyle: FontStyle.italic,
            ),
          ),
          const SizedBox(height: 8),
        ],
        Wrap(
          spacing: 8,
          runSpacing: 4,
          children: [
            _Metric(
              avatar: const Icon(
                IconData(
                  0xe364,
                  fontFamily: 'MaterialIcons',
                  matchTextDirection: true,
                ),
                size: 16,
              ),
              label: Text(f.nodeType),
            ),
            _Metric(
              avatar: const Icon(
                IconData(0xe5e0, fontFamily: 'MaterialIcons'),
                size: 16,
              ),
              label: Text('parse $_parseUs µs'),
            ),
            _Metric(
              avatar: const Icon(
                IconData(0xee36, fontFamily: 'MaterialIcons'),
                size: 16,
              ),
              label: Text('${_nodes.length} block nodes'),
            ),
            if (f.edgeCase)
              const _Metric(
                avatar: Icon(
                  IconData(0xe6cc, fontFamily: 'MaterialIcons'),
                  size: 16,
                ),
                label: Text('edge case'),
              ),
          ],
        ),
        const SizedBox(height: 16),

        _SectionCard(
          title: 'Rendered',
          icon: const IconData(0xe6bd, fontFamily: 'MaterialIcons'),
          child: Container(
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              border: Border.all(
                color: theme.colorScheme.outlineVariant.withValues(alpha: 0.5),
              ),
              borderRadius: BorderRadius.circular(8),
            ),
            child: FluxdoRender(
              cookedHtml: f.html,
              linkHandler: (ctx, href) {
                GalleryFrame.notify(ctx, 'link tapped: $href');
              },
              emojiImageBuilder: _galleryEmojiBuilder,
              mentionTapHandler: (ctx, username, href) {
                GalleryFrame.notify(ctx, 'mention tapped: @$username ($href)');
              },
              imageContentBuilder: _galleryImageBuilder,
              footnoteTapHandler: (ctx, fnId, contentHtml) {
                showEditorPrompt(
                  context: ctx,
                  builder: (_) => EditorPrompt(
                    title: Text('Footnote $fnId'),
                    // demo 里直接展示原始 HTML;主项目接入会再走一遍
                    // FluxdoRender 渲染成富文本。
                    content: SingleChildScrollView(
                      child: Text(contentHtml ?? '(无内容)'),
                    ),
                    actions: [
                      ContentButton(
                        onPressed: () => Navigator.of(ctx).pop(),
                        child: const Text('Close'),
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
        ),

        _SectionCard(
          title: 'Cooked HTML source',
          icon: const IconData(0xe176, fontFamily: 'MaterialIcons'),
          initiallyExpanded: false,
          child: GallerySource(
            f.html,
            style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
          ),
        ),

        _SectionCard(
          title: 'Node tree',
          icon: const IconData(0xe044, fontFamily: 'MaterialIcons'),
          initiallyExpanded: false,
          child: GallerySource(
            _formatNodeTree(_nodes),
            style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
          ),
        ),

        if (f.source.isNotEmpty)
          _SectionCard(
            title: 'Source',
            icon: const IconData(0xe380, fontFamily: 'MaterialIcons'),
            initiallyExpanded: false,
            child: GallerySource(
              f.source,
              style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
            ),
          ),
      ],
    );
  }
}

String _formatNodeTree(List<BlockNode> nodes) {
  final buf = StringBuffer();
  for (final n in nodes) {
    _writeNode(buf, n, 0);
  }
  return buf.toString();
}

void _writeNode(StringBuffer buf, BlockNode node, int indent) {
  final pad = '  ' * indent;
  switch (node) {
    case ParagraphNode():
      buf.writeln('$pad$node');
      for (final inline in node.inlines) {
        _writeInline(buf, inline, indent + 1);
      }
    case HeadingNode():
      buf.writeln('$pad$node');
      for (final inline in node.inlines) {
        _writeInline(buf, inline, indent + 1);
      }
    case ListNode():
      buf.writeln('$pad$node');
      for (int i = 0; i < node.items.length; i++) {
        final item = node.items[i];
        buf.writeln(
          '$pad  [$i] ${item.inlines.length} inlines'
          '${item.children == null ? "" : ", ${item.children!.length} children"}',
        );
        for (final inline in item.inlines) {
          _writeInline(buf, inline, indent + 2);
        }
        if (item.children != null) {
          for (final sub in item.children!) {
            _writeNode(buf, sub, indent + 2);
          }
        }
      }
    case BlockquoteNode():
      buf.writeln('$pad$node');
      for (final child in node.children) {
        _writeNode(buf, child, indent + 1);
      }
    case HorizontalRuleNode():
      buf.writeln('$pad$node');
    case BlankLineNode():
      buf.writeln('$pad$node');
    case CodeBlockNode():
      buf.writeln('$pad$node');
    case QuoteCardNode():
      buf.writeln('$pad$node');
      for (final child in node.children) {
        _writeNode(buf, child, indent + 1);
      }
    case SpoilerBlockNode():
      buf.writeln('$pad$node');
      for (final child in node.children) {
        _writeNode(buf, child, indent + 1);
      }
    case OneboxNode():
      buf.writeln('$pad$node');
    case DetailsNode():
      buf.writeln('$pad$node');
      for (final child in node.children) {
        _writeNode(buf, child, indent + 1);
      }
    case CalloutNode():
      buf.writeln('$pad$node');
      for (final child in node.children) {
        _writeNode(buf, child, indent + 1);
      }
    case ImageGridNode():
      buf.writeln('$pad$node');
    case FootnotesSectionNode():
      buf.writeln('$pad$node');
    case LazyVideoNode():
      buf.writeln('$pad$node');
    case IframeNode():
      buf.writeln('$pad$node');
    case TableNode():
      buf.writeln('$pad$node');
    case PluginBlockNode():
      buf.writeln(
        '${pad}PluginBlockNode(${node.kind.name}, ${node.attributes})',
      );
      for (final row in node.calendarRows) {
        buf.writeln('$pad  ${row.title} ${row.start.date}');
      }
    case PolicyNode():
      buf.writeln('$pad$node');
      for (final child in node.children) {
        _writeNode(buf, child, indent + 1);
      }
    case MathBlockNode():
      buf.writeln('$pad$node');
    case PollNode():
      buf.writeln('$pad$node');
    case ChatTranscriptNode():
      buf.writeln('$pad$node');
    case VideoNode():
      buf.writeln('$pad$node');
    case AudioNode():
      buf.writeln('$pad$node');
    case SvgNode():
      buf.writeln('$pad$node');
    case DefinitionListNode():
      buf.writeln('$pad$node');
  }
}

void _writeInline(StringBuffer buf, InlineNode node, int indent) {
  final pad = '  ' * indent;
  switch (node) {
    case TextRun():
      buf.writeln('$pad$node');
    case EmRun(:final children):
      buf.writeln('${pad}EmRun');
      for (final c in children) {
        _writeInline(buf, c, indent + 1);
      }
    case StrongRun(:final children):
      buf.writeln('${pad}StrongRun');
      for (final c in children) {
        _writeInline(buf, c, indent + 1);
      }
    case StyledRun(:final kind, :final children):
      buf.writeln('${pad}StyledRun($kind)');
      for (final c in children) {
        _writeInline(buf, c, indent + 1);
      }
    case ColoredRun(:final color, :final background, :final children):
      buf.writeln('${pad}ColoredRun(color: $color, bg: $background)');
      for (final c in children) {
        _writeInline(buf, c, indent + 1);
      }
    case LineBreakRun():
      buf.writeln('${pad}LineBreakRun');
    case LinkRun(:final href, :final children):
      buf.writeln('${pad}LinkRun($href)');
      for (final c in children) {
        _writeInline(buf, c, indent + 1);
      }
    case InlineCodeRun(:final text):
      buf.writeln('${pad}InlineCodeRun(${text.length} chars): $text');
    case EmojiRun(:final name, :final url, :final isOnlyEmoji):
      buf.writeln('${pad}EmojiRun(:$name:${isOnlyEmoji ? " only" : ""}) $url');
    case MentionRun(:final username, :final href, :final statusEmoji):
      buf.writeln('${pad}MentionRun(@$username -> $href)');
      if (statusEmoji != null) {
        _writeInline(buf, statusEmoji, indent + 1);
      }
    case ImageRun(:final src, :final alt, :final width, :final height):
      buf.writeln(
        '${pad}ImageRun($src${width == null ? "" : " ${width}x$height"}'
        '${alt.isEmpty ? "" : " alt=$alt"})',
      );
    case SpoilerRun(:final children):
      buf.writeln('${pad}SpoilerRun');
      for (final c in children) {
        _writeInline(buf, c, indent + 1);
      }
    case FootnoteRefRun():
      buf.writeln('$pad$node');
    case ChecklistRun():
      buf.writeln('${pad}ChecklistRun(checked=${node.checked})');
    case LocalDateRun():
      buf.writeln('$pad$node');
    case ClickCountRun():
      buf.writeln('$pad$node');
    case MathInlineRun():
      buf.writeln('$pad$node');
    case SizedRun(:final scale, :final children):
      buf.writeln('${pad}SizedRun(x$scale)');
      for (final c in children) {
        _writeInline(buf, c, indent + 1);
      }
  }
}

class _Metric extends StatelessWidget {
  const _Metric({required this.avatar, required this.label});
  final Widget avatar;
  final Widget label;
  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
    decoration: ShapeDecoration(
      shape: const StadiumBorder(),
      color: RenderTheme.of(context).colorScheme.surfaceContainerHigh,
    ),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        avatar,
        const SizedBox(width: 6),
        Flexible(child: label),
      ],
    ),
  );
}

class _SectionCard extends StatefulWidget {
  const _SectionCard({
    required this.title,
    required this.icon,
    required this.child,
    this.initiallyExpanded = true,
  });

  final String title;
  final IconData icon;
  final Widget child;
  final bool initiallyExpanded;

  @override
  State<_SectionCard> createState() => _SectionCardState();
}

class _SectionCardState extends State<_SectionCard> {
  late bool _expanded = widget.initiallyExpanded;
  @override
  Widget build(BuildContext context) => Container(
    margin: const EdgeInsets.only(bottom: 12),
    clipBehavior: Clip.antiAlias,
    decoration: BoxDecoration(
      color: RenderTheme.of(context).colorScheme.surfaceContainerLow,
      borderRadius: context.renderShapes.borderRadius(16),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Semantics(
          expanded: _expanded,
          child: ContentAction(
            onTap: () => setState(() => _expanded = !_expanded),
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Row(
                children: [
                  Icon(widget.icon),
                  const SizedBox(width: 12),
                  Expanded(child: Text(widget.title)),
                  RotatedBox(
                    quarterTurns: _expanded ? 2 : 0,
                    child: const Icon(
                      IconData(0xf720, fontFamily: 'MaterialIcons'),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        if (_expanded)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            child: widget.child,
          ),
      ],
    ),
  );
}

/// Gallery 内置 emoji builder。
///
/// fixture 用的 emoji 名映射到 Unicode 字符,系统字体直出
/// (macOS Apple Color Emoji / Windows Segoe UI Emoji / Linux Noto Color
/// Emoji)。这样不联网也能展示真 emoji,避免子包 fallback chip 出现。
///
/// 自定义 emoji(如 :bili_114:)没有 Unicode 对应,fall through 到子包
/// defaultEmojiImageBuilder 的 chip 占位 —— 那是合理的演示场景。
Widget _galleryEmojiBuilder(BuildContext context, EmojiRun emoji, double size) {
  final unicode = _emojiUnicode[emoji.name];
  if (unicode == null) {
    return defaultEmojiImageBuilder(context, emoji, size);
  }
  return SizedBox(
    width: size,
    height: size,
    child: Center(
      child: Text(unicode, style: TextStyle(fontSize: size, height: 1.0)),
    ),
  );
}

/// fixture 用到的 emoji 名 → Unicode 映射。
/// 新增 fixture 用到新 emoji 时在这里补充即可。
const _emojiUnicode = <String, String>{
  'heart': '❤️',
  'smile': '\u{1F642}',
  'fire': '\u{1F525}',
  'tada': '\u{1F389}',
  'star': '⭐',
};

/// Gallery 内置 image builder。
///
/// fixture 全用假 URL(`example.com/upload/...`),Image.network 必然失败 ——
/// 这里直接画一个纯绘制 placeholder(渐变色块 + 图标 + alt 文本 + 标号),
/// 不发任何网络请求,看着也比 broken-image 像样。
///
/// **演示 tap → 大图 + Hero 动画**:点击 placeholder 推一个全屏 Route,
/// Hero tag 用 `'gallery_img_${image.indexInPost}'`(主项目接入时会用
/// `'post_${post.id}_img_${image.indexInPost}'` 避免不同 post 冲突)。
///
/// 主项目接入时会换成 discourseImageProvider + LazyImage + 长按菜单 +
/// 真正的 DiscourseImageUtils.openViewer。
Widget _galleryImageBuilder(
  BuildContext context,
  ImageRun image,
  int totalImagesInPost,
) {
  final heroTag = 'gallery_img_${image.indexInPost}';
  final scheme = RenderTheme.of(context).colorScheme;
  final width = image.width ?? 160;
  final height = image.height ?? 100;
  return GestureDetector(
    onTap: () {
      Navigator.of(context).push(
        galleryRoute<void>(
          builder: (ctx) => _GalleryImageViewerPage(
            image: image,
            heroTag: heroTag,
            totalImagesInPost: totalImagesInPost,
          ),
        ),
      );
    },
    child: Hero(
      tag: heroTag,
      child: Container(
        width: width,
        height: height,
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [
              scheme.primaryContainer,
              Color.lerp(scheme.surface, scheme.tertiary, .25)!,
            ],
          ),
          borderRadius: BorderRadius.circular(6),
          border: Border.all(color: scheme.outline.withValues(alpha: 0.3)),
        ),
        padding: const EdgeInsets.all(6),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Icon(
              const IconData(0xf120, fontFamily: 'MaterialIcons'),
              size: 24,
              color: scheme.onPrimaryContainer.withValues(alpha: 0.7),
            ),
            if (height >= 60) ...[
              const SizedBox(height: 4),
              Text(
                image.alt.isEmpty ? 'image' : image.alt,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 10,
                  color: scheme.onPrimaryContainer.withValues(alpha: 0.8),
                ),
              ),
            ],
            if (height >= 80) ...[
              Text(
                '#${image.indexInPost + 1}/$totalImagesInPost · '
                '${width.toInt()}×${height.toInt()}',
                style: TextStyle(
                  fontSize: 9,
                  color: scheme.onPrimaryContainer.withValues(alpha: 0.6),
                ),
              ),
            ],
          ],
        ),
      ),
    ),
  );
}

/// Gallery 全屏 image viewer page —— 演示 Hero 动画 + 大图查看。
///
/// 主项目接入时这一层被 DiscourseImageUtils.openViewer 接管(支持滑动
/// 切图 / 缩放 / 下载 / 分享 等)。
class _GalleryImageViewerPage extends StatelessWidget {
  const _GalleryImageViewerPage({
    required this.image,
    required this.heroTag,
    required this.totalImagesInPost,
  });

  final ImageRun image;
  final String heroTag;
  final int totalImagesInPost;

  @override
  Widget build(BuildContext context) {
    final scheme = RenderTheme.of(context).colorScheme;
    return GalleryFrame(
      backgroundColor: RenderSwatches.black,
      appBar: GalleryTitle(
        backgroundColor: RenderSwatches.black54,
        foregroundColor: RenderSwatches.white,
        title: Text('image #${image.indexInPost + 1} / $totalImagesInPost'),
      ),
      body: Center(
        child: Hero(
          tag: heroTag,
          child: Container(
            width: MediaQuery.of(context).size.width * 0.9,
            height: MediaQuery.of(context).size.height * 0.6,
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [
                  scheme.primaryContainer,
                  Color.lerp(scheme.surface, scheme.tertiary, .25)!,
                ],
              ),
              borderRadius: BorderRadius.circular(12),
            ),
            padding: const EdgeInsets.all(20),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(
                  const IconData(0xf120, fontFamily: 'MaterialIcons'),
                  size: 96,
                  color: scheme.onPrimaryContainer.withValues(alpha: 0.7),
                ),
                const SizedBox(height: 12),
                Text(
                  image.alt.isEmpty ? '(no alt)' : image.alt,
                  style: TextStyle(
                    fontSize: 20,
                    color: scheme.onPrimaryContainer,
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  'src: ${image.src}',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 11,
                    color: scheme.onPrimaryContainer.withValues(alpha: 0.7),
                  ),
                ),
                Text(
                  '${(image.width ?? 0).toInt()} × '
                  '${(image.height ?? 0).toInt()}',
                  style: TextStyle(
                    fontSize: 11,
                    color: scheme.onPrimaryContainer.withValues(alpha: 0.7),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
