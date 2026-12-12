import 'package:fluxdo_render/fluxdo_render.dart';
import 'package:fluxdo_render/src/render/table_column_layout.dart';
import 'package:fluxdo_render/src/render/table_content_row.dart';
import 'package:fluxdo_render/src/selection/selection_exporter.dart';
import 'package:fluxdo_render/src/selection/selection_geometry.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

TableNode _table({bool mixed = true}) {
  final body = StringBuffer();
  for (var i = 1; i < 9; i++) {
    body.write(
      '<tr><td><a href="https://example.com/$i">link$i</a></td>'
      '<td><strong>bold$i</strong> <em>text</em></td>'
      '<td style="text-align:right">${i == 8 ? "verylongidentifier" : i}</td>',
    );
    if (mixed && i == 4) {
      body.write(
        '<td><p>top</p><blockquote><p>quote</p></blockquote>'
        '<ul><li>one</li><li>two</li></ul><p><code>end</code></p></td>',
      );
    } else if (i != 5) {
      body.write('<td>last$i</td>');
    }
    body.write('</tr>');
  }
  return ParagraphParser()
          .parse(
            '<table><thead><tr><th>A</th><th>B</th>'
            '<th>C</th><th>D</th></tr></thead><tbody>$body</tbody></table>',
          )
          .single
      as TableNode;
}

List<TableSliceNode> _slices(TableNode table) => [
  for (int i = 0; i < 9; i += 3) TableSliceNode(table, i, i + 3),
];

Widget _page(
  List<TableNode> nodes, {
  FluxdoTableStyle style = FluxdoTableStyle.minimal,
  TableFullscreenHandler? open,
  LinkActionHandler? link,
  bool rtl = false,
  TargetPlatform? platform,
}) => MaterialApp(
  theme: ThemeData(
    platform: platform,
    extensions: [FluxdoRenderStyle(tableStyle: style)],
  ),
  home: Scaffold(
    body: Directionality(
      textDirection: rtl ? TextDirection.rtl : TextDirection.ltr,
      child: SizedBox(
        width: 320,
        child: SingleChildScrollView(
          child: RepaintBoundary(
            key: const ValueKey('table'),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final (i, node) in nodes.indexed)
                  FluxdoRender(
                    key: ObjectKey(node),
                    cookedHtml: '',
                    parsedNodes: [node],
                    selectionScopeId: 'table-slices',
                    chunkIndex: i,
                    chunkCount: nodes.length,
                    trimTopMargin: !node.isFirstSlice,
                    trimBottomMargin: !node.isLastSlice,
                    onOpenTableFullscreen: open,
                    linkHandler: link,
                  ),
              ],
            ),
          ),
        ),
      ),
    ),
  ),
);

void main() {
  setUp(() {
    ParagraphWarmupProbe.reset();
    FlattenCache.evictAll();
    ParagraphLayoutCache.evictAll();
  });
  for (final style in FluxdoTableStyle.values) {
    for (final rtl in [false, true]) {
      testWidgets('分组与整表的富文本、缺列、动态行高一致 $style rtl=$rtl', (tester) async {
        await tester.binding.setSurfaceSize(const Size(400, 1500));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final table = _table();
        List<Rect> rects() => find.byType(InlineSpanText).evaluate().map((e) {
          final box = e.renderObject! as RenderBox;
          return box.localToGlobal(Offset.zero) & box.size;
        }).toList();
        await tester.pumpWidget(_page([table], style: style, rtl: rtl));
        await tester.pumpAndSettle();
        final expected = rects();
        final target = find.byKey(const ValueKey('table'));
        final image = await captureImage(tester.element(target));
        addTearDown(image.dispose);
        final height = tester.getSize(find.byType(FluxdoRender)).height;
        expect(expected.length, greaterThan(9 * 4));
        await tester.pumpWidget(_page(_slices(table), style: style, rtl: rtl));
        await tester.pumpAndSettle();
        expect(rects(), orderedEquals(expected));
        final total = find
            .byType(FluxdoRender)
            .evaluate()
            .fold<double>(
              0,
              (h, e) => h + (e.renderObject! as RenderBox).size.height,
            );
        expect(total, closeTo(height, 0.01));
        expect(find.byType(TableContentRow), findsNWidgets(9));
        final grouped = await captureImage(tester.element(target));
        addTearDown(grouped.dispose);
        expect(grouped.width, image.width);
        expect(grouped.height, image.height);
        // 整体色差很小时仍可能把每个行组首行的字形顶端切掉一排像素。
        // 只看正文区域，排除圆角、竖线和两侧渐隐。
        final bounds = tester.getRect(target);
        final textBands = <Rect>[];
        if (style == FluxdoTableStyle.minimal) {
          for (final group in find.byType(FluxdoRender).evaluate().skip(1)) {
            final row = find
                .descendant(
                  of: find.byWidget(group.widget),
                  matching: find.byType(TableContentRow),
                )
                .first;
            textBands.add(
              tester
                  .getRect(row)
                  .deflate(4)
                  .intersect(bounds.deflate(16))
                  .shift(-bounds.topLeft),
            );
          }
        }
        // 几何位置必须完全一致。分层后文字和圆角边缘会有抗锯齿差异，
        // 允许全图累计色差小于四分之一行全宽像素，能检出接缝缺失的分隔线。
        final diff = await tester.runAsync(() async {
          final a = (await image.toByteData())!.buffer.asUint8List();
          final b = (await grouped.toByteData())!.buffer.asUint8List();
          final missingRows = <int>{};
          for (final band in textBands) {
            for (var y = band.top.ceil(); y < band.bottom.floor(); y++) {
              final start = (y * image.width + band.left.ceil()) * 4;
              final end = (y * image.width + band.right.floor()) * 4;
              for (var i = start + 3; i < end; i += 4) {
                if (a[i] > 8 && b[i] == 0) missingRows.add(y);
              }
            }
          }
          var sum = 0;
          for (var i = 0; i < a.length; i++) {
            sum += (a[i] - b[i]).abs();
          }
          return (delta: sum / (255 * 4), missingRows: missingRows);
        });
        expect(diff!.missingRows, isEmpty, reason: '行组首行的文字被裁切');
        expect(diff.delta, lessThan(image.width / 4));
      });
    }
  }

  testWidgets('Android 横向到达两端时所有行组一起拉伸、回弹', (tester) async {
    await tester.binding.setSurfaceSize(const Size(400, 1200));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    var starts = 0;
    var ends = 0;
    await tester.pumpWidget(
      NotificationListener<ScrollNotification>(
        onNotification: (notification) {
          if (notification.metrics.axis == Axis.horizontal) {
            if (notification is ScrollStartNotification) starts++;
            if (notification is ScrollEndNotification) ends++;
          }
          return false;
        },
        child: _page(
          _slices(_table(mixed: false)),
          platform: TargetPlatform.android,
        ),
      ),
    );
    await tester.pumpAndSettle();
    final positions = tester
        .stateList<ScrollableState>(find.byType(Scrollable))
        .map((s) => s.position)
        .where((p) => p.axis == Axis.horizontal)
        .toList();
    expect(positions, hasLength(3));
    List<double> stretches() => tester
        .widgetList<StretchEffect>(find.byType(StretchEffect))
        .where((effect) => effect.axis == Axis.horizontal)
        .map((effect) => effect.stretchStrength)
        .toList();

    for (final right in [false, true]) {
      final source = right ? 1 : 2;
      final position = positions[source];
      position.jumpTo(
        right ? position.maxScrollExtent : position.minScrollExtent,
      );
      await tester.pumpAndSettle();
      starts = ends = 0;
      final top = tester.getTopLeft(find.byType(FluxdoRender).at(source));
      final drag = await tester.startGesture(top + const Offset(160, 42));
      final delta = Offset(right ? -54 : 54, 0);
      await drag.moveBy(delta);
      await tester.pump(const Duration(milliseconds: 16));
      await drag.moveBy(delta);
      await tester.pump(const Duration(milliseconds: 16));
      final pulled = stretches();
      expect(pulled, hasLength(3));
      expect(pulled[source].abs(), greaterThan(0));
      expect(pulled, everyElement(pulled[source]));
      await drag.up();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 48));
      final settling = stretches();
      expect(settling[source].abs(), greaterThan(0));
      expect(settling, everyElement(settling[source]));
      await tester.pumpAndSettle();
      expect(stretches(), everyElement(0));
      expect(starts, 1);
      expect(ends, 1);
    }
  });

  testWidgets('iOS 用实际越界位移回弹，所有行组逐帧一致', (tester) async {
    await tester.pumpWidget(
      _page(_slices(_table(mixed: false)), platform: TargetPlatform.iOS),
    );
    await tester.pumpAndSettle();
    final positions = tester
        .stateList<ScrollableState>(find.byType(Scrollable))
        .map((s) => s.position)
        .where((p) => p.axis == Axis.horizontal)
        .toList();
    expect(positions, hasLength(3));
    final drag = await tester.startGesture(const Offset(120, 80));
    await drag.moveBy(const Offset(40, 0));
    await tester.pump();
    await drag.moveBy(const Offset(64, 0));
    await tester.pump();
    expect(positions.first.pixels, lessThan(0));
    expect(
      positions.map((p) => p.pixels),
      everyElement(positions.first.pixels),
    );
    await drag.up();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 48));
    expect(positions.first.pixels, lessThan(0));
    expect(
      positions.map((p) => p.pixels),
      everyElement(positions.first.pixels),
    );
    await tester.pumpAndSettle();
    expect(positions.map((p) => p.pixels), everyElement(0));
  });

  testWidgets('行组同步横滑和重新挂载，链接、跨组复制和全屏仍使用原表', (tester) async {
    final table = _table();
    final parts = _slices(table);
    TableNode? opened;
    String? tapped;
    Widget page(List<TableNode> nodes) => _page(
      nodes,
      link: (_, href) => tapped = href,
      open: (_, node, _) => opened = node,
    );
    await tester.pumpWidget(page(parts));
    await tester.pumpAndSettle();
    final actions = find.text('9×4');
    expect(actions, findsNWidgets(2));
    await tester.tap(actions.first);
    expect(opened, same(table));
    final scope = tester.widget<SelectionScope>(
      find.byType(SelectionScope).first,
    );
    final registry = scope.controller.registry;
    final blocks = registry.orderedBlocks();
    final copied = SelectionExporter(registry).export(
      DocumentSelection(
        base: DocumentPosition(blockId: blocks.first.id, renderOffset: 0),
        extent: DocumentPosition(blockId: blocks.last.id, renderOffset: 5),
      ),
    );
    expect(copied!.plainText, contains('link3'));
    expect(copied.plainText, contains('quote'));
    expect(copied.plainText, endsWith('last8'));
    await tester.tapAt(registry.byId(blocks[4].id)!.globalRect()!.center);
    await tester.pumpAndSettle();
    expect(tapped, 'https://example.com/1');
    List<ScrollPosition> horizontal() => tester
        .stateList<ScrollableState>(find.byType(Scrollable))
        .where((s) => s.position.axis == Axis.horizontal)
        .map((s) => s.position)
        .toList();
    final positions = horizontal();
    expect(positions, hasLength(3));
    positions[1].jumpTo(50);
    await tester.pumpAndSettle();
    expect(positions.map((p) => p.pixels), everyElement(50));
    await tester.pumpWidget(page(parts.take(2).toList()));
    await tester.pumpWidget(page(parts));
    await tester.pumpAndSettle();
    expect(horizontal().map((p) => p.pixels), everyElement(50));
    await tester.drag(find.byType(TableContentRow).at(1), const Offset(-60, 0));
    await tester.pumpAndSettle();
    expect(horizontal().first.pixels, greaterThan(50));
    expect(
      horizontal().map((p) => p.pixels),
      everyElement(horizontal().first.pixels),
    );
  });

  testWidgets('预热以整表宽度登记，按实际列宽和对齐预排富文本', (tester) async {
    final table = _table(mixed: false);
    final parts = _slices(table);
    await tester.pumpWidget(_page([parts.first]));
    await tester.pumpAndSettle();
    final sample = ParagraphWarmupProbe.snapshot()!;
    expect(sample.maxWidth, 320);
    final ctx = tester.element(find.byType(FluxdoRender));
    final cursor = TableWarmupCursor();
    int warm(int budget) => ParagraphWarmup.warmParagraphs(
      nodes: parts,
      ctx: sample,
      context: ctx,
      totalImagesInPost: 0,
      tableCursor: cursor,
      budgetMicros: budget,
    );
    expect(warm(-1), 0);
    expect(warm(1 << 30), -1);
    final misses = ParagraphLayoutCache.misses;
    final hits = ParagraphLayoutCache.hits;
    await tester.pumpWidget(_page(parts));
    await tester.pumpAndSettle();
    expect(ParagraphLayoutCache.hits, greaterThan(hits));
    expect(ParagraphLayoutCache.misses, misses);
  });

  test('列宽测量可以中断，后续分段复用完整结果，缩放变化重新测量', () {
    final table = _table();
    const style = TextStyle(fontSize: 14);
    var calls = 0;
    final partial = TableColumnLayout.measure(
      table,
      style,
      style,
      TextScaler.noScaling,
      shouldYield: () => ++calls == 5,
    );
    expect(partial.isComplete, isFalse);
    final completed = TableColumnLayout.measure(
      _slices(table).last,
      style,
      style,
      TextScaler.noScaling,
    );
    expect(completed, same(partial));
    expect(completed.isComplete, isTrue);
    List<double> widths(double width) =>
        completed.widthsFor(width, isCard: false, isFixedWidth: false);
    final first = widths(320);
    expect(widths(320), same(first));
    expect(widths(480), isNot(same(first)));
    expect(
      TableColumnLayout.measure(
        table,
        style,
        style,
        const TextScaler.linear(2),
      ),
      isNot(same(completed)),
    );
  });
}
