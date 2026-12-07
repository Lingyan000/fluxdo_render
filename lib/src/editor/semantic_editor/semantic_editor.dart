/// 语义树的保守可逆编辑适配；不经过 Markdown 或阅读端反向转换。
library;

import 'dart:collection';
import 'package:flutter/foundation.dart';
import 'dart:ui' show TextAlign;
import '../../node/node.dart';
import '../../parser/paragraph_parser.dart';
import '../model/editable_text_content.dart';
import '../model/editor_object.dart';
import '../model/editor_state.dart';
import '../model/raw_media_html.dart';
import '../model/inline_spin.dart';
import 'document.dart';
import 'document_codec.dart';

export 'document.dart';

part 'structural_projection.dart';
part 'operation_adapters.dart';
part 'fragment_operations.dart';
part 'transient_operations.dart';
part 'inline_projection.dart';
part 'media_projection.dart';
part 'block_projection.dart';
part 'export_operations.dart';

const _semanticMarkOrder = [
  'em',
  'strong',
  'underline',
  'strikethrough',
  'spoiler',
  'link',
  'code',
];

class SemanticEditorUnsupported implements Exception {
  const SemanticEditorUnsupported(this.message);
  final String message;
  @override
  String toString() => 'SemanticEditorUnsupported: $message';
}

const _kinds = {
  'em': MarkKind.em,
  'strong': MarkKind.strong,
  'code': MarkKind.inlineCode,
  'link': MarkKind.link,
  'underline': MarkKind.underline,
  'strikethrough': MarkKind.lineThrough,
  'spoiler': MarkKind.spoilerInline,
};

/// 原树是唯一事实来源；投影块 id 只在本实例内稳定。
/// 未支持的结构操作显式失败，不从扁平块猜测丢失的容器边界。
class SemanticEditorProjection {
  SemanticEditorProjection._(this.source);
  final SemanticNode source;
  final List<EditorBlock> _blocks = [];
  final Map<String, SemanticNode> _sources = {};
  final Map<String, String> _paths = {};
  // token 绑定稳定块来源，不用节点值相等判断身份。
  final Map<Object, List<String>> _transients = {};
  SemanticEditorProjection? _stalePadPruned;
  List<EditorBlock> get blocks => List.unmodifiable(_blocks);
  Map<String, SemanticNode> get sources => Map.unmodifiable(_sources);

  factory SemanticEditorProjection.project(SemanticNode source) {
    if (source.type != 'doc') {
      throw const SemanticEditorUnsupported('根节点必须是 doc');
    }
    final result = SemanticEditorProjection._(source);
    result._walk(source, '', const [], null, 0);
    if (!result._blocks.any((b) => b is TextBlock)) {
      result._blocks.add(
        TextBlock(id: 'semantic_pad', content: EditableTextContent.empty),
      );
    }
    return result;
  }

  void _walk(
    SemanticNode n,
    String path,
    List<ContainerFrame> frames,
    SemanticNode? list,
    int depth, {
    bool livePhoto = false,
  }) {
    final id = 'semantic_${_blocks.length}';
    final inline = _inline(n);
    if ({'paragraph', 'heading'}.contains(n.type) &&
        inline != null &&
        (n.type != 'heading' ||
            (n.attrs['level'] is int &&
                n.attrs['level'] >= 1 &&
                n.attrs['level'] <= 6))) {
      _add(
        path,
        n,
        TextBlock(
          id: id,
          content: inline,
          kind: n.type == 'heading'
              ? TextBlockKind.heading
              : list != null
              ? TextBlockKind.listItem
              : TextBlockKind.paragraph,
          headingLevel: n.type == 'heading' ? n.attrs['level'] as int : 1,
          containers: frames,
          depth: depth,
          ordered: list?.type == 'ordered_list',
          listStart: list?.attrs['order'] is int
              ? list!.attrs['order'] as int
              : 1,
          listLoose: list != null && list.attrs['tight'] == false,
        ),
      );
      return;
    }
    final media = _projectMedia(n, id);
    if (media != null) {
      _add(
        path,
        n,
        IslandBlock(
          id: id,
          node: livePhoto && media is VideoNode && media.poster != null
              ? media.asLivePhoto()
              : media,
          containers: frames,
        ),
      );
      return;
    }
    final block = _projectSemanticBlock(n, id);
    if (block != null) {
      _add(path, n, IslandBlock(id: id, node: block, containers: frames));
      return;
    }
    var nextFrames = frames;
    var children = n.content;
    var skip = 0;
    if (n.type == 'callout') {
      nextFrames = [
        ...frames,
        CalloutFrame(
          kind: CalloutKind.fromType(n.attrs['typeRaw'] as String? ?? 'note'),
          groupId: 'semantic_frame_$path',
          typeRaw: n.attrs['typeRaw'] as String? ?? 'note',
          title: n.attrs['title'] as String?,
          foldable: n.attrs['foldable'] as bool?,
        ),
      ];
    } else if (n.type == 'wrap') {
      // wrap 无额外显示 frame；嵌套归属与属性由来源路径保留。
      nextFrames = frames;
    } else if (n.type == 'spoiler') {
      nextFrames = [...frames, SpoilerFrame(groupId: 'semantic_frame_$path')];
    } else if (n.type == 'blockquote') {
      nextFrames = [...frames, QuoteFrame(groupId: 'semantic_frame_$path', aiGenerated: n.attrs['ai'] == true)];
    } else if (n.type == 'quote') {
      nextFrames = [
        ...frames,
        QuoteCardFrame(
          aiGenerated: n.attrs['ai'] == true,
          groupId: 'semantic_frame_$path',
          username: '${n.attrs['username'] ?? ''}',
          displayName: n.attrs['displayName']?.toString(),
          postNumber: int.tryParse('${n.attrs['postNumber']}'),
          topicId: int.tryParse('${n.attrs['topicId']}'),
          full: n.attrs['full'] == true,
        ),
      ];
    } else if (n.type == 'details' &&
        children.isNotEmpty &&
        children.first.type == 'summary') {
      nextFrames = [
        ...frames,
        DetailsFrame(
          aiGenerated: n.attrs['ai'] == true,
          groupId: 'semantic_frame_$path',
          summary: children.first.textContent,
          open: n.attrs['open'] == true,
        ),
      ];
      skip = 1; // summary 原树保留，当前仅编辑正文。
    } else if (!{
      'doc',
      'list_item',
      'ordered_list',
      'bullet_list',
    }.contains(n.type)) {
      _opaque(path, n, id, frames);
      return;
    }
    if (children.length == skip && n.type != 'doc') {
      _opaque(path, n, id, frames); // 空容器不可虚构正文，整体保留。
      return;
    }
    final isList = {'ordered_list', 'bullet_list'}.contains(n.type);
    for (var i = skip; i < children.length; i++) {
      _walk(
        children[i],
        '$path/$i',
        nextFrames,
        isList ? n : list,
        isList && list != null ? depth + 1 : depth,
        livePhoto: livePhoto ||
            (n.type == 'wrap' && n.attrs['data-wrap'] == 'live-photo'),
      );
    }
  }

  void _add(String path, SemanticNode n, EditorBlock block) {
    _blocks.add(block);
    _sources[block.id] = n;
    _paths[block.id] = path;
  }

  void _opaque(
    String path,
    SemanticNode n,
    String id,
    List<ContainerFrame> frames,
  ) {
    // 仅占位，不将 JSON 冒充可提交的 rawMarkdown；宿主尚未接入此适配。
    _add(
      path,
      n,
      IslandBlock(
        id: id,
        node: CodeBlockNode(id: id, code: '不透明语义节点：${n.type}'),
        containers: frames,
      ),
    );
  }

  static EditableTextContent? _inline(SemanticNode n) {
    final text = StringBuffer();
    final marks = <MarkSpan>[];
    final atoms = <int, InlineNode>{};
    final softBreaks = <int>{};
    for (final c in n.content) {
      if (c.type == 'check') {
        if (!_validSemanticAttrs(c.attrs, booleans: {'checked', 'permanent'})) return null;
        final projected = _inline(SemanticNode('paragraph', content: [
          SemanticNode('text', text: c.attrs['permanent'] == true ? '[X]' :
            c.attrs['checked'] == true ? '[x]' : '[ ]', marks: c.marks),
        ]));
        if (projected == null) return null;
        final start = text.length;
        text.write(projected.text);
        marks.addAll(projected.marks.map((m) => m.copyWith(
          start: start + m.start, end: start + m.end)));
        continue;
      }
      if (c.type == 'html_inline') {
        final nested = _projectSemanticHtml(c);
        if (nested == null) return null;
        final start = text.length;
        text.write(nested.text);
        marks.addAll(
          nested.marks.map(
            (m) => m.copyWith(start: m.start + start, end: m.end + start),
          ),
        );
        atoms.addAll(nested.atoms.map((k, v) => MapEntry(k + start, v)));
        softBreaks.addAll(nested.softBreaks.map((v) => v + start));
        continue;
      }
      final atom = _semanticInlineAtom(c);
      if (atom != null) {
        final start = text.length;
        atoms[start] = atom;
        text.write(kAtomChar);
        for (final mark in c.marks) {
          // 特殊链接已由 LinkRun 承载，不再叠加同一 link。
          if (atom is LinkRun && mark.type == 'link') continue;
          marks.add(
            MarkSpan(
              start: start,
              end: text.length,
              kind: _kinds[mark.type]!,
              attr: mark.type == 'link' ? mark.attrs['href'] as String : null,
              isAutoLink: mark.type == 'link' ? false : null,
            ),
          );
        }
        continue;
      }
      final isBreak = _semanticInlineBreak(c);
      if ((!isBreak &&
              (c.type != 'text' ||
                  c.text == null ||
                  c.text!.isEmpty ||
                  c.content.isNotEmpty)) ||
          !_validSemanticInlineMarks(c) ||
          c.marks.any(
            (m) =>
                !_kinds.containsKey(m.type) ||
                (m.type == 'link' &&
                    (!_validSemanticLinkAttrs(m.attrs) ||
                        m.attrs['href'] is! String ||
                        m.attrs['attachment'] == true ||
                        !{null, 'linkify', 'bare'}.contains(m.attrs['markup']))),
          )) {
        return null;
      }
      final start = text.length;
      if (isBreak && c.attrs['soft'] == true) softBreaks.add(start);
      text.write(isBreak ? '\n' : c.text);
      for (final m in c.marks) {
        marks.add(
          MarkSpan(
            start: start,
            end: text.length,
            kind: _kinds[m.type]!,
            attr: m.type == 'link' ? m.attrs['href'] as String : null,
            isAutoLink: m.type == 'link'
                ? {'linkify', 'bare'}.contains(m.attrs['markup'])
                : null,
          ),
        );
      }
    }
    return EditableTextContent(
      text: text.toString(),
      marks: marks,
      atoms: atoms,
      softBreaks: softBreaks,
    );
  }

  /// 已批准树与稳定块 id 一起成为下一次同步的不可变来源快照。
  SemanticEditorProjection synchronizeSnapshot(
    List<EditorBlock> current, {
    EditorStructureIntent? intent,
  }) {
    _validateTransients(this, current);
    final tree = intent == null
        ? synchronize(current)
        : _applyStructureIntent(this, current, intent);
    final projected = SemanticEditorProjection.project(tree);
    bool isStaleVirtualPad(EditorBlock b) =>
        !_sources.containsKey(b.id) &&
        b is TextBlock &&
        b.isParagraph &&
        b.containers.isEmpty &&
        b.content.length == 0 &&
        _blocks.any((old) => old.id == b.id && !_sources.containsKey(old.id));

    List<EditorBlock> projectedBlocks = projected._blocks;
    List<EditorBlock> effectiveCurrent = current;
    var hasStalePad = false;

    if (projectedBlocks.length != current.length) {
      final hasRealText = projectedBlocks.any(
        (b) => b is TextBlock && projected._sources.containsKey(b.id),
      );
      final withoutStalePads = [
        for (final b in current)
          if (!isStaleVirtualPad(b)) b,
      ];
      if (hasRealText &&
          withoutStalePads.length < current.length &&
          withoutStalePads.length == projectedBlocks.length) {
        effectiveCurrent = withoutStalePads;
        hasStalePad = true;
      } else if (projectedBlocks.length == current.length + 1 &&
          projectedBlocks.last is TextBlock &&
          !projected._sources.containsKey(projectedBlocks.last.id)) {
        // 全岛文档删除唯一正文段后不强迫 EditorState 立即多出虚拟落点。
        projectedBlocks = projectedBlocks.sublist(0, current.length);
      } else {
        throw const SemanticEditorUnsupported('结构投影块数不一致');
      }
    }

    SemanticEditorProjection buildResult(
      List<EditorBlock> actualBlocks,
      List<EditorBlock> generatedBlocks,
    ) {
      final snap = SemanticEditorProjection._(tree);
      snap._transients.addAll(_transients);
      for (var i = 0; i < actualBlocks.length; i++) {
        final generated = generatedBlocks[i];
        final actual = actualBlocks[i];
        if (generated is TextBlock && actual is TextBlock) {
          if (!_sameEditableContent(generated.content, actual.content) ||
              generated.kind != actual.kind ||
              generated.depth != actual.depth ||
              (actual.isListItem &&
                  (generated.ordered != actual.ordered ||
                      generated.listStart != actual.listStart ||
                      generated.listLoose != actual.listLoose)) ||
              generated.headingLevel != actual.headingLevel ||
              generated.containers.length != actual.containers.length) {
            throw const SemanticEditorUnsupported('结构投影语义不一致');
          }
        } else if (generated is! IslandBlock ||
            actual is! IslandBlock ||
            generated.containers.length != actual.containers.length) {
          throw const SemanticEditorUnsupported('结构投影不透明边界不一致');
        }
        snap._blocks.add(actual);
        final node = projected._sources[generated.id];
        if (node != null) {
          snap._sources[actual.id] = node;
          snap._paths[actual.id] = projected._paths[generated.id]!;
        }
      }
      return snap;
    }

    final prunedSnap = buildResult(effectiveCurrent, projectedBlocks);
    _checkSemanticTreeDelta(this, prunedSnap);
    if (!hasStalePad) return prunedSnap;

    // 保留当前事务快照与待退场的干净快照，提交后经 remapDocumentHistory 自动清理残留 semantic_pad。
    final result = SemanticEditorProjection._(tree);
    result._transients.addAll(_transients);
    result._blocks.addAll(current);
    result._sources.addAll(prunedSnap._sources);
    result._paths.addAll(prunedSnap._paths);
    result._stalePadPruned = prunedSnap;
    return result;
  }

  SemanticNode synchronize(List<EditorBlock> current, {bool allowNewAtoms = false}) {
    if (current.length != _blocks.length ||
        !listEquals(
          current.map((b) => b.id).toList(),
          _blocks.map((b) => b.id).toList(),
        )) {
      return _synchronizeStructure(this, current);
    }
    final changes = <String, SemanticNode>{};
    for (var i = 0; i < current.length; i++) {
      final old = _blocks[i], next = current[i];
      final reorderedGrid = old is IslandBlock && next is IslandBlock &&
          old.node is ImageGridNode && next.node is ImageGridNode &&
          !identical(old.node, next.node);
      if (old == next && !reorderedGrid) continue;
      final node = _sources[old.id];
      if (old is IslandBlock &&
          next is IslandBlock &&
          listEquals(old.containers, next.containers) &&
          node != null) {
        final media =
            _synchronizeMedia(node, old.node, next.node) ??
            _synchronizeSemanticBlock(node, old.node, next.node);
        if (media != null) {
          changes[_paths[old.id]!] = media;
          continue;
        }
      }
      if (old is! TextBlock || next is! TextBlock || node == null) {
        throw const SemanticEditorUnsupported('不透明节点或虚拟落点不能编辑');
      }
      if (old.copyWith(
                content: next.content,
                headingLevel: next.headingLevel,
              ) !=
              next ||
          (!old.isHeading && old.headingLevel != next.headingLevel)) {
        throw const SemanticEditorUnsupported('容器、列表、块类型结构变化尚不支持');
      }
      changes[_paths[old.id]!] = node.copy(
        attrs: old.headingLevel == next.headingLevel
            ? null
            : {...node.attrs, 'level': next.headingLevel},
        content: old.content == next.content
            ? null
            : _rewrite(node, old.content, next.content, allowNewAtoms: allowNewAtoms),
      );
    }
    SemanticNode visit(SemanticNode n, String path) {
      if (changes.containsKey(path)) return changes[path]!;
      final children = [
        for (var i = 0; i < n.content.length; i++)
          visit(n.content[i], '$path/$i'),
      ];
      return listEquals(children, n.content) ? n : n.copy(content: children);
    }

    return visit(source, '');
  }

  /// 单一连续替换的来源归属；无法唯一归属 attrs 的跨段替换必须拒绝。
  static List<SemanticNode> _rewrite(
    SemanticNode parent,
    EditableTextContent old,
    EditableTextContent next, {
    bool allowNewAtoms = false,
  }) {
    if (parent.content.any((n) => n.type == 'html_inline' || n.type == 'check')) {
      return _rewriteSemanticNested(parent, old, next, allowNewAtoms: allowNewAtoms);
    }
    if (next.softBreaks.any(
      (offset) =>
          offset < 0 || offset >= next.length || next.text[offset] != '\n',
    )) {
      throw const SemanticEditorUnsupported('软换行坐标与文本不一致');
    }
    // 文本变化时不能把相邻的 FFFC 当作同一个来源；优先匹配保留的实例。
    bool sameUnit(int a, int b) {
      if (old.text[a] != next.text[b]) return false;
      if (old.text == next.text || !old.atoms.containsKey(a)) return true;
      final atom = next.atoms[b];
      if (old.atoms.values.any((value) => identical(value, atom))) {
        return identical(old.atoms[a], atom);
      }
      return old.atoms[a] == atom;
    }

    var prefix = 0, suffix = 0;
    while (prefix < old.length &&
        prefix < next.length &&
        sameUnit(prefix, prefix)) {
      prefix++;
    }
    while (suffix < old.length - prefix &&
        suffix < next.length - prefix &&
        sameUnit(old.length - suffix - 1, next.length - suffix - 1)) {
      suffix++;
    }
    final origins = <SemanticNode>[];
    for (final n in parent.content) {
      origins.addAll(List.filled(_semanticInlineLength(n), n));
    }
    SemanticNode? insertedOrigin;
    final affected = origins
        .sublist(prefix, old.length - suffix)
        .where((n) => n.type == 'text' && _semanticInlineAtom(n) == null)
        .toList();
    if (affected.isNotEmpty) {
      insertedOrigin = affected.first;
      if (affected.any((n) => !mapEquals(n.attrs, insertedOrigin!.attrs))) {
        throw const SemanticEditorUnsupported('跨不同 text attrs 的替换归属不明确');
      }
    } else if (origins.isNotEmpty) {
      final nearby = origins[prefix == 0 ? 0 : prefix - 1];
      insertedOrigin =
          nearby.type == 'text' && _semanticInlineAtom(nearby) == null
          ? nearby
          : null;
    }
    final mapped = <SemanticNode?>[
      ...origins.take(prefix),
      ...List<SemanticNode?>.filled(
        next.length - prefix - suffix,
        insertedOrigin,
      ),
      ...origins.skip(old.length - suffix),
    ];
    if (allowNewAtoms) {
      for (final entry in next.atoms.entries) {
        if (mapped[entry.key] == null || _semanticInlineAtom(mapped[entry.key]!) == null) {
          mapped[entry.key] = _newSemanticAtom(entry.value);
        }
      }
    }
    _validateSemanticAtomEdit(old, next);
    final result = <SemanticNode>[];
    for (var i = 0; i < next.length; i++) {
      final atom = next.atoms[i];
      if (atom != null) {
        final origin = mapped[i];
        if (origin == null || _semanticInlineAtom(origin) == null) {
          throw const SemanticEditorUnsupported('新增或移动 atom 来源不明确');
        }
        if (old.text != next.text && _semanticInlineAtom(origin) != atom) {
          throw const SemanticEditorUnsupported('文本与 atom 同时变化的来源有歧义');
        }
      }
      final marks = <SemanticMark>[];
      for (final span in next.marks.where((m) => m.start <= i && i < m.end)) {
        final type = _kinds.entries
            .where((e) => e.value == span.kind)
            .firstOrNull
            ?.key;
        if (type == null) throw const SemanticEditorUnsupported('新增 mark 尚未适配');
        final wantsAutoLink = type == 'link' && span.isAutoLink == true;
        bool isAutoMark(SemanticMark m) =>
            {'linkify', 'bare'}.contains(m.attrs['markup']);
        final candidates = parent.content
            .expand((n) => n.marks)
            .where(
              (m) =>
                  m.type == type &&
                  (type != 'link' ||
                      (m.attrs['href'] == span.attr &&
                          isAutoMark(m) == wantsAutoLink)),
            )
            .toList();
        final originMark = mapped[i]?.marks
            .where((m) => m.type == type)
            .firstOrNull;
        final SemanticMark? local;
        if (originMark == null) {
          local = null;
        } else if (type == 'link' &&
            (originMark.attrs['href'] != span.attr ||
                isAutoMark(originMark) != wantsAutoLink)) {
          final nextAttrs = <String, dynamic>{
            ...originMark.attrs,
            'href': span.attr,
            if (originMark.attrs['data-orig-href'] != null)
              'data-orig-href': span.attr,
          };
          if (wantsAutoLink) {
            if (!isAutoMark(originMark)) nextAttrs['markup'] = 'linkify';
          } else if (isAutoMark(originMark)) {
            nextAttrs.remove('markup');
          }
          local = SemanticMark(type, nextAttrs);
        } else {
          local = originMark;
        }
        if (local == null &&
            candidates.any(
              (m) => !sameSemanticMarks([m], [candidates.first]),
            )) {
          throw const SemanticEditorUnsupported('mark 未知属性来源有歧义');
        }
        marks.add(
          local ??
              candidates.firstOrNull ??
              SemanticMark(
                type,
                type == 'link'
                    ? {
                        'href': span.attr,
                        if (wantsAutoLink) 'markup': 'linkify',
                      }
                    : const {},
              ),
        );
      }
      marks.sort(
        (a, b) => _semanticMarkOrder
            .indexOf(a.type)
            .compareTo(_semanticMarkOrder.indexOf(b.type)),
      );
      if (atom != null) {
        final rewritten = _rewriteSemanticAtom(mapped[i]!, atom);
        if (atom is LinkRun &&
            rewritten.type != 'hashtag' &&
            rewritten.type != 'onebox_inline') {
          marks.add(rewritten.marks.firstWhere((m) => m.type == 'link'));
        }
        marks.sort(
          (a, b) => _semanticMarkOrder
              .indexOf(a.type)
              .compareTo(_semanticMarkOrder.indexOf(b.type)),
        );
        // 格式集合未变化时保留原来源顺序与实例；新增/删除格式时按 schema 规范顺序排列。
        final sameSet =
            rewritten.marks.length == marks.length &&
            rewritten.marks.every(
              (original) =>
                  marks.any((m) => sameSemanticMarks([original], [m])),
            );
        final marked = sameSet ? rewritten : rewritten.copy(marks: marks);
        if (_semanticInlineAtom(marked) == null) {
          throw const SemanticEditorUnsupported('atom 格式来源无法无损表达');
        }
        result.add(marked);
        continue;
      }
      final textOrigin = mapped[i];
      if (next.text[i] == '\n') {
        final origin = textOrigin != null && _semanticInlineBreak(textOrigin)
            ? textOrigin
            : null;
        final soft = next.softBreaks.contains(i);
        result.add(
          SemanticNode(
            'hard_break',
            attrs: {
              ...?origin?.attrs,
              if (origin == null || (origin.attrs['soft'] == true) != soft)
                'soft': soft,
            },
            marks: marks,
          ),
        );
        continue;
      }
      final attrs =
          textOrigin == null ||
              textOrigin.type != 'text' ||
              _semanticInlineAtom(textOrigin) != null
          ? const <String, dynamic>{}
          : textOrigin.attrs;
      final sameOrigin = i > 0 && identical(mapped[i], mapped[i - 1]);
      final isBareAutoLink = marks.any(
        (m) =>
            m.type == 'link' && {'linkify', 'bare'}.contains(m.attrs['markup']),
      );
      if (result.isNotEmpty &&
          result.last.type == 'text' &&
          _semanticInlineAtom(result.last) == null &&
          sameSemanticMarks(result.last.marks, marks) &&
          (sameOrigin || !isBareAutoLink) &&
          mapEquals(
            _attrsWithoutLiteralSource(result.last.attrs),
            _attrsWithoutLiteralSource(attrs),
          )) {
        final keepLiteral = sameOrigin && mapEquals(result.last.attrs, attrs);
        result[result.length - 1] = SemanticNode(
          'text',
          text: '${result.last.text}${next.text[i]}',
          attrs: keepLiteral
              ? result.last.attrs
              : _attrsWithoutLiteralSource(result.last.attrs),
          marks: result.last.marks,
        );
      } else {
        result.add(
          SemanticNode('text', text: next.text[i], attrs: attrs, marks: marks),
        );
      }
    }
    // 改写或合并后移除失效的 literalSource；完全未改动的 inline 尽量复用原对象。
    return [
      for (final rawNode in result)
        (() {
          final node =
              rawNode.type == 'text' &&
                  rawNode.attrs.containsKey('literalSource') &&
                  rawNode.attrs['literalSource'] != rawNode.text
              ? rawNode.copy(attrs: _attrsWithoutLiteralSource(rawNode.attrs))
              : rawNode;
          return parent.content
                  .where(
                    (oldNode) =>
                        oldNode.type == node.type &&
                        listEquals(oldNode.content, node.content) &&
                        oldNode.text == node.text &&
                        mapEquals(oldNode.attrs, node.attrs) &&
                        sameSemanticMarks(oldNode.marks, node.marks),
                  )
                  .firstOrNull ??
              node;
        })(),
    ];
  }
}

Map<String, dynamic> _attrsWithoutLiteralSource(Map<String, dynamic> attrs) {
  if (!attrs.containsKey('literalSource')) return attrs;
  return {
    for (final e in attrs.entries)
      if (e.key != 'literalSource') e.key: e.value,
  };
}

/// 扁平编辑模型中同区间不同样式的列表顺序无语义差异；
/// 语义树按 [SemanticSchema.markOrder] 规范化后，回投影验证以多重集合比较 marks。
bool _sameEditableContent(EditableTextContent a, EditableTextContent b) {
  if (a == b) return true;
  if (a.text != b.text ||
      a.marks.length != b.marks.length ||
      !mapEquals(a.atoms, b.atoms) ||
      !setEquals(a.softBreaks, b.softBreaks)) {
    return false;
  }
  final rest = [...b.marks];
  for (final m in a.marks) {
    if (!rest.remove(m)) return false;
  }
  return true;
}

Set<SemanticNode> _collectIdentityNodes(SemanticNode root) {
  final nodes = Set<SemanticNode>.identity();
  void visit(SemanticNode node) {
    if (!nodes.add(node)) return;
    for (final child in node.content) {
      visit(child);
    }
  }

  visit(root);
  return nodes;
}

/// 按路径剥离未提交的临时节点，同时保持所有未触碰兄弟子树的 identical 身份。
SemanticNode _stripTransientsPreservingIdentity(SemanticEditorProjection p) {
  if (p._transients.isEmpty) return p.source;
  final excluded = p._transients.values
      .map((ids) => _transientPath(p, ids))
      .toSet();
  SemanticNode? visit(SemanticNode node, String path) {
    if (excluded.contains(path)) return null;
    if (node.content.isEmpty) return node;
    List<SemanticNode>? changed;
    for (var i = 0; i < node.content.length; i++) {
      final original = node.content[i];
      final child = visit(original, '$path/$i');
      if (!identical(child, original)) {
        changed ??= node.content.sublist(0, i);
      }
      if (changed != null && child != null) {
        changed.add(child);
      }
    }
    return changed == null ? node : node.copy(content: changed);
  }

  return visit(p.source, '') ?? SemanticNode('doc');
}

/// 仅对相对于 [previous] 新增或变更的子树做差量 Schema 校验，
/// 自动跳过未改动的旧子树（identical）并排除未提交的临时占位节点。
void _checkSemanticTreeDelta(
  SemanticEditorProjection previous,
  SemanticEditorProjection next,
) {
  final exportable = _stripTransientsPreservingIdentity(next);
  final oldNodes = _collectIdentityNodes(previous.source);
  try {
    SemanticSchema().check(
      exportable,
      strictFootnotes: false,
      skipNodes: oldNodes,
      allowOpaqueBlocks: true,
    );
  } on SemanticCodecUnsupported catch (error) {
    throw SemanticEditorUnsupported(error.message);
  }
}

Set<int> _collectFootnoteRefIds(SemanticEditorProjection projection) {
  final excluded = projection._transients.isEmpty
      ? const <String>{}
      : projection._transients.values
            .map((ids) => _transientPath(projection, ids))
            .toSet();
  final refs = <int>{};
  void visit(SemanticNode node, String path) {
    if (excluded.contains(path)) return;
    if (node.type == 'footnote_ref' && node.attrs['id'] is int) {
      refs.add(node.attrs['id'] as int);
    }
    for (var i = 0; i < node.content.length; i++) {
      visit(node.content[i], '$path/$i');
    }
  }

  visit(projection.source, '');
  return refs;
}

class _PruneOrphanFootnotes {
  const _PruneOrphanFootnotes(this.target, this.pruned);
  final SemanticEditorProjection target;
  final SemanticEditorProjection pruned;
}

class _PruneSemanticPad {
  const _PruneSemanticPad(this.target, this.pruned);
  final SemanticEditorProjection target;
  final SemanticEditorProjection pruned;
}

class _ReplaceCurrentSnapshot {
  const _ReplaceCurrentSnapshot(this.target, this.next);
  final SemanticEditorProjection target;
  final SemanticEditorProjection next;
}

/// 从当前快照同步删除已无正文引用的脚注定义；若脚注块变空则整块移除。
SemanticEditorProjection? _pruneOrphanFootnotesPlan(
  SemanticEditorProjection current,
  Set<int> deadIds,
) {
  if (deadIds.isEmpty) return null;
  final transientPaths = current._transients.isEmpty
      ? const <String>{}
      : current._transients.values
            .map((ids) => _transientPath(current, ids))
            .toSet();

  SemanticNode? prune(SemanticNode node, String path) {
    if (transientPaths.contains(path)) return node;
    if (node.type == 'footnote_block') {
      final kept = <SemanticNode>[];
      for (final child in node.content) {
        if (child.type == 'footnote' &&
            child.attrs['id'] is int &&
            deadIds.contains(child.attrs['id'])) {
          continue;
        }
        kept.add(child);
      }
      if (kept.length == node.content.length) return node;
      if (kept.isEmpty) return null;
      return node.copy(content: kept);
    }
    if (node.content.isEmpty) return node;
    List<SemanticNode>? changed;
    for (var i = 0; i < node.content.length; i++) {
      final original = node.content[i];
      final next = prune(original, '$path/$i');
      if (!identical(next, original)) {
        changed ??= node.content.sublist(0, i);
      }
      if (changed != null && next != null) {
        changed.add(next);
      }
    }
    return changed == null ? node : node.copy(content: changed);
  }

  final prunedTree = prune(current.source, '') ?? SemanticNode('doc');
  if (identical(prunedTree, current.source)) return null;

  final projected = SemanticEditorProjection.project(prunedTree);
  final plan = SemanticEditorProjection._(prunedTree);
  plan._transients.addAll(current._transients);
  final used = <String>{};
  final frames = <String, ContainerFrame>{};
  final entries =
      <(
        EditorBlock generated,
        SemanticNode? source,
        String? path,
        EditorBlock? prior,
        EditorBlock? shrunkFootnoteBlock,
        String id,
      )>[];
  for (final generated in projected._blocks) {
    final source = projected._sources[generated.id];
    final path = projected._paths[generated.id];
    EditorBlock? prior;
    if (source != null) {
      prior = current._blocks
          .where(
            (b) =>
                !used.contains(b.id) &&
                identical(current._sources[b.id], source),
          )
          .firstOrNull;
    } else {
      prior = current._blocks
          .where(
            (b) => !used.contains(b.id) && !current._paths.containsKey(b.id),
          )
          .firstOrNull;
    }
    // 缩减条目后的 footnote_block 复用共享残留条目的原岛 id，避免块身份漂移。
    final shrunkFootnoteBlock = prior == null && source?.type == 'footnote_block'
        ? current._blocks
              .where(
                (b) =>
                    !used.contains(b.id) &&
                    current._sources[b.id]?.type == 'footnote_block' &&
                    source!.content.any(
                      (c) => current._sources[b.id]!.content.any(
                        (oldChild) => identical(oldChild, c),
                      ),
                    ),
              )
              .firstOrNull
        : null;
    final id =
        prior?.id ??
        shrunkFootnoteBlock?.id ??
        'semantic_fragment_${_fragmentId++}';
    used.add(id);
    _seedReusableFrames(frames, generated, prior ?? shrunkFootnoteBlock);
    entries.add((generated, source, path, prior, shrunkFootnoteBlock, id));
  }
  for (final (generated, source, path, prior, shrunkFootnoteBlock, id)
      in entries) {
    if (prior != null) {
      plan._blocks.add(prior);
    } else if (source?.type == 'footnote_block' && generated is IslandBlock) {
      final mapped = _mapGeneratedFrames(
        frames,
        generated,
        shrunkFootnoteBlock,
      );
      final rebuilt = _projectSemanticBlock(source!, id)!;
      plan._blocks.add(
        IslandBlock(id: id, node: rebuilt, containers: mapped ?? const []),
      );
    } else {
      final mapped = _mapGeneratedFrames(frames, generated, null);
      plan._blocks.add(_fragmentBlockId(generated, id, mapped));
    }
    if (source != null) {
      plan._sources[id] = source;
      plan._paths[id] = path!;
    }
  }
  _validateTransients(current, plan.blocks);
  return plan;
}

/// 在 EditorState 提交前计算树快照；失败不会进入正文和历史。
class _SemanticBinding
    implements
        EditorDocumentBinding,
        EditorDocumentHistoryBinding,
        EditorDocumentIntentBinding,
        EditorDocumentExportBinding {
  @override
  String exportDocument(Object state, {List<EditorBlock>? fragment}) =>
      _exportSemanticDocument(state as SemanticEditorProjection, fragment);

  @override
  String exportSelection(Object state, EditorSelection selection,
      {required List<EditorBlock> blocks}) {
    final snapshot = state as SemanticEditorProjection;
    return _exportSemanticSelection(snapshot, selection, liveBlocks: blocks);
  }

  @override
  EditorDocumentHistorySnapshot remapHistory(
    EditorDocumentHistorySnapshot snapshot,
    Object operation,
  ) {
    if (operation is _PruneOrphanFootnotes) {
      return identical(snapshot.documentState, operation.target)
          ? EditorDocumentHistorySnapshot(
              operation.pruned.blocks,
              operation.pruned,
            )
          : snapshot;
    }
    if (operation is _PruneSemanticPad) {
      return identical(snapshot.documentState, operation.target)
          ? EditorDocumentHistorySnapshot(
              operation.pruned.blocks,
              operation.pruned,
            )
          : snapshot;
    }
    if (operation is _ReplaceCurrentSnapshot) {
      return identical(snapshot.documentState, operation.target)
          ? EditorDocumentHistorySnapshot(
              operation.next.blocks,
              operation.next,
            )
          : snapshot;
    }
    return _remapTransientHistory(snapshot, operation);
  }

  _SemanticBinding(this.projection);
  final SemanticEditorProjection projection;
  SemanticEditorProjection? trustedPlan;
  SemanticEditorProjection? _lastPreparedProjection;
  final Set<int> _pendingRemovedFootnoteRefs = <int>{};

  void _recordPreparedProjection(
    SemanticEditorProjection previous,
    SemanticEditorProjection next,
  ) {
    _lastPreparedProjection = next;
    // 无脚注定义块的文档直接快退，零额外整树遍历开销。
    if (!previous._sources.values.any((n) => n.type == 'footnote_block')) {
      return;
    }
    final removed = _collectFootnoteRefIds(
      previous,
    ).difference(_collectFootnoteRefIds(next));
    if (removed.isNotEmpty) {
      _pendingRemovedFootnoteRefs.addAll(removed);
    }
  }

  SemanticEditorProjection? takePendingFootnotePrune(
    SemanticEditorProjection current,
  ) {
    final matched = identical(current, _lastPreparedProjection);
    _lastPreparedProjection = null;
    if (!matched || _pendingRemovedFootnoteRefs.isEmpty) {
      _pendingRemovedFootnoteRefs.clear();
      return null;
    }
    final pending = {..._pendingRemovedFootnoteRefs};
    _pendingRemovedFootnoteRefs.clear();
    final deadIds = pending.difference(_collectFootnoteRefIds(current));
    if (deadIds.isEmpty) return null;
    return _pruneOrphanFootnotesPlan(current, deadIds);
  }

  @override
  Object prepareWithIntent(
    Object? previousState,
    List<EditorBlock> blocks,
    EditorStructureIntent intent,
  ) {
    if (trustedPlan != null) return prepare(previousState, blocks);
    try {
      final previous = previousState as SemanticEditorProjection? ?? projection;
      final next = previous.synchronizeSnapshot(blocks, intent: intent);
      _recordPreparedProjection(previous, next);
      return next;
    } on SemanticEditorUnsupported catch (error) {
      throw EditorDocumentRejection(
        error.message,
        code: 'semantic_unsupported',
      );
    }
  }

  @override
  Object prepare(Object? previousState, List<EditorBlock> normalizedBlocks) {
    try {
      final previous = previousState as SemanticEditorProjection? ?? projection;
      final plan = trustedPlan;
      if (plan != null) {
        // 提交前一次性消费，通知监听器不能复用此操作的授权。
        trustedPlan = null;
        if (!listEquals(plan.blocks, normalizedBlocks)) {
          throw const SemanticEditorUnsupported('显式片段计划与提交块不一致');
        }
        _recordPreparedProjection(previous, plan);
        return plan;
      }
      final next = previous.synchronizeSnapshot(normalizedBlocks);
      _recordPreparedProjection(previous, next);
      return next;
    } on SemanticEditorUnsupported catch (error) {
      throw EditorDocumentRejection(
        error.message,
        code: 'semantic_unsupported',
      );
    }
  }
}

/// 真实 EditorState 的语义绑定；IR 使用只读归一化块，不经过 Markdown。
/// undo/redo 与正文同时恢复已批准的树快照，不额外维护一套历史。
class SemanticEditorSession extends ChangeNotifier {
  SemanticEditorSession(SemanticNode source)
    : projection = SemanticEditorProjection.project(source) {
    _binding = _SemanticBinding(projection);
    editor = EditorState(blocks: projection.blocks, documentBinding: _binding);
    editor.addListener(_onEditorChanged);
  }
  final SemanticEditorProjection projection;
  late final EditorState editor;
  late final _SemanticBinding _binding;
  final Set<Object> _usedTransientTokens = {};
  SemanticNode get tree =>
      (editor.documentBindingState as SemanticEditorProjection).source;

  /// 按对象目标从当前已批准语义树直接裁剪序列化，避免经扁平片段反推触发拒编（P0-07）。
  /// 返回 null 表示对象已失效、为临时占位或对应语义子树不可导出。
  String? exportObjectMarkdown(EditorObjectTarget target) {
    final snapshot = editor.documentBindingState as SemanticEditorProjection?;
    if (snapshot == null) return null;
    return _exportSemanticObject(snapshot, editor, target);
  }

  /// 按语义树精确路径替换单个块（兼容顶层与任意容器内，#C6）。
  bool replaceBlockWithNode(
    String blockId,
    SemanticNode replacement, {
    bool recordHistory = true,
  }) => _replaceBlockWithNodeImpl(
    blockId,
    replacement,
    recordHistory: recordHistory,
  );

  /// 将独立软行链接升级为块级 `onebox`（支持软换行拆段与文末补空段）。
  bool promoteLinkToOnebox({
    required String blockId,
    required int start,
    required int end,
    required String url,
    required String html,
    bool appendTrailingParagraph = false,
    bool recordHistory = false,
  }) => _promoteLinkToOneboxImpl(
    blockId: blockId,
    start: start,
    end: end,
    url: url,
    html: html,
    appendTrailingParagraph: appendTrailingParagraph,
    recordHistory: recordHistory,
  );

  /// 将行内链接升级为 `onebox_inline` 行内预览原子（保留外层 marks）。
  bool promoteLinkToInlineOnebox({
    required String blockId,
    required int start,
    required int end,
    required String url,
    required String title,
    String? cssClass,
    bool recordHistory = false,
  }) => _promoteLinkToInlineOneboxImpl(
    blockId: blockId,
    start: start,
    end: end,
    url: url,
    title: title,
    cssClass: cssClass,
    recordHistory: recordHistory,
  );

  /// 将块级 `onebox` 退回为链接段落（`autolink: true` 输出 `<url>`，无协议补 `https://`）。
  bool demoteOneboxToLink(
    String blockId, {
    required String url,
    bool autolink = true,
    bool recordHistory = true,
  }) => _demoteOneboxToLinkImpl(
    blockId,
    url: url,
    autolink: autolink,
    recordHistory: recordHistory,
  );

  /// 将 `onebox_inline` 退回为链接并保留全部外层 marks。
  bool demoteInlineOneboxToLink({
    required String blockId,
    required int atomOffset,
    required String url,
    bool autolink = true,
    bool recordHistory = true,
  }) => _demoteInlineOneboxToLinkImpl(
    blockId: blockId,
    atomOffset: atomOffset,
    url: url,
    autolink: autolink,
    recordHistory: recordHistory,
  );

  void _onEditorChanged() {
    final current = editor.documentBindingState as SemanticEditorProjection?;
    if (current != null) {
      final prunedPad = current._stalePadPruned;
      if (prunedPad != null) {
        current._stalePadPruned = null;
        editor.remapDocumentHistory(_PruneSemanticPad(current, prunedPad));
        return;
      }
      final pruned = _binding.takePendingFootnotePrune(current);
      if (pruned != null) {
        // 仅重写当前快照而不改动 undo 历史，使单步 undo 同步恢复正文引用与脚注定义。
        editor.remapDocumentHistory(_PruneOrphanFootnotes(current, pruned));
        return;
      }
    }
    notifyListeners();
  }

  @override
  void dispose() {
    editor.removeListener(_onEditorChanged);
    editor.dispose();
    super.dispose();
  }
}
