import '../render_test_app.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo_render/editor.dart';
import 'package:fluxdo_render/fluxdo_render.dart';
import 'package:fluxdo_render/src/editor/widget/editor_container_shell.dart';
import 'package:flutter/widgets.dart';

Widget _hostIcon(FluxdoRenderGlyph glyph, {double? size, Color? color}) =>
    ColoredBox(
      key: ValueKey(glyph),
      color: color ?? RenderSwatches.transparent,
      child: SizedBox.square(dimension: size),
    );

Widget _host(Widget body) => RenderTestApp(
  theme: RenderThemeData(extensions: const [FluxdoRenderIcons(builder: _hostIcon)]),
  home: RenderTestPage(body: body),
);

void main() {
  testWidgets('阅读和编辑区分待办与成功，独立运行沿用原有圆形勾选字形', (tester) async {
    const body = Column(
      children: [
        FluxdoRender(
          cookedHtml:
              '<blockquote><p>[!todo] 待办<br>任务</p></blockquote>'
              '<blockquote><p>[!success] 成功<br>结果</p></blockquote>',
        ),
        EditorContainerShell(
          frame: CalloutFrame(
            groupId: 'todo',
            kind: CalloutKind.todo,
            typeRaw: 'todo',
          ),
          children: [Text('编辑待办')],
        ),
      ],
    );
    await tester.pumpWidget(const RenderTestApp(home: RenderTestPage(body: body)));
    expect(find.byIcon(const IconData(0xf635, fontFamily: 'MaterialIcons')), findsNWidgets(3));

    await tester.pumpWidget(_host(body));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey(FluxdoRenderGlyph.todo)),
      findsNWidgets(2),
    );
    expect(
      find.byKey(const ValueKey(FluxdoRenderGlyph.checkCircle)),
      findsOneWidget,
    );
  });

  testWidgets('阅读和编辑按语义使用宿主图标，保留尺寸、颜色与点击行为', (tester) async {
    final state = EditorState.fromTexts(['正文']);
    addTearDown(state.dispose);
    String? filename;
    await tester.pumpWidget(
      _host(
        Column(
          children: [
            EditorToolbar(state: state),
            FluxdoRender(
              cookedHtml:
                  '<p><a class="attachment" href="/uploads/a.pdf">a.pdf</a></p>',
              onDownloadAttachment: (_, _, name) => filename = name,
            ),
          ],
        ),
      ),
    );
    final bold = find.byKey(const ValueKey(FluxdoRenderGlyph.bold));
    expect(tester.getSize(bold), const Size.square(18));
    final download = find.byKey(const ValueKey(FluxdoRenderGlyph.download));
    final theme = RenderTheme.of(tester.element(download));
    expect(
      tester.widget<ColoredBox>(download).color,
      theme.colorScheme.primary,
    );
    await tester.tap(download);
    expect(filename, 'a.pdf');
  });

  testWidgets('站点分类图标优先于宿主，未识别的标签使用宿主图标', (tester) async {
    final previous = hashtagIconResolver;
    addTearDown(() => hashtagIconResolver = previous);
    hashtagIconResolver = (_, _, href) =>
        href == '/c/dev/4' ? const IconData(0xf33d, fontFamily: 'MaterialIcons') : null;
    await tester.pumpWidget(
      _host(
        const FluxdoRender(
          cookedHtml:
              '<p><a class="hashtag-cooked" href="/c/dev/4" data-slug="dev">开发</a> '
              '<a class="hashtag-cooked" href="/tag/dev" data-ref="dev::tag">技术</a></p>',
        ),
      ),
    );
    expect(find.byIcon(const IconData(0xf33d, fontFamily: 'MaterialIcons')), findsOneWidget);
    expect(find.byKey(const ValueKey(FluxdoRenderGlyph.folder)), findsNothing);
    expect(find.byKey(const ValueKey(FluxdoRenderGlyph.tag)), findsOneWidget);
  });
}
