import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo_render/fluxdo_render.dart';
import 'package:fluxdo_render/src/config/render_icons.dart' show RenderIcon;

import '../render_test_app.dart';

void main() {
  test('链接色默认跟随主色，显式覆盖可独立复制并参与排版缓存', () {
    final base = RenderThemeData();
    final scheme = RenderThemeData.standardColors(
      primary: RenderSwatches.green,
    );
    expect(base.linkColor, base.colorScheme.primary);
    expect(base.copyWith(colorScheme: scheme).linkColor, scheme.primary);
    final custom = base.copyWith(linkColor: RenderSwatches.teal);
    expect(custom.copyWith(colorScheme: scheme).linkColor, RenderSwatches.teal);
    expect(custom.colorScheme, base.colorScheme);

    final key = FlattenThemeKey.fromTheme;
    expect(key(base), key(base.copyWith(linkColor: base.colorScheme.primary)));
    expect(key(custom), isNot(key(base)));
    expect(key(custom.copyWith()), key(custom));
    expect(key(custom.copyWith()).hashCode, key(custom).hashCode);
  });

  testWidgets('整帖缓存复用等值主题，单独更换链接色时刷新宿主生成的内容', (tester) async {
    final theme = RenderThemeData();
    final builds = <Color>[];
    final post = FluxdoRender(
      cookedHtml: '',
      parsedNodes: const [CodeBlockNode(id: 'code', code: 'demo')],
      codeBlockBuilder: (context, node) {
        builds.add(RenderTheme.of(context).linkColor);
        return Text(node.code);
      },
    );
    for (final color in [
      theme.colorScheme.primary,
      theme.colorScheme.primary,
      RenderSwatches.teal,
    ]) {
      await tester.pumpWidget(
        RenderTestApp(
          theme: theme.copyWith(linkColor: color),
          home: RenderTestPage(body: post),
        ),
      );
    }
    expect(builds, [theme.colorScheme.primary, RenderSwatches.teal]);
  });

  testWidgets('只切换链接色时，原段落的文字和图标一起更新，勾选框保留主色', (tester) async {
    final theme = RenderThemeData();
    final paragraph = InlineSpanText(
      baseStyle: const TextStyle(fontSize: 14),
      inlines: const [
        LinkRun(href: '/t/1', children: [TextRun('链接'), InlineCodeRun('code')]),
        MentionRun(username: 'alice', href: '/u/alice'),
        MentionRun(
          username: 'bob',
          href: '/u/bob',
          statusEmoji: EmojiRun(name: 'smile', url: '/smile.png'),
        ),
        LinkRun(href: '/file', isAttachment: true, children: [TextRun('附件')]),
        LinkRun(
          href: '/tag/demo',
          hashtagRef: 'demo',
          children: [TextRun('#demo')],
        ),
        FootnoteRefRun(number: '1', fnId: 'fn:1'),
        LocalDateRun(date: '2026-01-01', fallbackText: '日期'),
        ChecklistRun(checked: true),
      ],
      emojiImageBuilder: (_, _, size) => SizedBox.square(dimension: size),
    );
    for (final color in [RenderSwatches.teal, RenderSwatches.purple]) {
      await tester.pumpWidget(
        RenderTestApp(
          theme: theme.copyWith(linkColor: color),
          home: RenderTestPage(body: paragraph),
        ),
      );
      final rich = tester.widget<Text>(
        find.byWidgetPredicate((w) => w is Text && w.textSpan != null).first,
      );
      final children = (rich.textSpan! as TextSpan).children!;
      final link = children.first as TextSpan;
      final code = link.children!.last as TextSpan;
      final mention = children[1] as TextSpan;
      expect(link.style?.color, color);
      expect(code.children![1].style?.color, color);
      expect(mention.children![1].style?.color, color);
      expect(children[3].style?.color, color);
      for (final label in ['@bob', 'demo', '[1]', '日期']) {
        expect(tester.widget<Text>(find.text(label)).style?.color, color);
      }
      final icons = {
        for (final icon in tester.widgetList<RenderIcon>(
          find.byType(RenderIcon),
        ))
          icon.glyph: icon.color,
      };
      expect(icons[FluxdoRenderGlyph.download], color);
      expect(icons[FluxdoRenderGlyph.tag], color);
      expect(icons[FluxdoRenderGlyph.network], color);
      expect(icons[FluxdoRenderGlyph.boxChecked], theme.colorScheme.primary);
    }
  });
}
