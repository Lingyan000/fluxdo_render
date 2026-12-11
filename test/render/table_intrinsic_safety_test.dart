import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo_render/src/node/node.dart';
import 'package:fluxdo_render/src/render/inline_span_text.dart';
import 'package:fluxdo_render/src/render/node_factory.dart';

/// 表格布局与渲染回归测试:
/// 1. cell 内含 LayoutBuilder / ListView 不触发固有尺寸异常;
/// 2. 网页横线表风格(无外框灰底、表头加粗生效、分隔线挂在 tbody 上);
/// 3. 自适应列宽(单列/少列长文按需利用富余宽度、短表紧凑、多列宽表受 200dp 约束、
///    无界水平约束安全退化)。
void main() {
  Future<void> pump(WidgetTester tester, Widget child) =>
      tester.pumpWidget(MaterialApp(home: Scaffold(body: child)));

  testWidgets('cell 内含 LayoutBuilder(SVG 主项目注入结构) 不抛异常', (tester) async {
    // 主项目 _svgBuilder 的结构:LayoutBuilder 按可用宽度等比算高。
    // LayoutBuilder 不支持固有尺寸测量。
    final factory = NodeFactory(
      svgBuilder: (ctx, node) => LayoutBuilder(
        builder: (context, constraints) => SizedBox(
          width: constraints.maxWidth.isFinite ? constraints.maxWidth : 100,
          height: 40,
          child: const Text('SVG_BOX'),
        ),
      ),
    );
    const table = TableNode(
      id: 't_0',
      columnCount: 2,
      hasHeader: true,
      rows: [
        [
          TableCellData(isHeader: true, children: [
            ParagraphNode(id: 'h_0', inlines: [TextRun('H1')]),
          ]),
          TableCellData(isHeader: true, children: [
            ParagraphNode(id: 'h_1', inlines: [TextRun('H2')]),
          ]),
        ],
        [
          TableCellData(children: [
            ParagraphNode(id: 'c_0', inlines: [TextRun('plain')]),
          ]),
          TableCellData(children: [
            SvgNode(id: 's_0', svgSource: '<svg viewBox="0 0 1 1"/>'),
          ]),
        ],
      ],
    );

    await pump(tester, Builder(builder: (c) => factory.build(c, table)));

    expect(tester.takeException(), isNull);
    // 表格骨架(横向滚动视口)正常渲染;cell 文本是自绘段落,树内无 Text,
    // 只断言注入的 SVG 内容(SVG_BOX 是真 Text widget)与骨架存在。
    expect(find.byType(SingleChildScrollView), findsOneWidget);
    expect(find.text('SVG_BOX'), findsOneWidget);
  });

  testWidgets('cell 内嵌套 >30 行表格(内部 ListView) 不抛异常', (tester) async {
    // 嵌套表格行数超过 _kTableVirtualizeThreshold(30) → 内部走
    // ListView.builder(RenderViewport) —— 同样不支持固有尺寸测量。
    final factory = NodeFactory();
    final innerRows = [
      for (var i = 0; i < 35; i++)
        [
          TableCellData(children: [
            ParagraphNode(id: 'ir_$i', inlines: [TextRun('r$i')]),
          ]),
        ],
    ];
    final table = TableNode(
      id: 't_1',
      columnCount: 1,
      rows: [
        [
          TableCellData(children: [
            TableNode(id: 'inner', columnCount: 1, rows: innerRows),
          ]),
        ],
      ],
    );

    await pump(tester, Builder(builder: (c) => factory.build(c, table)));

    expect(tester.takeException(), isNull);
  });

  testWidgets('普通文本表格:网页横线风格 + 表头文字实际加粗', (tester) async {
    final factory = NodeFactory();
    const table = TableNode(
      id: 't_2',
      columnCount: 2,
      hasHeader: true,
      rows: [
        [
          TableCellData(isHeader: true, children: [
            ParagraphNode(id: 'h_0', inlines: [TextRun('H1')]),
          ]),
          TableCellData(isHeader: true, children: [
            ParagraphNode(id: 'h_1', inlines: [TextRun('H2')]),
          ]),
        ],
        [
          TableCellData(children: [
            ParagraphNode(id: 'c_0', inlines: [TextRun('a')]),
          ]),
          TableCellData(children: [
            ParagraphNode(id: 'c_1', inlines: [TextRun('b')]),
          ]),
        ],
      ],
    );

    await pump(
      tester,
      SizedBox(
        width: 400,
        child: Builder(builder: (c) => factory.build(c, table)),
      ),
    );

    expect(tester.takeException(), isNull);
    expect(find.byType(SingleChildScrollView), findsOneWidget);

    // 表头段落真正拿到 FontWeight.bold,表体保持默认字重。
    final spans = tester
        .widgetList<InlineSpanText>(find.byType(InlineSpanText))
        .toList();
    expect(spans, hasLength(4));
    expect(spans[0].baseStyle.fontWeight, FontWeight.bold);
    expect(spans[1].baseStyle.fontWeight, FontWeight.bold);
    expect(spans[2].baseStyle.fontWeight, isNot(FontWeight.bold));
    expect(spans[3].baseStyle.fontWeight, isNot(FontWeight.bold));

    // 短表格(各列 <= 200)保持紧凑,不被强行拉满 400px。
    final tableSizedBox = tester.widgetList<SizedBox>(find.byType(SizedBox))
        .where((w) => w.width != null && w.width! > 0 && w.width! < 400);
    expect(tableSizedBox, isNotEmpty);
  });

  testWidgets('单列纯表头长文本表格:按视口宽铺满且无分隔线', (tester) async {
    final factory = NodeFactory();
    const longText =
        '这是一段非常长的单列表头文本，在网页端会自动按正文容器宽度铺满换行，'
        '并且因为没有 tbody，不会画任何外框、灰底或分隔横线。';
    const table = TableNode(
      id: 't_header_only',
      columnCount: 1,
      hasHeader: true,
      rows: [
        [
          TableCellData(isHeader: true, children: [
            ParagraphNode(id: 'h_0', inlines: [TextRun(longText)]),
          ]),
        ],
      ],
    );

    await pump(
      tester,
      SizedBox(
        width: 360,
        child: Builder(builder: (c) => factory.build(c, table)),
      ),
    );

    expect(tester.takeException(), isNull);
    // 单列长文本左右顶格铺满容器宽 360(无外侧缩进),不再卡在 200。
    final spanSize = tester.getSize(find.byType(InlineSpanText));
    expect(spanSize.width, moreOrLessEquals(360, epsilon: 1));
    // 无 tbody → 不存在带边框的 DecoratedBox。
    expect(find.byType(DecoratedBox), findsNothing);
    // 表头文字加粗。
    final span = tester.widget<InlineSpanText>(find.byType(InlineSpanText));
    expect(span.baseStyle.fontWeight, FontWeight.bold);
  });

  testWidgets('2 列短键+长值表格:短列不拉伸,长列吃满视口剩余宽度', (tester) async {
    final factory = NodeFactory();
    const longDesc =
        '这是一段远超 200dp 的详细描述文本，应该充分利用右侧剩余空间而不是被死卡在 200dp 内折行。';
    const table = TableNode(
      id: 't_2col_asym',
      columnCount: 2,
      hasHeader: true,
      rows: [
        [
          TableCellData(isHeader: true, children: [
            ParagraphNode(id: 'h_0', inlines: [TextRun('键')]),
          ]),
          TableCellData(isHeader: true, children: [
            ParagraphNode(id: 'h_1', inlines: [TextRun('说明')]),
          ]),
        ],
        [
          TableCellData(children: [
            ParagraphNode(id: 'c_0', inlines: [TextRun('k')]),
          ]),
          TableCellData(children: [
            ParagraphNode(id: 'c_1', inlines: [TextRun(longDesc)]),
          ]),
        ],
      ],
    );

    await pump(
      tester,
      SizedBox(
        width: 360,
        child: Builder(builder: (c) => factory.build(c, table)),
      ),
    );

    expect(tester.takeException(), isNull);
    final spans = tester
        .widgetList<InlineSpanText>(find.byType(InlineSpanText))
        .toList();
    // 第 1 列保持最小宽 60(left:0,right:10 → 内容宽 50),
    // 第 2 列拿满剩余 300(left:10,right:0 → 内容宽 290)。
    final col0Width = tester.getSize(find.byWidget(spans[0])).width;
    final col1Width = tester.getSize(find.byWidget(spans[1])).width;
    expect(col0Width, moreOrLessEquals(50, epsilon: 1));
    expect(col1Width, moreOrLessEquals(290, epsilon: 1));
  });

  testWidgets('3 列中文长文本表格:在 360dp 视口内弹性折行一屏装下,不出横向滚动', (
    tester,
  ) async {
    final factory = NodeFactory();
    const table = TableNode(
      id: 't_fit_3col_cjk',
      columnCount: 3,
      hasHeader: true,
      rows: [
        [
          TableCellData(isHeader: true, children: [
            ParagraphNode(id: 'h_0', inlines: [TextRun('行为')]),
          ]),
          TableCellData(isHeader: true, children: [
            ParagraphNode(id: 'h_1', inlines: [TextRun('获得分数')]),
          ]),
          TableCellData(isHeader: true, children: [
            ParagraphNode(id: 'h_2', inlines: [TextRun('备注说明')]),
          ]),
        ],
        [
          TableCellData(children: [
            ParagraphNode(id: 'c_0', inlines: [TextRun('帖子被标记为解决方案')]),
          ]),
          TableCellData(children: [
            ParagraphNode(id: 'c_1', inlines: [TextRun('+10')]),
          ]),
          TableCellData(children: [
            ParagraphNode(
              id: 'c_2',
              inlines: [TextRun('每天登录论坛并且有效活跃可以获得十分奖励说明文案')],
            ),
          ]),
        ],
      ],
    );

    await pump(
      tester,
      SizedBox(
        width: 360,
        child: Builder(builder: (c) => factory.build(c, table)),
      ),
    );

    expect(tester.takeException(), isNull);
    final hScrollable = tester
        .stateList<ScrollableState>(find.byType(Scrollable))
        .firstWhere(
          (s) => axisDirectionToAxis(s.axisDirection) == Axis.horizontal,
        );
    expect(
      hScrollable.position.maxScrollExtent,
      lessThanOrEqualTo(0.5),
      reason: '3 列中文表最小可读宽之和 <= 360dp，应弹性压缩折行铺满一屏而不横滚',
    );
  });

  testWidgets('5 列宽表格:最小可读宽超视口时受 200dp 上限约束并横向滚动', (tester) async {
    final factory = NodeFactory();
    const longText =
        '这是一段明显超过两百像素的单元格内容文本用于测试多列宽表保持上限';
    final table = TableNode(
      id: 't_wide_5col',
      columnCount: 5,
      rows: [
        [
          for (var i = 0; i < 5; i++)
            TableCellData(children: [
              ParagraphNode(id: 'c_$i', inlines: [TextRun(longText)]),
            ]),
        ],
      ],
    );

    await pump(
      tester,
      SizedBox(
        width: 360,
        child: Builder(builder: (c) => factory.build(c, table)),
      ),
    );

    expect(tester.takeException(), isNull);
    // 5 列最小可读宽之和 > 360 → 回退各列 200(首末列内容宽 190,中间列 180)并横滚。
    final spans = tester
        .widgetList<InlineSpanText>(find.byType(InlineSpanText))
        .toList();
    expect(tester.getSize(find.byWidget(spans[0])).width,
        moreOrLessEquals(190, epsilon: 1));
    expect(tester.getSize(find.byWidget(spans[1])).width,
        moreOrLessEquals(180, epsilon: 1));
    expect(tester.getSize(find.byWidget(spans[4])).width,
        moreOrLessEquals(190, epsilon: 1));
    final hScrollable = tester
        .stateList<ScrollableState>(find.byType(Scrollable))
        .firstWhere(
          (s) => axisDirectionToAxis(s.axisDirection) == Axis.horizontal,
        );
    expect(hScrollable.position.maxScrollExtent, greaterThan(500));
  });

  testWidgets('3 列含不可断长英文/URL:最小宽撑破视口时自动进入横向滚动', (tester) async {
    final factory = NodeFactory();
    const longToken = 'https://example.com/very-long-unbreakable-endpoint';
    const table = TableNode(
      id: 't_wide_unbreakable_3col',
      columnCount: 3,
      rows: [
        [
          TableCellData(children: [
            ParagraphNode(id: 'u_0', inlines: [TextRun(longToken)]),
          ]),
          TableCellData(children: [
            ParagraphNode(id: 'u_1', inlines: [TextRun(longToken)]),
          ]),
          TableCellData(children: [
            ParagraphNode(id: 'u_2', inlines: [TextRun(longToken)]),
          ]),
        ],
      ],
    );

    await pump(
      tester,
      SizedBox(
        width: 360,
        child: Builder(builder: (c) => factory.build(c, table)),
      ),
    );

    expect(tester.takeException(), isNull);
    final hScrollable = tester
        .stateList<ScrollableState>(find.byType(Scrollable))
        .firstWhere(
          (s) => axisDirectionToAxis(s.axisDirection) == Axis.horizontal,
        );
    expect(
      hScrollable.position.maxScrollExtent,
      greaterThan(200),
      reason: '不可断长英文串撑破视口时应触发横向滚动',
    );
  });

  testWidgets('无界水平约束下不抛异常,安全退回 60..200dp 列宽', (tester) async {
    final factory = NodeFactory();
    const longText = '这是一段在无界水平滚动容器内渲染的超长单列表格文本内容验证不会崩溃';
    const table = TableNode(
      id: 't_unbounded',
      columnCount: 1,
      rows: [
        [
          TableCellData(children: [
            ParagraphNode(id: 'c_0', inlines: [TextRun(longText)]),
          ]),
        ],
      ],
    );

    await pump(
      tester,
      SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Builder(builder: (c) => factory.build(c, table)),
      ),
    );

    expect(tester.takeException(), isNull);
    final spanSize = tester.getSize(find.byType(InlineSpanText));
    expect(spanSize.width, moreOrLessEquals(200, epsilon: 1));
  });

  testWidgets('图片 cell 参与列宽采样:<img width=229> 在宽屏按原宽展示(不缩成 44px)',
      (tester) async {
    // 对齐浏览器 table 布局:列宽按内容自然撑开。
    // 宽屏(800px)有富余空间时,图片列扩展至自然宽 229+16=245,图片按原宽 229 展示。
    final factory = NodeFactory(
      imageContentBuilder: (ctx, image, _) => SizedBox(
        key: const ValueKey('imgBox'),
        width: image.width,
        height: image.height,
      ),
    );
    const table = TableNode(
      id: 't_3',
      columnCount: 2,
      rows: [
        [
          TableCellData(children: [
            ParagraphNode(id: 'c_0', inlines: [TextRun('x')]),
          ]),
          TableCellData(children: [
            ParagraphNode(id: 'c_1', inlines: [
              ImageRun(src: 'https://cdn.x/y.jpeg', width: 229, height: 500),
            ]),
          ]),
        ],
      ],
    );

    await pump(tester, Builder(builder: (c) => factory.build(c, table)));

    expect(tester.takeException(), isNull);
    final imgSize = tester.getSize(find.byKey(const ValueKey('imgBox')));
    expect(imgSize.width, moreOrLessEquals(229, epsilon: 1));
  });
}
