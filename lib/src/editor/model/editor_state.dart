/// 编辑器文档状态与事务。
///
/// 设计:**不可变快照 + 事务栈**(对齐 ProseMirror 的 state/transaction,
/// 但简化为快照制 —— composer 级文档规模,整表快照成本可忽略):
/// - 文档 = `List<EditorBlock>`(TextBlock 段落/标题/列表项 + IslandBlock
///   只读孤岛,见 editor_block.dart);
/// - 每个编辑方法产生新快照并 push 历史;
/// - undo/redo = 历史栈上换快照;
/// - IME composing 是**状态而非内容**:composing 文本已实时进文档,
///   [composing] 只记录"当前块里哪一段是未上屏预编辑"(画下划线用)。
///
/// **孤岛选区语义**(M2):岛占 1 个选区单位(offset 0/1)。
/// - 退格/删除对岛是两段式:第一次整选,再按才删(主流编辑器的对象删除);
/// - deleteSelection 端点四象限:from=island@0 → 岛计入删除,@1 → 保留;
///   to=island@1 → 计入,@0 → 保留;
/// - 水平移动一步 = 整选岛,再一步 = 落到另一侧。
///
/// **不变量**:文档至少含一个 TextBlock(全岛时自动补空段)。
///
/// 历史合并(seal):连续打字/composing 过程产生的快照合并为一个 undo 步,
/// [sealHistory] 在 composition 结束、结构操作、空闲超时(800ms)时调用。
library;

import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show TextRange;

import 'package:characters/characters.dart';
import 'package:flutter/foundation.dart';

import '../../node/node.dart';
import 'editable_text_content.dart';
import 'editor_block.dart';
import 'editor_document_binding.dart';
import 'inline_markdown_parser.dart';
import 'inline_spin.dart';
import 'ir_active_block_buffer.dart';
import 'markdown_serializer.dart';

export 'editor_block.dart';
export 'editor_document_binding.dart';

/// 将偏移 [offset] 钳制到 `[0, text.length]` 并对齐到合法 UTF-16 边界。
///
/// 若落点恰好位于高代理 (`0xD800..0xDBFF`) 与低代理 (`0xDC00..0xDFFF`) 之间，
/// 向前回退 1 个 code unit 到该代理对起点，防止拆断 Emoji 等非 BMP 字符。
int snapToValidUtf16Offset(String text, int offset) {
  final clamped = offset.clamp(0, text.length);
  if (clamped > 0 && clamped < text.length) {
    final prev = text.codeUnitAt(clamped - 1);
    final curr = text.codeUnitAt(clamped);
    if (prev >= 0xD800 && prev <= 0xDBFF && curr >= 0xDC00 && curr <= 0xDFFF) {
      return clamped - 1;
    }
  }
  return clamped;
}

/// 编辑器光标/选区:块 id + 块内**编辑文本偏移**(渲染偏移换算在视图层)。
/// 孤岛块的合法 offset 仅 0(前)/1(后)。
@immutable
class EditorPosition {
  const EditorPosition({required this.blockId, required this.offset});

  final String blockId;
  final int offset;

  EditorPosition copyWith({String? blockId, int? offset}) => EditorPosition(
        blockId: blockId ?? this.blockId,
        offset: offset ?? this.offset,
      );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is EditorPosition &&
          runtimeType == other.runtimeType &&
          blockId == other.blockId &&
          offset == other.offset;

  @override
  int get hashCode => Object.hash(blockId, offset);

  @override
  String toString() => 'EditorPosition($blockId @$offset)';
}

@immutable
class EditorSelection {
  const EditorSelection({required this.base, required this.extent});

  const EditorSelection.collapsed(EditorPosition position)
      : base = position,
        extent = position;

  final EditorPosition base;
  final EditorPosition extent;

  bool get isCollapsed => base == extent;
  bool get isSingleBlock => base.blockId == extent.blockId;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is EditorSelection &&
          runtimeType == other.runtimeType &&
          base == other.base &&
          extent == other.extent;

  @override
  int get hashCode => Object.hash(base, extent);

  @override
  String toString() => 'EditorSelection($base → $extent)';
}

/// 编辑器工作模式。
///
/// 两者共享同一份文档模型/序列化/输入规则,只在**格式边界的交互语义**
/// 上分叉(显形、mark 末端二态停位、退格物化)。
enum EditorMode {
  /// 所见即所得(默认):任何时候不显形字面定界符;mark 末端无内/外
  /// 二态停位(左右键直接过界);退格恒删字符 / mark 自然收缩,
  /// 不把 mark 物化为字面定界符。
  wysiwyg,

  /// 即时渲染(instant render):光标进入行内 mark 范围时两端显形淡色
  /// 字面定界符;mark 末端有内/外二态停位;外侧(及非 inclusive mark
  /// 末端)退格把 mark 物化为字面定界符。
  ir,
}

/// 历史快照(undo 单元)。
@immutable
class _HistoryEntry {
  const _HistoryEntry({required this.blocks, required this.selection,
    this.documentBindingState});

  final Object? documentBindingState;

  final List<EditorBlock> blocks;
  final EditorSelection? selection;
}

/// 输入规则单槽即时回滚快照（仅在规则刚刚触发后的紧接着一次退格生效）。
@immutable
class _InputRuleUndoEntry {
  const _InputRuleUndoEntry({
    required this.before,
    required this.appliedSelection,
    required this.appliedRevision,
  });

  /// 规则触发前的不可变快照（含块列表、选区与文档绑定状态）。
  final _HistoryEntry before;

  /// 规则落地后的折叠光标位置（命中前校验光标未移走）。
  final EditorPosition appliedSelection;

  /// 规则落地后的文档修订号（命中前校验未发生其他编辑）。
  final int appliedRevision;
}

/// A snapshot of the editing location and its text block. Unrelated document
/// changes must not request scrolling back to a caret the user scrolled away from.
typedef EditorCaretRevealKey = (EditorSelection?, TextBlock?);

/// 编辑器状态机。
class EditorState extends ChangeNotifier {
  EditorState({required List<EditorBlock> blocks, this.documentBinding})
      : _blocks = List.unmodifiable(
          blocks.any((b) => b is TextBlock)
              ? blocks
              // 不变量:文档至少一个 TextBlock(全岛/空输入自动补空段;
              // id 用不会与 e_N 冲突的保留名,后续编辑发号从 e_0 起)
              : [
                  ...blocks,
                  TextBlock(
                    id: 'e_auto_pad',
                    content: EditableTextContent.empty,
                  ),
                ],
        ) {
    _documentBindingState = documentBinding?.prepare(null, exportBlocks());
    // id 计数器越过既有 e_N,防碰撞
    _advanceIdCounter(_blocks);
  }

  static final _blockIdCounterPattern = RegExp(r'^e_(\d+)$');

  void _advanceIdCounter(Iterable<EditorBlock> blocks) {
    for (final b in blocks) {
      final m = _blockIdCounterPattern.firstMatch(b.id);
      if (m != null) {
        final n = int.parse(m.group(1)!);
        if (n >= _idCounter) _idCounter = n + 1;
      }
    }
  }

  /// 便捷构造:从纯文本段落列表建文档。
  factory EditorState.fromTexts(List<String> paragraphs) {
    var counter = 0;
    return EditorState(
      blocks: [
        for (final t in (paragraphs.isEmpty ? [''] : paragraphs))
          TextBlock(
            id: 'e_${counter++}',
            content: EditableTextContent(text: t),
          ),
      ],
    );
  }

  /// 绑定在构造时固定，避免既有历史缺少对应语义快照。
  final EditorDocumentBinding? documentBinding;
  Object? _documentBindingState;

  /// 与当前正文同步发布的不可变语义快照；无绑定时为 null。
  Object? get documentBindingState => _documentBindingState;

  /// 将活跃源缓冲坐标系下的选区折算回当前 L1 `_blocks` 坐标系（供历史快照使用）。
  EditorSelection _toL1Selection(EditorSelection liveSel) {
    final buf = _irBuffer;
    if (buf == null) return liveSel;
    final baseIn = liveSel.base.blockId == buf.blockId;
    final extentIn = liveSel.extent.blockId == buf.blockId;
    if (!baseIn && !extentIn) return liveSel;
    final mapped = buf.mapSourceOffsetsToL1([
      if (baseIn) liveSel.base.offset,
      if (extentIn) liveSel.extent.offset,
    ]);
    var k = 0;
    final nextBase =
        baseIn ? liveSel.base.copyWith(offset: mapped[k++]) : liveSel.base;
    final nextExtent = extentIn
        ? liveSel.extent.copyWith(offset: mapped[k++])
        : liveSel.extent;
    if (nextBase == liveSel.base && nextExtent == liveSel.extent) {
      return liveSel;
    }
    return EditorSelection(base: nextBase, extent: nextExtent);
  }

  _HistoryEntry get _currentHistoryEntry => _HistoryEntry(
    blocks: _blocks,
    selection: _selection == null ? null : _toL1Selection(_selection!),
    documentBindingState: _documentBindingState,
  );

  /// 原子重写当前及全部历史；不增加 undo 步，也不清空 redo。
  /// 绑定必须同时给出正文与语义快照，禁止只映射一侧。
  void remapDocumentHistory(Object operation) {
    final binding = documentBinding;
    if (binding is! EditorDocumentHistoryBinding) {
      throw StateError('当前绑定未实现历史重映射协议');
    }
    runAtomicEdit(() {
      _flushIrActiveBlockInternal(deactivate: true, notify: false);
      _HistoryEntry map(_HistoryEntry entry) {
        // IR 模式下先将快照与选区同步折算到折叠态坐标系，避免物化态坐标与
        // 语义重映射后的折叠块错位。
        final baseEntry =
            _mode == EditorMode.ir ? _foldHistoryEntry(entry) : entry;
        final mapped = (binding as EditorDocumentHistoryBinding).remapHistory(
          EditorDocumentHistorySnapshot(
            baseEntry.blocks,
            baseEntry.documentBindingState,
          ),
          operation,
        );
        final blocks = mapped.blocks;
        if (!blocks.any((b) => b is TextBlock) ||
            blocks.map((b) => b.id).toSet().length != blocks.length) {
          throw StateError('历史映射必须保留文本落点和唯一块 id');
        }
        EditorPosition position(EditorPosition old) {
          final surviving =
              blocks.where((b) => b.id == old.blockId).firstOrNull;
          if (surviving != null) {
            final offset = surviving is TextBlock
                ? snapToValidUtf16Offset(surviving.content.text, old.offset)
                : old.offset.clamp(0, surviving.selectionLength);
            return EditorPosition(blockId: surviving.id, offset: offset);
          }
          final index = baseEntry.blocks.indexWhere((b) => b.id == old.blockId);
          final anchor = index < 0 ? 0 : index.clamp(0, blocks.length - 1);
          // 原块被删或替换时优先向后找最近 TextBlock（落段首 0），
          // 无则向前找最近 TextBlock（落段尾），绝不将光标落到 IslandBlock。
          for (var i = anchor; i < blocks.length; i++) {
            final candidate = blocks[i];
            if (candidate is TextBlock) {
              return EditorPosition(blockId: candidate.id, offset: 0);
            }
          }
          for (var i = anchor - 1; i >= 0; i--) {
            final candidate = blocks[i];
            if (candidate is TextBlock) {
              return EditorPosition(
                blockId: candidate.id,
                offset: candidate.content.length,
              );
            }
          }
          final fallback = blocks.firstWhere((b) => b is TextBlock);
          return EditorPosition(blockId: fallback.id, offset: 0);
        }
        final selection = baseEntry.selection;
        return _HistoryEntry(blocks: blocks,
          documentBindingState: mapped.documentState,
          selection: selection == null ? null : EditorSelection(
            base: position(selection.base), extent: position(selection.extent)));
      }
      final current = map(_currentHistoryEntry);
      final undo = _undoStack.map(map).toList();
      final redo = _redoStack.map(map).toList();
      sealHistory();
      _undoStack..clear()..addAll(undo);
      _redoStack..clear()..addAll(redo);
      _blocks = current.blocks;
      _selection = current.selection;
      _documentBindingState = current.documentBindingState;
      _advanceIdCounter(current.blocks);
      for (final e in undo) {
        _advanceIdCounter(e.blocks);
      }
      for (final e in redo) {
        _advanceIdCounter(e.blocks);
      }
      _composing = TextRange.empty;
      _lastEditPos = null;
      _clearPending();
      _clearInputRuleUndo();
      _irReconcilePending = false;
      _pendingIrReconcileFrom = null;
      _docRevision++;
      if (_mode == EditorMode.ir) {
        _activateIrBufferForCurrentCollapsedSelection(notify: false);
      }
      _irVisualRevision++;
      notifyListeners();
    });
  }

  bool _atomicEditActive = false;
  bool _atomicEditNotified = false;
  bool _atomicHistoryRecorded = false;
  bool? _atomicTimerAction;

  /// 同步复合编辑：失败恢复全部编辑状态并原样抛出，成功最多通知一次。
  /// 嵌套调用加入外层事务，不创建保存点；不要在回调内吞掉编辑异常。
  /// 每次提交仍调用 binding.prepare，因此不支持的中间态仍可能被拒绝，
  /// 即使最终状态合法；最终态批量校验留待后续协议扩展。
  /// 首次历史记录保留既有合组规则，后续提交并入同一步；需要独立 undo
  /// 时调用方先 sealHistory。无历史提交不会凭空生成历史。不可执行异步
  /// 编辑、dispose 或依赖可回滚的外部副作用；binding 快照必须不可变。
  T runAtomicEdit<T>(T Function() edit) {
    if (_atomicEditActive) return edit();
    final blocks = _blocks;
    final selection = _selection;
    final composing = _composing;
    final revision = _docRevision;
    final bindingState = _documentBindingState;
    final undo = List<_HistoryEntry>.of(_undoStack);
    final redo = List<_HistoryEntry>.of(_redoStack);
    final openGroup = _openGroup;
    final pendingMarks = _pendingMarks;
    final pendingAnchor = _pendingAnchor;
    final pendingConsumedInComposing = _pendingConsumedInComposing;
    final pendingClearAttrMarks = _pendingClearAttrMarks;
    final lastEditPos = _lastEditPos;
    final lastInputRuleUndo = _lastInputRuleUndo;
    final idCounter = _idCounter;
    final mode = _mode;
    final softBreak = enterInsertsSoftBreak;
    final callout = pendingCalloutType;
    final island = _pendingIslandEdit;
    final reconcile = _irReconcilePending;
    final reconcileFrom = _pendingIrReconcileFrom;
    final irBuffer = _irBuffer?.clone();
    final irVisualRevision = _irVisualRevision;
    _atomicEditActive = true;
    _atomicEditNotified = false;
    _atomicHistoryRecorded = false;
    _atomicTimerAction = null;
    late T result;
    try {
      result = edit();
      if (result is Future) {
        throw StateError('runAtomicEdit 仅接受同步回调');
      }
    } catch (_) {
      _blocks = blocks;
      _selection = selection;
      _composing = composing;
      _docRevision = revision;
      _documentBindingState = bindingState;
      _undoStack..clear()..addAll(undo);
      _redoStack..clear()..addAll(redo);
      _openGroup = openGroup;
      _pendingMarks = pendingMarks;
      _pendingAnchor = pendingAnchor;
      _pendingConsumedInComposing = pendingConsumedInComposing;
      _pendingClearAttrMarks = pendingClearAttrMarks;
      _lastEditPos = lastEditPos;
      _lastInputRuleUndo = lastInputRuleUndo;
      _idCounter = idCounter;
      _mode = mode;
      enterInsertsSoftBreak = softBreak;
      pendingCalloutType = callout;
      _pendingIslandEdit = island;
      _irReconcilePending = reconcile;
      _pendingIrReconcileFrom = reconcileFrom;
      _irBuffer = irBuffer;
      _irVisualRevision = irVisualRevision;
      _atomicEditActive = false;
      _atomicEditNotified = false;
      _atomicHistoryRecorded = false;
      _atomicTimerAction = null;
      rethrow;
    }
    final notify = _atomicEditNotified;
    final timerAction = _atomicTimerAction;
    _atomicEditActive = false;
    _atomicEditNotified = false;
    _atomicHistoryRecorded = false;
    _atomicTimerAction = null;
    if (timerAction != null) _updateSealTimer(timerAction);
    if (notify) notifyListeners();
    return result;
  }

  @override
  void notifyListeners() {
    if (_atomicEditActive) {
      _atomicEditNotified = true;
      return;
    }
    super.notifyListeners();
  }

  // 同步回调期间保留原计时器，不取消也不续期。失败因此保留精确的
  // 原截止时间（含 fake_async）；成功才应用最后一次计时意图。
  void _updateSealTimer(bool schedule) {
    if (_atomicEditActive) {
      _atomicTimerAction = schedule;
      return;
    }
    _sealIdleTimer?.cancel();
    _sealIdleTimer = schedule ? Timer(_sealIdleDelay, sealHistory) : null;
  }

  List<EditorBlock> _blocks;
  List<EditorBlock> get blocks => _blocks;

  /// 空标题、列表项和引用各有自己的输入位置，不显示整篇正文的占位提示。
  bool get isEmptyDocument {
    final block = _blocks.first;
    return _blocks.length == 1 &&
        block is TextBlock &&
        block.isParagraph &&
        block.containers.isEmpty &&
        displayBlockFor(block).content.length == 0;
  }

  /// [InputRuleOutcome.calloutRequest] 命中时临时存放匹配到的 callout
  /// 类型(如 "note")。触发规则那一刻就把标记文本清空了,视图层收到
  /// outcome 时已经读不到原始 `[!note]` 字面量,靠这个字段带过去；
  /// 视图层读取后必须清空,一次性消费。
  String? pendingCalloutType;

  /// 文档修订号:每次 [_blocks] 快照替换 +1(选区/composing/IR 纯视觉变化不计)。
  /// 视图层用它区分「编辑引发的光标移动」(瞬时贴上)与「纯导航」(滑行)。
  int get docRevision => _docRevision;
  int _docRevision = 0;

  // -----------------------------------------------------------------
  // IR 混合路线 B' 活跃块源缓冲与跨作者公开契约
  // -----------------------------------------------------------------

  IrActiveBlockBuffer? _irBuffer;
  int _irVisualRevision = 0;

  /// IR 纯视觉显隐或活跃源缓冲更新版本号。
  ///
  /// 纯移动光标进出行内格式仅递增本版本号，绝不自增 [docRevision]、
  /// 不改写 [blocks]、不调用 `_commit`。
  int get irVisualRevision => _irVisualRevision;

  /// 返回供视图层与 IME 渲染/同步的展示块：
  /// 非 IR 模式或非活跃块 O(1) 原样返回 [block]；IR 活跃块返回携带当前源缓冲
  /// 内容的 [TextBlock]（保留原块全部块级属性）。
  TextBlock displayBlockFor(TextBlock block) {
    if (_mode != EditorMode.ir) return block;
    final buf = _irBuffer;
    if (buf == null || buf.blockId != block.id) return block;
    return buf.displayBlock(block);
  }

  /// 当前块是否为 `EditorMode.ir` 下光标所在的活跃块（折叠选区且光标在该文本块内，
  /// 非全选对象）。
  bool isIrActiveBlock(String blockId) {
    if (_mode != EditorMode.ir) return false;
    final sel = _selection;
    if (sel == null || !sel.isCollapsed || sel.extent.blockId != blockId) {
      return false;
    }
    return textBlockById(blockId) != null;
  }

  /// 返回 IR 模式下 [blockId] 用于行内语法显隐的源坐标偏移。
  ///
  /// - 非 IR 或非活跃缓冲块返回 null；
  /// - `hasComposing == true` 或 [freeze] 为 true 时严格冻结展开集，返回进入
  ///   冻结前记录的源偏移（可能为 null）；
  /// - 折叠光标在活跃块内时返回当前源偏移；
  /// - 从展开态发起的同块非折叠扩选期间返回进入扩选前冻结的源偏移，保持布局稳定。
  int? irEffectiveRevealOffsetFor(String blockId, {bool freeze = false}) {
    if (_mode != EditorMode.ir) return null;
    final buf = _irBuffer;
    if (buf == null || buf.blockId != blockId) return null;
    final sel = _selection;
    if (sel == null || !sel.isSingleBlock || sel.extent.blockId != blockId) {
      return null;
    }
    if (hasComposing || freeze || !sel.isCollapsed) {
      final frozen = buf.frozenRevealOffset;
      return frozen?.clamp(0, buf.sourceContent.length);
    }
    final live = sel.extent.offset.clamp(0, buf.sourceContent.length);
    buf.frozenRevealOffset = live;
    return live;
  }

  /// 将脏的 IR 活跃块源缓冲一次性无损折叠回 L1 权威 [blocks] 与文档绑定，
  /// 并收口活跃缓冲、将选区同步映射回 L1 折叠坐标。
  ///
  /// 纯移动光标未产生脏改写时，绝不调用 `_commit`、不递增 [docRevision]、
  /// 不产生撤销记录。
  void flushIrActiveBlock() {
    _flushIrActiveBlockInternal(deactivate: true);
  }

  /// IR 模式下裸 `Tab` 一键跃过展开态行内格式闭定界符（如 `**bold|**`、
  /// `` `code|` ``、`[text|](url)`、`~~del|~~`）。
  ///
  /// 仅在 IR 模式、非列表项、无 composing、折叠选区且光标位于展开态闭定界符前
  /// 或闭定界符内部时生效，将光标跃至闭定界符外侧并返回 true（否则返回 false）。
  /// 纯光标移动：绝不修改 [blocks]、不自增 [docRevision]、不产历史。
  bool jumpOutOfIrClosingDelimiter() {
    if (_mode != EditorMode.ir || hasComposing) return false;
    final sel = _selection;
    if (sel == null || !sel.isCollapsed) return false;
    final blockId = sel.extent.blockId;
    final block = textBlockById(blockId);
    if (block == null || block.isListItem) return false;
    final buf = _irBuffer;
    if (buf == null || buf.blockId != blockId) return false;
    final target = buf.closingDelimiterJumpTarget(sel.extent.offset);
    if (target == null) return false;
    _selection = EditorSelection.collapsed(
      EditorPosition(blockId: blockId, offset: target),
    );
    buf.frozenRevealOffset = target;
    _irReconcilePending = false;
    _pendingIrReconcileFrom = null;
    _clearPending();
    _clearInputRuleUndo();
    _lastEditPos = null;
    _irVisualRevision++;
    notifyListeners();
    return true;
  }

  /// 构造展示态块表副本（将活跃块替换为 [displayBlockFor]），供语义选区导出按
  /// 当前展示坐标系切片。
  List<EditorBlock> _displayBlocksSnapshot() {
    final buf = _irBuffer;
    if (_mode != EditorMode.ir || buf == null) return _blocks;
    final idx = indexOfBlock(buf.blockId);
    if (idx < 0 || _blocks[idx] is! TextBlock) return _blocks;
    final raw = _blocks[idx] as TextBlock;
    final display = buf.displayBlock(raw);
    if (identical(display, raw)) return _blocks;
    final copy = [..._blocks];
    copy[idx] = display;
    return copy;
  }

  /// 若当前处于 IR 模式且选区折叠在某个 [TextBlock] 上，从 L1 只读派生活跃缓冲
  /// 并将 L1 折叠坐标映射到源坐标（零 `_commit`、零 `docRevision` 递增）。
  void _activateIrBufferForCurrentCollapsedSelection({
    bool freezeInitialReveal = false,
    bool notify = true,
  }) {
    if (_mode != EditorMode.ir) return;
    final sel = _selection;
    if (sel == null || !sel.isCollapsed) return;
    final block = textBlockById(sel.extent.blockId);
    if (block == null) return;
    final derived = IrActiveBlockBuffer.derive(
      block,
      foldedCarets: [sel.extent.offset],
      boundaryOutside: true,
      freezeInitialReveal: freezeInitialReveal,
    );
    _irBuffer = derived.buffer;
    _selection = EditorSelection.collapsed(
      EditorPosition(blockId: block.id, offset: derived.sourceCarets.first),
    );
    _composing = _clampComposing(_composing, _selection);
    _irVisualRevision++;
    if (notify) notifyListeners();
  }

  /// 内部落盘/收口活跃块源缓冲。
  ///
  /// - [deactivate] 为 true 时退出活跃态并将指向该块的选区折算回 L1 坐标；
  /// - [deactivate] 为 false 时仅在 `dirty == true` 时落盘回 L1 并保留活跃源缓冲
  ///   （供只读导出路径使用，未脏时完全无副作用）。
  void _flushIrActiveBlockInternal({
    required bool deactivate,
    bool notify = true,
  }) {
    final buf = _irBuffer;
    if (buf == null) return;
    final blockIdx = indexOfBlock(buf.blockId);
    if (blockIdx < 0 || _blocks[blockIdx] is! TextBlock) {
      _irBuffer = null;
      _irVisualRevision++;
      if (notify) notifyListeners();
      return;
    }
    final rawBlock = _blocks[blockIdx] as TextBlock;

    if (buf.dirty) {
      final sel = _selection;
      final baseHere = sel != null && sel.base.blockId == buf.blockId;
      final extentHere = sel != null && sel.extent.blockId == buf.blockId;
      final carets = <int>[
        if (baseHere) sel.base.offset,
        if (extentHere) sel.extent.offset,
      ];
      final folded = buf.fold(carets: carets);
      final foldedContent = folded.content;
      EditorSelection? foldedSel = sel;
      if (sel != null && (baseHere || extentHere)) {
        var k = 0;
        final nextBase = baseHere
            ? sel.base.copyWith(offset: folded.carets[k++])
            : sel.base;
        final nextExtent = extentHere
            ? sel.extent.copyWith(offset: folded.carets[k++])
            : sel.extent;
        foldedSel = EditorSelection(base: nextBase, extent: nextExtent);
      }

      if (foldedContent != rawBlock.content) {
        runAtomicEdit(() {
          final liveSel = _selection;
          final liveComp = _composing;
          final nextBlocks = [..._blocks];
          nextBlocks[blockIdx] = rawBlock.copyWith(content: foldedContent);
          _commit(
            nextBlocks,
            foldedSel,
            composing: deactivate ? TextRange.empty : liveComp,
            intent: const EditorStructureIntent('flushIrActiveBlock'),
            groupWithPrevious: true,
            recordHistory: true,
          );
          if (deactivate) {
            _irBuffer = null;
            _selection = foldedSel == null ? null : _clampSelection(foldedSel);
            _composing = TextRange.empty;
          } else {
            buf.baseContent = foldedContent;
            buf.dirty = false;
            _selection = liveSel == null ? null : _clampSelection(liveSel);
            _composing = _clampComposing(liveComp, _selection);
          }
          _irVisualRevision++;
          if (notify) notifyListeners();
        });
        return;
      }

      buf.dirty = false;
      buf.baseContent = rawBlock.content;
    }

    if (!deactivate) return;

    final sel = _selection;
    if (sel != null) {
      final baseHere = sel.base.blockId == buf.blockId;
      final extentHere = sel.extent.blockId == buf.blockId;
      if (baseHere || extentHere) {
        final carets = <int>[
          if (baseHere) sel.base.offset,
          if (extentHere) sel.extent.offset,
        ];
        final mapped = buf.mapSourceOffsetsToL1(carets);
        var k = 0;
        final nextBase = baseHere
            ? sel.base.copyWith(offset: mapped[k++])
            : sel.base;
        final nextExtent = extentHere
            ? sel.extent.copyWith(offset: mapped[k++])
            : sel.extent;
        _selection = EditorSelection(base: nextBase, extent: nextExtent);
      }
    }
    _irBuffer = null;
    _composing = _clampComposing(_composing, _selection);
    _irVisualRevision++;
    if (notify) notifyListeners();
  }

  /// 在 IR 活跃块源缓冲上执行一次非 composing 真实编辑：
  /// 源缓冲保持展开态原样，同时将折叠副本原子同步提交到 L1 权威块与文档绑定。
  void _commitIrSourceEdit({
    required IrActiveBlockBuffer buf,
    required int blockIndex,
    required TextBlock rawBlock,
    required EditableTextContent nextSource,
    required int nextSourceCaret,
    required String intentCommand,
    required bool groupWithPrevious,
    bool sealBeforeCommit = false,
    bool clearPendingOnCommit = true,
    bool rederiveFromFolded = false,
  }) {
    runAtomicEdit(() {
      final safeCaret = nextSourceCaret.clamp(0, nextSource.length);
      final folded = foldInlineMarksForExport(
        nextSource,
        carets: [safeCaret],
      );
      final foldedContent = folded.content;
      final foldedCaret = folded.carets.first;
      final newBlocks = [..._blocks];
      newBlocks[blockIndex] = rawBlock.copyWith(content: foldedContent);
      _commit(
        newBlocks,
        EditorSelection.collapsed(
          EditorPosition(blockId: rawBlock.id, offset: foldedCaret),
        ),
        sealBeforeCommit: sealBeforeCommit,
        intent: EditorStructureIntent(intentCommand),
        groupWithPrevious: groupWithPrevious,
        clearPendingOnCommit: clearPendingOnCommit,
      );
      if (rederiveFromFolded) {
        final derived = IrActiveBlockBuffer.derive(
          newBlocks[blockIndex] as TextBlock,
          foldedCarets: [foldedCaret],
          boundaryOutside: false,
        );
        _irBuffer = derived.buffer;
        final pos = EditorPosition(
          blockId: rawBlock.id,
          offset: derived.sourceCarets.first,
        );
        _selection = EditorSelection.collapsed(pos);
        _lastEditPos = pos;
      } else {
        buf.updateSource(
          nextSource,
          syncedBase: foldedContent,
          isDirty: false,
        );
        buf.frozenRevealOffset = safeCaret;
        final pos = EditorPosition(blockId: rawBlock.id, offset: safeCaret);
        _selection = _clampSelection(EditorSelection.collapsed(pos));
        _lastEditPos = _selection!.extent;
      }
      _irReconcilePending = false;
      _pendingIrReconcileFrom = null;
      _irVisualRevision++;
      notifyListeners();
    });
  }

  EditorSelection? _selection;
  EditorSelection? get selection => _selection;

  /// Used by caret scrolling. The block snapshot also detects edits that keep
  /// the same offset, unlike selection alone.
  EditorCaretRevealKey get caretRevealKey => (
    _selection,
    _selection == null
        ? null
        : () {
            final raw = textBlockById(_selection!.extent.blockId);
            return raw == null ? null : displayBlockFor(raw);
          }(),
  );

  /// 当前块内的 composing 区间(编辑文本坐标),empty = 无。
  TextRange _composing = TextRange.empty;
  TextRange get composing => _composing;

  /// 编辑器工作模式(见 [EditorMode];宿主偏好,默认所见即所得)。
  ///
  /// 切换即时生效:切入 IR 时只读派生当前块活跃源缓冲（零写库）；离开 IR 时
  /// 先落盘活跃缓冲并收口全文档与历史栈中的字面语法。
  EditorMode _mode = EditorMode.wysiwyg;
  EditorMode get mode => _mode;
  set mode(EditorMode value) {
    if (_mode == value) return;
    final leavingIr = _mode == EditorMode.ir;
    if (leavingIr) {
      _flushIrActiveBlockInternal(deactivate: true, notify: false);
    }
    _mode = value;
    _clearInputRuleUndo();
    if (leavingIr) {
      _foldAllLiterals();
      _foldHistoryStacks();
    } else if (_mode == EditorMode.ir) {
      _activateIrBufferForCurrentCollapsedSelection(notify: false);
    }
    _irVisualRevision++;
    notifyListeners();
  }

  /// 全文档字面收口(守卫关,含光标驻留与非折叠选区):离开 ir 模式时调用。
  /// 语义保持变换,不进 undo。
  void _foldAllLiterals() {
    if (hasComposing) return;
    for (var i = 0; i < _blocks.length; i++) {
      final block = _blocks[i];
      if (block is! TextBlock) continue;
      if (!hasInlineDelimiterChar(block.content.text)) continue;
      final sel = _selection;
      final baseHere = sel != null && sel.base.blockId == block.id;
      final extentHere = sel != null && sel.extent.blockId == block.id;
      final carets = <int>[
        if (baseHere) sel.base.offset,
        if (extentHere) sel.extent.offset,
      ];
      final spun = foldInlineMarksForExport(block.content, carets: carets);
      if (identical(spun.content, block.content)) continue;
      final newBlocks = [..._blocks];
      newBlocks[i] = block.copyWith(content: spun.content);
      EditorSelection? nextSel = sel;
      if (sel != null && (baseHere || extentHere)) {
        var idx = 0;
        final nextBase = baseHere
            ? sel.base.copyWith(offset: spun.carets[idx++])
            : sel.base;
        final nextExtent = extentHere
            ? sel.extent.copyWith(offset: spun.carets[idx++])
            : sel.extent;
        nextSel = EditorSelection(base: nextBase, extent: nextExtent);
      }
      _commit(
        newBlocks,
        nextSel,
        intent: const EditorStructureIntent('_foldAllLiterals'),
        groupWithPrevious: false,
        recordHistory: false,
      );
    }
  }

  /// 将单条历史快照中的物化态字面全量折叠，并同步重映射快照选区坐标。
  _HistoryEntry _foldHistoryEntry(_HistoryEntry entry) {
    var changed = false;
    var base = entry.selection?.base;
    var extent = entry.selection?.extent;
    final outBlocks = <EditorBlock>[];
    for (final block in entry.blocks) {
      if (block is! TextBlock || !hasInlineDelimiterChar(block.content.text)) {
        outBlocks.add(block);
        continue;
      }
      final baseHere = base != null && base.blockId == block.id;
      final extentHere = extent != null && extent.blockId == block.id;
      final carets = <int>[
        if (baseHere) base.offset,
        if (extentHere) extent.offset,
      ];
      final res = foldInlineMarksForExport(block.content, carets: carets);
      if (identical(res.content, block.content)) {
        outBlocks.add(block);
        continue;
      }
      changed = true;
      outBlocks.add(block.copyWith(content: res.content));
      var idx = 0;
      if (baseHere) base = base.copyWith(offset: res.carets[idx++]);
      if (extentHere) extent = extent.copyWith(offset: res.carets[idx++]);
    }
    if (!changed) return entry;
    final sel = entry.selection;
    final nextSel = sel == null
        ? null
        : (base == sel.base && extent == sel.extent)
            ? sel
            : EditorSelection(base: base!, extent: extent!);
    return _HistoryEntry(
      blocks: List<EditorBlock>.unmodifiable(outBlocks),
      selection: nextSel,
      documentBindingState: entry.documentBindingState,
    );
  }

  /// 离开 IR 模式时同步收口撤销/重做历史栈，防止切到 WYSIWYG 后撤销恢复出未折叠字面。
  void _foldHistoryStacks() {
    for (var i = 0; i < _undoStack.length; i++) {
      _undoStack[i] = _foldHistoryEntry(_undoStack[i]);
    }
    for (var i = 0; i < _redoStack.length; i++) {
      _redoStack[i] = _foldHistoryEntry(_redoStack[i]);
    }
  }

  bool get hasComposing => _composing.isValid && !_composing.isCollapsed;

  // -----------------------------------------------------------------
  // pending marks(折叠光标 toggle 样式 → 下次输入生效)
  // -----------------------------------------------------------------

  Set<MarkKind>? _pendingMarks;
  EditorPosition? _pendingAnchor;
  bool _pendingConsumedInComposing = false;
  bool _pendingClearAttrMarks = false;

  /// 当前 pending 样式集(工具栏高亮用;null = 无 pending)。
  Set<MarkKind>? get pendingMarks => _pendingMarks;

  void _clearPending() {
    _pendingMarks = null;
    _pendingAnchor = null;
    _pendingConsumedInComposing = false;
    _pendingClearAttrMarks = false;
  }

  /// 输入规则触发后的瞬态单槽回滚记录；任意后续选区变更或编辑操作立即清零。
  _InputRuleUndoEntry? _lastInputRuleUndo;

  void _clearInputRuleUndo() {
    _lastInputRuleUndo = null;
  }

  void _recordInputRuleUndo({
    required _HistoryEntry before,
    required int revisionBefore,
  }) {
    final sel = _selection;
    if (_docRevision == revisionBefore || sel == null || !sel.isCollapsed) {
      _lastInputRuleUndo = null;
      return;
    }
    _lastInputRuleUndo = _InputRuleUndoEntry(
      before: before,
      appliedSelection: sel.extent,
      appliedRevision: _docRevision,
    );
  }

  /// 命中输入规则瞬态回滚槽时，单步还原为规则触发前的字面文本、选区与绑定快照。
  bool _tryUndoInputRule() {
    final entry = _lastInputRuleUndo;
    if (entry == null) return false;
    final sel = _selection;
    if (sel == null ||
        !sel.isCollapsed ||
        sel.extent != entry.appliedSelection ||
        _docRevision != entry.appliedRevision) {
      _lastInputRuleUndo = null;
      return false;
    }
    _lastInputRuleUndo = null;
    sealHistory();
    _clearPending();
    // 将规则应用后的状态压入撤销栈，使本次退格还原本身也可被 undo 撤销。
    _recordHistory(groupWithPrevious: false);
    final before = entry.before;
    _blocks = before.blocks;
    _documentBindingState = before.documentBindingState;
    _docRevision++;
    _irBuffer = null;
    _selection =
        before.selection == null ? null : _clampSelection(before.selection!);
    _composing = TextRange.empty;
    _lastEditPos = null;
    _irReconcilePending = false;
    _pendingIrReconcileFrom = null;
    if (_mode == EditorMode.ir) {
      _activateIrBufferForCurrentCollapsedSelection(notify: false);
    }
    _irVisualRevision++;
    sealHistory();
    notifyListeners();
    return true;
  }

  int _idCounter = 0;
  String _nextId() => 'e_${_idCounter++}';

  /// 待自动进入编辑态的岛块 id(插入代码块/公式后把光标送进去 ——
  /// 否则用户打完 ``` 回车,光标停在岛外面,还得再点一下)。
  /// 由岛组件消费一次即清空。
  String? _pendingIslandEdit;

  /// 请求 [blockId] 岛插入后自动进入编辑态。
  void requestIslandEdit(String blockId) {
    _pendingIslandEdit = blockId;
    notifyListeners();
  }

  /// 岛组件取用编辑请求(取到即清,不重复触发)。
  bool consumeIslandEditRequest(String blockId) {
    if (_pendingIslandEdit != blockId) return false;
    _pendingIslandEdit = null;
    return true;
  }

  // -----------------------------------------------------------------
  // 查询
  // -----------------------------------------------------------------

  int indexOfBlock(String blockId) =>
      _blocks.indexWhere((b) => b.id == blockId);

  EditorBlock? blockById(String blockId) {
    final i = indexOfBlock(blockId);
    return i < 0 ? null : _blocks[i];
  }

  /// 取文本块(岛/不存在返回 null)。IME/文本事务的守门人。
  TextBlock? textBlockById(String blockId) {
    final b = blockById(blockId);
    return b is TextBlock ? b : null;
  }

  /// 归一化选区:返回 (前位置, 后位置)(按文档序)。
  (EditorPosition, EditorPosition)? normalizedSelection() {
    final sel = _selection;
    if (sel == null) return null;
    final bi = indexOfBlock(sel.base.blockId);
    final ei = indexOfBlock(sel.extent.blockId);
    if (bi < 0 || ei < 0) return null;
    if (bi < ei || (bi == ei && sel.base.offset <= sel.extent.offset)) {
      return (sel.base, sel.extent);
    }
    return (sel.extent, sel.base);
  }

  /// 光标处的有效样式集(工具栏高亮):pending 仅在折叠选区命中锚点时生效,否则取内容。
  Set<MarkKind> effectiveMarksAtCaret() {
    final sel = _selection;
    if (sel == null || !sel.isCollapsed) return const {};
    final pending = _pendingMarks;
    if (pending != null && _pendingAnchor == sel.extent) return pending;
    final block = textBlockById(sel.extent.blockId);
    if (block == null) return const {};
    final buf = _irBuffer;
    if (_mode == EditorMode.ir && buf != null && buf.blockId == block.id) {
      return buf.marksAtSourceOffset(sel.extent.offset);
    }
    return block.content.marksAt(sel.extent.offset.clamp(0, block.content.length));
  }

  // -----------------------------------------------------------------
  // 历史
  // -----------------------------------------------------------------

  final List<_HistoryEntry> _undoStack = [];
  final List<_HistoryEntry> _redoStack = [];

  /// 栈顶是否"未封口"(后续同类编辑并入该步)。
  bool _openGroup = false;

  /// 空闲自动封口:连续打字每次续期,停顿 [_sealIdleDelay] 后当前组
  /// 自动 seal —— undo 粒度 = 一阵输入(对齐主流编辑器)。
  Timer? _sealIdleTimer;
  static const Duration _sealIdleDelay = Duration(milliseconds: 800);

  static const int _maxHistory = 200;

  void _recordHistory({required bool groupWithPrevious}) {
    if (groupWithPrevious) {
      _updateSealTimer(true);
    }
    if (_atomicEditActive) {
      if (_atomicHistoryRecorded) return;
      _atomicHistoryRecorded = true;
    }
    if (groupWithPrevious && _openGroup && _undoStack.isNotEmpty) {
      return;
    }
    _undoStack.add(_currentHistoryEntry);
    if (_undoStack.length > _maxHistory) _undoStack.removeAt(0);
    _redoStack.clear();
    _openGroup = groupWithPrevious;
  }

  /// 封口当前历史组(composition 结束/结构操作/空闲/点击时调用)。
  void sealHistory() {
    _updateSealTimer(false);
    _openGroup = false;
  }

  @override
  void dispose() {
    _sealIdleTimer?.cancel();
    super.dispose();
  }

  bool get canUndo => _undoStack.isNotEmpty;
  bool get canRedo => _redoStack.isNotEmpty;

  void undo() {
    if (_irBuffer != null && _irBuffer!.dirty) {
      _flushIrActiveBlockInternal(deactivate: true, notify: false);
    }
    if (_undoStack.isEmpty) return;
    sealHistory();
    _clearPending();
    _clearInputRuleUndo();
    _redoStack.add(_currentHistoryEntry);
    final entry = _undoStack.removeLast();
    _irBuffer = null;
    _blocks = entry.blocks;
    _documentBindingState = entry.documentBindingState;
    _docRevision++;
    // 历史里的选区可能指向已不存在的块/越界偏移,必须 clamp。
    _selection =
        entry.selection == null ? null : _clampSelection(entry.selection!);
    _composing = TextRange.empty;
    _lastEditPos = null;
    _irReconcilePending = false;
    _pendingIrReconcileFrom = null;
    if (_mode == EditorMode.ir) {
      _activateIrBufferForCurrentCollapsedSelection(notify: false);
    }
    _irVisualRevision++;
    notifyListeners();
  }

  void redo() {
    if (_irBuffer != null && _irBuffer!.dirty) {
      _flushIrActiveBlockInternal(deactivate: true, notify: false);
    }
    if (_redoStack.isEmpty) return;
    sealHistory();
    _clearPending();
    _clearInputRuleUndo();
    _undoStack.add(_currentHistoryEntry);
    final entry = _redoStack.removeLast();
    _irBuffer = null;
    _blocks = entry.blocks;
    _documentBindingState = entry.documentBindingState;
    _docRevision++;
    _selection =
        entry.selection == null ? null : _clampSelection(entry.selection!);
    _composing = TextRange.empty;
    _lastEditPos = null;
    _irReconcilePending = false;
    _pendingIrReconcileFrom = null;
    if (_mode == EditorMode.ir) {
      _activateIrBufferForCurrentCollapsedSelection(notify: false);
    }
    _irVisualRevision++;
    notifyListeners();
  }

  // -----------------------------------------------------------------
  // 选区/composing 更新(不产历史)
  // -----------------------------------------------------------------

  void updateSelection(EditorSelection? selection, {bool deferIrReconcile = false}) {
    if (_mode == EditorMode.ir) {
      _updateSelectionInIr(selection, deferIrReconcile: deferIrReconcile);
      return;
    }
    if (_selection == selection) {
      // 选区没变也要让延迟收口挂起(tapDown 同位重点击):否则 tapUp
      // 的结算无事可做,光标所在 mark 永不物化 —— 显形符号点不进去、
      // 改不了(「符号不可修改」)。常规调用(非 defer)维持零开销早退。
      if (deferIrReconcile && selection != null && !_irReconcilePending) {
        _irReconcilePending = true;
        _pendingIrReconcileFrom = selection.extent.blockId;
      }
      return;
    }
    final prevBlockId = _selection?.extent.blockId;
    _selection = selection == null ? null : _clampSelection(selection);
    // 选区跳走 = composition/pending/连续编辑/输入规则回滚窗口 语境失效。
    _composing = TextRange.empty;
    _clearPending();
    _clearInputRuleUndo();
    _lastEditPos = null;
    if (deferIrReconcile) {
      if (!_irReconcilePending) {
        _irReconcilePending = true;
        _pendingIrReconcileFrom = prevBlockId;
      }
    } else {
      _irReconcilePending = false;
      _pendingIrReconcileFrom = null;
      _reconcileLiteralsAfterCaretMove(prevBlockId);
    }
    notifyListeners();
  }

  /// IR 混合路线 B' 非破坏性选区切换：
  /// 纯移动光标绝不调用 `_commit`、不改写 `blocks`、不自增 `docRevision`、
  /// 不产历史；仅维护单点活跃源缓冲 `_irBuffer` 与 `irVisualRevision`。
  void _updateSelectionInIr(
    EditorSelection? selection, {
    required bool deferIrReconcile,
  }) {
    if (_selection == selection) {
      // 若选区已折叠在某文本块但尚未激活缓冲（例如刚 flushIrActiveBlock 失焦后
      // 同位重新点击聚焦），仍需补建活跃源缓冲。
      if (selection != null &&
          selection.isCollapsed &&
          (_irBuffer == null || _irBuffer!.blockId != selection.extent.blockId) &&
          textBlockById(selection.extent.blockId) != null) {
        // 落入下方激活流程
      } else {
        if (deferIrReconcile && selection != null && !_irReconcilePending) {
          _irReconcilePending = true;
          _pendingIrReconcileFrom = selection.extent.blockId;
        }
        return;
      }
    }

    _composing = TextRange.empty;
    _clearPending();
    _clearInputRuleUndo();
    _lastEditPos = null;

    // 1. 失焦 / 清空选区：先落盘并退出活跃缓冲。
    if (selection == null) {
      if (_irBuffer != null) {
        _flushIrActiveBlockInternal(deactivate: true, notify: false);
      }
      _selection = null;
      _irReconcilePending = false;
      _pendingIrReconcileFrom = null;
      _irVisualRevision++;
      notifyListeners();
      return;
    }

    final curBuf = _irBuffer;
    // 2. 新选区停留在当前活跃块内（入参偏移已为当前活跃块源坐标）。
    if (curBuf != null &&
        selection.isSingleBlock &&
        selection.extent.blockId == curBuf.blockId) {
      final clamped = _clampSelection(selection);
      if (clamped.isCollapsed) {
        _selection = clamped;
        if (deferIrReconcile) {
          if (!_irReconcilePending) {
            _irReconcilePending = true;
            _pendingIrReconcileFrom = curBuf.blockId;
          }
          // 保持按下前的 frozenRevealOffset，等待松手定性与 100ms 冻结窗探测。
        } else {
          _irReconcilePending = false;
          _pendingIrReconcileFrom = null;
          curBuf.frozenRevealOffset = clamped.extent.offset;
        }
        _irVisualRevision++;
        notifyListeners();
        return;
      }

      // 同块非折叠选区（如展开态 Shift 扩选或拖选）：
      // 以当前已生效揭示偏移 `frozenRevealOffset` 判定：
      // - 若进入 range 前确处于展开态，保留活跃源缓冲与源坐标防止布局回跳；
      // - 若仍处于折叠态（含 defer 按下起拖或 100ms 点击冻结窗内快速双击），
      //   无损退回 L1 折叠态，避免双击吞入隐藏定界符或暴露远处定界符。
      final probeOffset = curBuf.frozenRevealOffset;
      final wasRevealing = curBuf.hasRevealedSyntaxAt(probeOffset);
      _irReconcilePending = false;
      _pendingIrReconcileFrom = null;
      if (wasRevealing) {
        curBuf.frozenRevealOffset = probeOffset;
        _selection = clamped;
        _irVisualRevision++;
        notifyListeners();
        return;
      }
      if (curBuf.dirty) {
        _flushIrActiveBlockInternal(deactivate: false, notify: false);
      }
      final mapped = curBuf.mapSourceOffsetsToL1([
        clamped.base.offset,
        clamped.extent.offset,
      ]);
      _irBuffer = null;
      _selection = _clampSelection(
        EditorSelection(
          base: clamped.base.copyWith(offset: mapped[0]),
          extent: clamped.extent.copyWith(offset: mapped[1]),
        ),
      );
      _irVisualRevision++;
      notifyListeners();
      return;
    }

    // 3. 新选区为折叠光标且落在非活跃文本块上：收口旧块并只读派生新活跃源缓冲。
    if (selection.isCollapsed &&
        textBlockById(selection.extent.blockId) != null) {
      if (curBuf != null) {
        _flushIrActiveBlockInternal(deactivate: true, notify: false);
      }
      final targetBlock = textBlockById(selection.extent.blockId)!;
      final derived = IrActiveBlockBuffer.derive(
        targetBlock,
        foldedCarets: [selection.extent.offset],
        boundaryOutside: true,
        freezeInitialReveal: deferIrReconcile,
      );
      _irBuffer = derived.buffer;
      _selection = _clampSelection(
        EditorSelection.collapsed(
          EditorPosition(
            blockId: targetBlock.id,
            offset: derived.sourceCarets.first,
          ),
        ),
      );
      if (deferIrReconcile) {
        _irReconcilePending = true;
        _pendingIrReconcileFrom = targetBlock.id;
      } else {
        _irReconcilePending = false;
        _pendingIrReconcileFrom = null;
      }
      _irVisualRevision++;
      notifyListeners();
      return;
    }

    // 4. 其余形态（跨块选区、非活跃块直接 range 选区、或折叠落入 IslandBlock）：
    //    先将指向旧活跃块的端点折算回 L1 坐标，落盘并退出旧活跃缓冲，绝不展开新块。
    var nextSel = selection;
    if (curBuf != null) {
      final baseInBuf = nextSel.base.blockId == curBuf.blockId;
      final extentInBuf = nextSel.extent.blockId == curBuf.blockId;
      if (baseInBuf || extentInBuf) {
        final mapped = curBuf.mapSourceOffsetsToL1([
          if (baseInBuf) nextSel.base.offset,
          if (extentInBuf) nextSel.extent.offset,
        ]);
        var k = 0;
        nextSel = EditorSelection(
          base: baseInBuf
              ? nextSel.base.copyWith(offset: mapped[k++])
              : nextSel.base,
          extent: extentInBuf
              ? nextSel.extent.copyWith(offset: mapped[k++])
              : nextSel.extent,
        );
      }
      if (curBuf.dirty) {
        _flushIrActiveBlockInternal(deactivate: false, notify: false);
      }
      _irBuffer = null;
    }
    _irReconcilePending = false;
    _pendingIrReconcileFrom = null;
    _selection = _clampSelection(nextSel);
    _irVisualRevision++;
    notifyListeners();
  }

  /// [updateSelection] 延迟收口挂起标志与„离开块"记录(defer 路径)。
  bool _irReconcilePending = false;
  String? _pendingIrReconcileFrom;

  /// 手势定性为单击后补跑 ir 收口(折叠离开的字面 + 物化光标落点簇)。
  /// 无挂起时 no-op —— 不能无条件重跑:折叠落点贴 mark 边界属正常驻留
  /// 态(反振荡规则有意不物化),盲目重跑会把它错误展开。
  void commitDeferredIrReconcile() {
    if (!_irReconcilePending) return;
    _irReconcilePending = false;
    final from = _pendingIrReconcileFrom;
    _pendingIrReconcileFrom = null;
    if (_mode == EditorMode.ir) {
      // 保留 frozenRevealOffset 供视图层紧接着探测 100ms 冻结窗；绝不改写 blocks。
      _irVisualRevision++;
      notifyListeners();
      return;
    }
    _reconcileLiteralsAfterCaretMove(from);
  }

  /// 手势定性为拖选/长按(不是单击)时放弃延迟收口 —— 选择期间形态
  /// 不变(不折叠不物化),Vditor 同款。
  void cancelDeferredIrReconcile() {
    _irReconcilePending = false;
    _pendingIrReconcileFrom = null;
  }

  /// ir「进入物化/离开折叠」的光标移动收口(单点,覆盖点击/方向键/
  /// 程序化跳转;编辑事务路径由各自的 _maybeSpin 覆盖):
  ///
  /// 1. **折叠**:光标离开的块与当前块跑 spin(caret 守卫开 —— 光标仍
  ///    驻留的字面对保持展开),完整字面对折回 mark;
  /// 2. **物化**:collapsed 光标落在可物化 mark 簇内 → 整簇展开为字面,
  ///    光标映射到字面坐标 —— 字面区内一切是纯文本编辑,每个字符位置
  ///    真实存在(「到不了最后一个字符」「删不了前面的符号」在此架构
  ///    下不存在)。
  ///
  /// 两步都**不进 undo**(recordHistory: false):语义保持变换,方向键
  /// 导航不产生历史步骤。range 选区期间两步都不做(选择中不动布局)。
  void _reconcileLiteralsAfterCaretMove(String? prevBlockId) {
    if (_mode != EditorMode.ir) return;
    if (hasComposing) return; // IME 预编辑中不折不物化
    final sel = _selection;
    if (sel != null && !sel.isCollapsed) return;

    // 1. 折叠(离开块 + 当前块;当前光标作守卫)
    var foldedInCaretBlock = false;
    final targets = <String>{
      ?prevBlockId,
      if (sel != null) sel.extent.blockId,
    };
    for (final id in targets) {
      final i = indexOfBlock(id);
      if (i < 0) continue;
      final block = _blocks[i];
      if (block is! TextBlock) continue;
      if (!hasInlineDelimiterChar(block.content.text)) continue; // 快退
      final inBlock = sel != null && sel.extent.blockId == id;
      final spun = spinInlineMarks(
        block.content,
        caret: inBlock ? sel.extent.offset : 0,
        guardAtCaret: inBlock,
        // 移动收口用闭区间守卫:光标贴字面区边界也算驻留(防「折叠→
        // 贴边→重物化」振荡;在字面区头/尾补定界符字符是正当编辑)。
        guardInclusive: true,
      );
      if (identical(spun.content, block.content)) continue;
      if (inBlock) foldedInCaretBlock = true;
      final newBlocks = [..._blocks];
      newBlocks[i] = block.copyWith(content: spun.content);
      _commit(
        newBlocks,
        inBlock
            ? EditorSelection.collapsed(
                EditorPosition(blockId: id, offset: spun.caret))
            : _selection,
      intent: const EditorStructureIntent('_reconcileLiteralsAfterCaretMove'),
        groupWithPrevious: false,
        recordHistory: false,
      );
    }

    // 2. 进入物化(折叠后按最新选区判定)。当前块刚发生过折叠时,光标
    // 只**贴在** mark 端点(闭区间边界)不重物化 ——「移出字面区」的
    // 折叠落点必贴刚折叠的 mark 边界,立即重物化会把光标弹回字面区,
    // 方向键永远出不去;严格内部(点击跳进另一个 mark)照常物化。
    final cur = _selection;
    if (cur == null || !cur.isCollapsed) return;
    if (foldedInCaretBlock) {
      final b = textBlockById(cur.extent.blockId);
      final off = cur.extent.offset;
      final strictlyInside = b != null &&
          b.content.marks.any((m) =>
              m.start < off &&
              off < m.end &&
              isRefoldableMark(b.content, m));
      if (!strictlyInside) return;
    }
    materializeClusterAt(cur.extent.blockId, cur.extent.offset);
  }

  /// 光标落点处的可物化 mark **连通簇**整体物化为字面(进入编辑态)。
  ///
  /// 簇 = 覆盖 [offset](闭区间)的可物化 mark 起步,按区间相交做传递
  /// 闭包 —— 嵌套/相接的格式一起展开(只展开命中的那一个会让字面与
  /// 相邻 mark 的定界符对不齐)。光标映射:物化插入点在光标前的推右移
  /// (与 spin 物化阶段同语义)。不可物化 mark(link 含原子/inlineCode
  /// 等)不展开,区间随插入平移。不进 undo。返回 true = 发生了物化。
  bool materializeClusterAt(String blockId, int offset) {
    if (_mode != EditorMode.ir) return false;
    if (hasComposing) return false;
    final i = indexOfBlock(blockId);
    if (i < 0) return false;
    final block = _blocks[i];
    if (block is! TextBlock) return false;
    final content = block.content;

    // 连通簇:从覆盖光标的可物化 mark 起步,区间相交传递闭包。
    final seeds = <MarkSpan>[
      for (final m in content.marks)
        if (m.start <= offset &&
            offset <= m.end &&
            isRefoldableMark(content, m))
          m,
    ];
    if (seeds.isEmpty) return false;
    final cluster = <MarkSpan>{...seeds};
    var grew = true;
    while (grew) {
      grew = false;
      for (final m in content.marks) {
        if (cluster.contains(m) || !isRefoldableMark(content, m)) continue;
        final touches = cluster.any((c) => m.start <= c.end && c.start <= m.end);
        if (touches) {
          cluster.add(m);
          grew = true;
        }
      }
    }

    final materialized = materializeMarksToLiteral(
      content,
      cluster,
      caret: offset,
    );
    // 整簇往返探针:单 mark 可折回(isRefoldableMark)不代表**组合字面**
    // 可折回 —— 交错嵌套(em[0,3)+strong[1,3) → `*a**bc***`)重扫描时
    // 贪婪顺序不同,折回会丢层。展开了折不回去 = 光标路过一次就毁格式,
    // 这种簇不物化(保持 mark 态,投影显形兜底)。
    final verify = spinInlineMarks(
      materialized.content,
      caret: 0,
      guardAtCaret: false,
    );
    if (verify.content.text != content.text ||
        !_sameMarkSet(verify.content.marks, content.marks)) {
      return false;
    }
    final newBlocks = [..._blocks];
    newBlocks[i] = block.copyWith(content: materialized.content);
    _commit(
      newBlocks,
      EditorSelection.collapsed(
        EditorPosition(blockId: blockId, offset: materialized.caret),
      ),
      intent: const EditorStructureIntent('materializeClusterAt'),
      groupWithPrevious: false,
      recordHistory: false,
    );
    return true;
  }

  /// mark 多重集合等价(整簇往返探针用:折回顺序允许与原表不同,
  /// 结构等价即可 —— 同区间嵌套对的列表序在往返中可能规范化)。
  static bool _sameMarkSet(List<MarkSpan> a, List<MarkSpan> b) {
    if (a.length != b.length) return false;
    final rest = [...b];
    for (final m in a) {
      if (rest.remove(m)) continue;
      // 旧调用方未声明来源的自定义标题链接，物化重折叠后会明确为
      // 显式链接；同名链接已在物化入口排除，这里只允许 null → false。
      final index = rest.indexWhere((old) =>
          m.kind == MarkKind.link && old.kind == m.kind &&
          m.isAutoLink == false && old.isAutoLink == null &&
          old.start == m.start && old.end == m.end && old.attr == m.attr);
      if (index < 0) return false;
      rest.removeAt(index);
    }
    return true;
  }

  void updateComposing(TextRange range) {
    final wasComposing = hasComposing;
    final clamped = _clampComposing(range, _selection);
    if (_composing == clamped) return;
    _composing = clamped;
    if (hasComposing) {
      _clearInputRuleUndo();
    } else if (wasComposing && _mode == EditorMode.ir) {
      final buf = _irBuffer;
      if (buf != null && buf.dirty) {
        _flushIrActiveBlockInternal(deactivate: false, notify: false);
      }
      final sel = _selection;
      if (buf != null &&
          sel != null &&
          sel.isCollapsed &&
          sel.extent.blockId == buf.blockId) {
        buf.frozenRevealOffset = sel.extent.offset;
      }
      _irVisualRevision++;
    }
    notifyListeners();
  }

  /// 将 IME composing 区间钳制到当前光标所在文本块的有效长度 `[0, len]`。
  TextRange _clampComposing(TextRange range, EditorSelection? sel) {
    if (!range.isValid || range.isCollapsed) return TextRange.empty;
    if (sel == null) return TextRange.empty;
    final block = textBlockById(sel.extent.blockId);
    if (block == null) return TextRange.empty;
    final maxLen = displayBlockFor(block).content.length;
    final start = range.start.clamp(0, maxLen);
    final end = range.end.clamp(start, maxLen);
    if (start == end) return TextRange.empty;
    return TextRange(start: start, end: end);
  }

  EditorSelection _clampSelection(EditorSelection sel) {
    EditorPosition clampPos(EditorPosition p) {
      final block = blockById(p.blockId);
      if (block == null) {
        // 幽灵块 → 落到最后一个 TextBlock 尾(不变量保证存在)
        final lastText = _blocks.lastWhere((b) => b is TextBlock) as TextBlock;
        final display = displayBlockFor(lastText);
        return EditorPosition(
          blockId: lastText.id,
          offset: display.content.length,
        );
      }
      final offset = block is TextBlock
          ? snapToValidUtf16Offset(displayBlockFor(block).content.text, p.offset)
          : p.offset.clamp(0, block.selectionLength);
      return EditorPosition(
        blockId: p.blockId,
        offset: offset,
      );
    }

    return EditorSelection(
      base: clampPos(sel.base),
      extent: clampPos(sel.extent),
    );
  }

  /// 全岛文档兜底:确保 [blocks] 至少含一个 TextBlock(尾部补空段)。
  List<EditorBlock> _ensureTextBlock(List<EditorBlock> blocks) {
    if (blocks.any((b) => b is TextBlock)) return blocks;
    return [
      ...blocks,
      TextBlock(id: _nextId(), content: EditableTextContent.empty),
    ];
  }

  /// 在删除块区间后（原落点在 [anchorIndex]），从新块表 [blocks] 中计算最近的可编辑落点：
  /// 优先向后首个 [TextBlock]（落段首 0），否则向前最近 [TextBlock]（落段尾）。
  EditorSelection _selectionAfterBlockRemoval(
    List<EditorBlock> blocks,
    int anchorIndex,
  ) {
    final safe = _ensureTextBlock(blocks);
    final start = anchorIndex.clamp(0, safe.length);
    for (var k = start; k < safe.length; k++) {
      final b = safe[k];
      if (b is TextBlock) {
        return EditorSelection.collapsed(
          EditorPosition(blockId: b.id, offset: 0),
        );
      }
    }
    for (var k = start - 1; k >= 0; k--) {
      final b = safe[k];
      if (b is TextBlock) {
        return EditorSelection.collapsed(
          EditorPosition(blockId: b.id, offset: b.content.length),
        );
      }
    }
    final fallback = safe.firstWhere((b) => b is TextBlock) as TextBlock;
    return EditorSelection.collapsed(
      EditorPosition(blockId: fallback.id, offset: 0),
    );
  }

  /// 按基类 [EditorBlock.containers] 统一扫描全文档（含 [IslandBlock]）：
  /// 若同一个 `groupId` 被中间不含该帧的块拆成两段不连续 run，自动为后续 run
  /// 分配新 `groupId`，同时绝不因容器内嵌 [IslandBlock] 而误拆同一容器。
  static List<EditorBlock> _reIdDisjointContainerRuns(
    List<EditorBlock> blocks,
  ) {
    if (blocks.length < 2) return blocks;
    final activeIds = <String>{};
    final closedIds = <String>{};
    final activeRemap = <String, String>{};
    List<EditorBlock>? out;

    for (var i = 0; i < blocks.length; i++) {
      final block = blocks[i];
      final frames = block.containers;
      final currentIds = <String>{for (final f in frames) f.groupId};

      // 上一块仍在活跃、本块不再包含的 groupId → 结束该 run，后续再现须重发 id。
      for (final oldId in activeIds.toList()) {
        if (!currentIds.contains(oldId)) {
          activeIds.remove(oldId);
          activeRemap.remove(oldId);
          closedIds.add(oldId);
        }
      }

      List<ContainerFrame>? replacedFrames;
      for (var j = 0; j < frames.length; j++) {
        final frame = frames[j];
        final origId = frame.groupId;
        String? remappedId = activeRemap[origId];
        if (remappedId == null && closedIds.contains(origId)) {
          remappedId = nextFrameGroupId();
          activeRemap[origId] = remappedId;
        }
        if (remappedId != null) {
          replacedFrames ??= [...frames];
          replacedFrames[j] = frame.withGroupId(remappedId);
        }
        activeIds.add(origId);
      }

      if (replacedFrames != null) {
        out ??= [...blocks];
        out[i] = switch (block) {
          final TextBlock tb => tb.copyWith(containers: replacedFrames),
          final IslandBlock ib => ib.copyWith(containers: replacedFrames),
        };
      }
    }
    return out ?? blocks;
  }

  // -----------------------------------------------------------------
  // 事务提交
  // -----------------------------------------------------------------

  /// 唯一的文档快照替换出口(imeReplace 也走这里,无旁路):
  /// [composing] 透传给状态(IME 预编辑标记;非 IME 事务默认清空)。
  ///
  /// 默认每次提交成功后统一清理 `_pendingMarks`（在 [documentBinding] 校验
  /// 通过之后执行，绑定拒绝时保留原 pending）；仅 IME composing 进行中传入
  /// `clearPendingOnCommit: false` 延续本次 pending 意图。
  void _commit(
    List<EditorBlock> newBlocks,
    EditorSelection? newSelection, {
    required bool groupWithPrevious,
    TextRange composing = TextRange.empty,
    bool recordHistory = true,
    bool sealBeforeCommit = false,
    bool clearPendingOnCommit = true,
    EditorStructureIntent? intent,
  }) {
    // 先在副本上准备语义快照，拒绝必须早于历史、正文和通知。
    final preparedBlocks = List<EditorBlock>.unmodifiable(
      _reIdDisjointContainerRuns(_ensureTextBlock(newBlocks)),
    );
    final binding = documentBinding;
    final rawRange = normalizedSelection();
    final foldedRange = rawRange == null
        ? null
        : toFoldedSelection(
            EditorSelection(base: rawRange.$1, extent: rawRange.$2),
          );
    intent = intent?.withRange(
      foldedRange?.base.blockId,
      foldedRange?.base.offset,
      foldedRange?.extent.blockId,
      foldedRange?.extent.offset,
    );
    final normalized = exportBlocks(fragment: preparedBlocks);
    final preparedState = binding is EditorDocumentIntentBinding && intent != null
        ? (binding as EditorDocumentIntentBinding).prepareWithIntent(_documentBindingState, normalized, intent)
        : binding?.prepare(_documentBindingState, normalized);
    // 单次提交仍独立校验；复合命令由 runAtomicEdit 提供回滚边界。
    // 无绑定路径仍由调用方在原位置执行；绑定拒绝不能打断连续输入。
    if (documentBinding != null && sealBeforeCommit) {
      sealHistory();
    }
    if (clearPendingOnCommit) _clearPending();
    _clearInputRuleUndo();
    // recordHistory=false:语义保持变换(光标进入/离开触发的物化/折叠,
    // 文档的**含义**没变只是表示形态变了)不进 undo —— 否则方向键导航
    // 就会污染历史,undo 出一串「格式符时隐时现」的假步骤。
    if (recordHistory) {
      _recordHistory(groupWithPrevious: groupWithPrevious);
    }
    _blocks = preparedBlocks;
    _documentBindingState = preparedState;
    _docRevision++;
    _selection = newSelection == null ? null : _clampSelection(newSelection);
    _composing = _clampComposing(composing, _selection);
    // 连续编辑追踪(ir 末端延伸豁免):编辑事务(recordHistory)后光标
    // 位 = 编辑流末端;语义保持变换(物化/折叠,false)坐标已平移,清。
    _lastEditPos = recordHistory && (_selection?.isCollapsed ?? false)
        ? _selection!.extent
        : null;
    notifyListeners();
  }

  // -----------------------------------------------------------------
  // 文本事务
  // -----------------------------------------------------------------

  /// ir:插入点贴着**可物化 mark 的末端**时压制 inclusive 末端延伸。
  ///
  /// 但**连续编辑豁免**([_lastEditPos] 命中):光标停在这里是因为刚打完
  /// 字(工具栏 pending 的第一个字符生成 mark 后,后续字符必须继续延伸,
  /// 否则「点粗体只能打一个字」),编辑流没断就还在格式内;光标**移动**
  /// 到边界(updateSelection 清 _lastEditPos)则是折叠 mark 的驻留态 ——
  /// 视觉光标在 `[/spoiler]` 投影之后,打字必须落格式外(Vditor 语义)。
  /// 不可物化 mark(inlineCode / 含原子 link 等)恒延伸 —— 没有物化
  /// 入口,末端 inclusive 打字是唯一的「在格式尾继续写」路径。
  bool _isContinuousEditAt(String blockId, int offset) {
    final le = _lastEditPos;
    return le != null && le.blockId == blockId && le.offset == offset;
  }

  /// 是否压制在 [offset] 处末端延伸：
  /// - 仅 IR 模式下对非 `inlineCode` 的可物化 mark 压制含定界符或非连续编辑延伸；
  /// - WYSIWYG 模式与 `inlineCode` 永不因定界符字符阻断延伸（如 `my_var`/`arr[0]`/`List<T>`）。
  bool _suppressEndExtension(
    EditableTextContent c,
    String blockId,
    int offset,
    String inserted,
  ) {
    if (_mode != EditorMode.ir) return false;
    if (hasInlineDelimiterChar(inserted)) {
      final hasRefoldableAtEnd = c.marks.any((m) =>
          m.end == offset &&
          m.kind != MarkKind.inlineCode &&
          EditableTextContent.isInclusiveMark(m) &&
          isRefoldableMark(c, m));
      if (hasRefoldableAtEnd) return true;
    }
    return _irSuppressEndExtension(c, blockId, offset);
  }

  bool _irSuppressEndExtension(
      EditableTextContent c, String blockId, int offset) {
    if (_mode != EditorMode.ir) return false;
    if (_isContinuousEditAt(blockId, offset)) {
      return false; // 连续编辑:仍在格式内
    }
    return c.marks.any((m) =>
        m.end == offset &&
        m.kind != MarkKind.inlineCode &&
        EditableTextContent.isInclusiveMark(m) &&
        isRefoldableMark(c, m));
  }

  /// 当前选区是否为单个行内图片原子的整选（直接打字落图旁而不覆写删图）。
  bool _isSingleImageAtomSelection(EditorSelection? sel) {
    if (sel == null || sel.isCollapsed || !sel.isSingleBlock) return false;
    final norm = normalizedSelection();
    if (norm == null) return false;
    final (from, to) = norm;
    if (to.offset != from.offset + 1) return false;
    final block = textBlockById(from.blockId);
    if (block == null) return false;
    return displayBlockFor(block).content.atoms[from.offset] is ImageRun;
  }

  /// 最近一次文本编辑事务后的光标位(连续编辑豁免判据)。任何**光标
  /// 移动**(updateSelection)清空 —— 编辑流中断。
  EditorPosition? _lastEditPos;

  /// 连续编辑位(视图层光标渲染归属用):光标恰在 mark.end 且此值命中
  /// = 刚在格式内打完字,caret 应画在闭定界符投影**之前**(格式内);
  /// 否则按延迟归属画在定界符之后(格式外)。
  EditorPosition? get lastEditPos => _lastEditPos;

  /// 折叠光标处插入文本(打字主路径;选区非折叠时原子替换并延续样式)。
  void insertText(String inserted) {
    if (!_atomicEditActive) {
      return runAtomicEdit(() => insertText(inserted));
    }
    final sanitized = EditableTextContent.sanitizeText(inserted);
    if (sanitized.isEmpty) return;
    final norm = normalizedSelection();
    if (norm == null) return;
    // Direct typing/paste and IME replacement share one transaction, including
    // object endpoints. Deleting first would require two undos to restore them.
    if (replaceCrossBlockSelection(sanitized, caretOffset: sanitized.length)) {
      return;
    }
    // 选中单张行内图片直接打字：改为将光标移至图片旁插文，仅 Backspace/Delete 删图。
    if (_isSingleImageAtomSelection(_selection)) {
      final afterImage = norm.$2;
      _selection = EditorSelection.collapsed(afterImage);
    }
    final currentSel = _selection!;
    final currentNorm = normalizedSelection()!;
    final (from, to) = currentNorm;
    final i = indexOfBlock(from.blockId);
    if (i < 0) return;
    final block = _blocks[i];
    if (block is! TextBlock) {
      // 整选单个 IslandBlock 时先删岛再插文，不静默丢弃用户输入
      if (!currentSel.isCollapsed) {
        deleteSelection();
        final nextPos = _selection?.extent;
        if (nextPos != null && textBlockById(nextPos.blockId) != null) {
          insertText(sanitized);
        }
      }
      return;
    }
    final hasNewline = sanitized.contains('\n');
    final isCollapsed = currentSel.isCollapsed;
    final pos = from;
    final pendingHit = isCollapsed &&
        !hasNewline &&
        _pendingMarks != null &&
        _pendingAnchor == pos;
    final continuousEdit = _isContinuousEditAt(pos.blockId, pos.offset);

    // IR 活跃块路径：直接在活跃块源坐标下自由编辑，同步将折叠结果原子提交回 L1。
    final irBuf = _irBuffer;
    if (_mode == EditorMode.ir && irBuf != null && irBuf.blockId == block.id) {
      final source = irBuf.sourceContent;
      var nextSource = isCollapsed
          ? source.insert(
              pos.offset,
              sanitized,
              extendMarksAtEnd: !hasNewline &&
                  !_suppressEndExtension(
                    source,
                    pos.blockId,
                    pos.offset,
                    sanitized,
                  ) &&
                  (_pendingMarks == null || _pendingAnchor != pos),
              extendAttrMarksAtEnd: continuousEdit,
            )
          : source.replace(
              from.offset,
              to.offset,
              sanitized,
              extendMarksAtEnd: !hasNewline &&
                  !_suppressEndExtension(
                    source,
                    pos.blockId,
                    pos.offset,
                    sanitized,
                  ),
              extendAttrMarksAtEnd: continuousEdit,
            );
      if (pendingHit) {
        nextSource = nextSource.applyExactMarks(
          pos.offset,
          pos.offset + sanitized.length,
          _pendingMarks!,
        );
        if (_pendingClearAttrMarks) {
          nextSource = _stripNonLinkAttrMarks(
            nextSource,
            pos.offset,
            pos.offset + sanitized.length,
          );
        }
      }
      _commitIrSourceEdit(
        buf: irBuf,
        blockIndex: i,
        rawBlock: block,
        nextSource: nextSource,
        nextSourceCaret: pos.offset + sanitized.length,
        intentCommand: 'insertText',
        sealBeforeCommit: !isCollapsed,
        groupWithPrevious: isCollapsed,
        rederiveFromFolded: pendingHit,
      );
      return;
    }

    var content = isCollapsed
        ? block.content.insert(
            pos.offset,
            sanitized,
            extendMarksAtEnd: !hasNewline &&
                !_suppressEndExtension(
                    block.content, pos.blockId, pos.offset, sanitized) &&
                (_pendingMarks == null || _pendingAnchor != pos),
            extendAttrMarksAtEnd: continuousEdit,
          )
        : block.content.replace(
            from.offset,
            to.offset,
            sanitized,
            extendMarksAtEnd: !hasNewline &&
                !_suppressEndExtension(
                    block.content, pos.blockId, pos.offset, sanitized),
            extendAttrMarksAtEnd: continuousEdit,
          );
    if (pendingHit) {
      content = content.applyExactMarks(
        pos.offset,
        pos.offset + sanitized.length,
        _pendingMarks!,
      );
      if (_pendingClearAttrMarks) {
        content = _stripNonLinkAttrMarks(
          content,
          pos.offset,
          pos.offset + sanitized.length,
        );
      }
    }
    var caret = pos.offset + sanitized.length;
    final spun = _maybeSpin(content, caret);
    content = spun.content;
    caret = spun.caret;
    final newBlocks = [..._blocks];
    newBlocks[i] = block.copyWith(content: content);
    _commit(
      newBlocks,
      EditorSelection.collapsed(pos.copyWith(offset: caret)),
      sealBeforeCommit: !isCollapsed,
      intent: const EditorStructureIntent('insertText'),
      groupWithPrevious: isCollapsed,
    );
  }

  /// 折叠光标处插入原子(emoji picker / mention 补全 / 测试)。
  void insertAtom(InlineNode atom) {
    if (!_atomicEditActive) {
      return runAtomicEdit(() => insertAtom(atom));
    }
    if (normalizedSelection() == null) return;
    _flushIrActiveBlockInternal(deactivate: true, notify: false);
    if (!(_selection?.isCollapsed ?? true)) {
      deleteSelection();
    }
    final pos = _selection!.extent;
    final i = indexOfBlock(pos.blockId);
    if (i < 0) return;
    final block = _blocks[i];
    if (block is! TextBlock) return;
    if (documentBinding == null) sealHistory();
    final newBlocks = [..._blocks];
    newBlocks[i] = block.copyWith(
      content: block.content.insertAtom(pos.offset, atom),
    );
    _commit(
      newBlocks,
      EditorSelection.collapsed(pos.copyWith(offset: pos.offset + 1)),
      sealBeforeCommit: true,
      intent: const EditorStructureIntent('insertAtom'),
      groupWithPrevious: false,
    );
    if (_mode == EditorMode.ir) {
      _activateIrBufferForCurrentCollapsedSelection(notify: false);
    }
    sealHistory();
  }

  /// 替换 [blockId] 块 [offset] 处的原子(date chip 编辑确认 / 图片
  /// 缩放/改 alt)。该位置不是原子时无操作。undo 一步。
  ///
  /// [reselect]:true 时 commit 后保持原子整选 [offset, offset+1] ——
  /// 图片工具条动作后浮层不消失、disabled 态原位刷新(官方 scale 后
  /// setSelection(NodeSelection) 同语义);false(默认)光标折叠到
  /// 原子后(date chip 现行为)。
  void replaceAtomAt(
    String blockId,
    int offset,
    InlineNode newAtom, {
    bool reselect = false,
  }) {
    var targetOffset = offset;
    final buf = _irBuffer;
    if (_mode == EditorMode.ir && buf != null && buf.blockId == blockId) {
      targetOffset = buf.mapSourceOffsetToFolded(offset);
      _flushIrActiveBlockInternal(deactivate: true, notify: false);
    }
    final i = indexOfBlock(blockId);
    if (i < 0) return;
    final block = _blocks[i];
    if (block is! TextBlock) return;
    if (!block.content.isAtomAt(targetOffset)) return;
    if (documentBinding == null) sealHistory();
    final newBlocks = [..._blocks];
    newBlocks[i] = block.copyWith(
      content: block.content.replaceAtom(targetOffset, newAtom),
    );
    _commit(
      newBlocks,
      reselect
          ? EditorSelection(
              base: EditorPosition(blockId: blockId, offset: targetOffset),
              extent: EditorPosition(blockId: blockId, offset: targetOffset + 1),
            )
          : EditorSelection.collapsed(
              EditorPosition(blockId: blockId, offset: targetOffset + 1),
            ),
      sealBeforeCommit: true,
      intent: const EditorStructureIntent('replaceAtomAt'),
      groupWithPrevious: false,
    );
    if (_mode == EditorMode.ir && !reselect) {
      _activateIrBufferForCurrentCollapsedSelection(notify: false);
    }
    sealHistory();
  }

  /// 编辑链接原子，保留导入来源；普通 mark 链接仍走原有 IR 路径。
  bool editLinkAtomAt(String blockId, int offset, {
    required String text,
    required String href,
  }) {
    final rawBlock = textBlockById(blockId);
    final atom = rawBlock == null
        ? null
        : displayBlockFor(rawBlock).content.atoms[offset];
    if (atom is! LinkRun) return false;
    final oldText = EditableTextContent.fromInlines(atom.children).text;
    replaceAtomAt(blockId, offset, LinkRun(
      href: href,
      children: text == oldText ? atom.children : [TextRun(text)],
      isAttachment: atom.isAttachment,
      filename: text == oldText ? atom.filename : text,
      origHref: atom.origHref == null ? null : href,
      hashtagRef: atom.hashtagRef,
      hashtagIcon: atom.hashtagIcon,
      isOneboxLink: atom.isOneboxLink,
      editorLinkSource: atom.editorLinkSource,
      editorLinkTitle: atom.editorLinkTitle,
      editorAngleLink: atom.editorAngleLink && text == href,
    ), reselect: true);
    return true;
  }

  /// 用 [replacement] 替换 blocks[start..end](**含端点**),单 _commit =
  /// 单 undo 步。图片「加入网格」等跨块结构命令的事务底座 —— 两个块的
  /// 改写若分两次 commit 会产生两个 undo 步且中间态是「图凭空消失」。
  void replaceBlockRange(
    int start,
    int end,
    List<EditorBlock> replacement, {
    EditorSelection? selection,
    EditorStructureIntent? intent,
  }) {
    _flushIrActiveBlockInternal(deactivate: true, notify: false);
    assert(start >= 0 && end < _blocks.length && start <= end);
    if (documentBinding == null) {
      sealHistory();
    }
    final newBlocks = [
      ..._blocks.sublist(0, start),
      ...replacement,
      ..._blocks.sublist(end + 1),
    ];
    EditorSelection? targetSelection = selection ?? _selection;
    if (selection == null && targetSelection != null) {
      final ids = {for (final b in newBlocks) b.id};
      if (!ids.contains(targetSelection.base.blockId) ||
          !ids.contains(targetSelection.extent.blockId)) {
        targetSelection = _selectionAfterBlockRemoval(newBlocks, start);
      }
    }
    _commit(
      newBlocks,
      targetSelection,
      sealBeforeCommit: true,
      intent: intent ??
          EditorStructureIntent('replaceBlockRange', fragment: replacement),
      groupWithPrevious: false,
    );
    sealHistory();
  }

  /// 清理临时任务占位的历史引用，不改变当前正文和用户其他撤销记录。
  /// 调用方应在正式内容替换临时块之后调用，防止 undo 恢复无主占位。
  void forgetTransientBlockInHistory(String blockId) {
    // 不能只改 blocks 留下过期语义历史；绑定未提供历史重映射协议。
    if (documentBinding != null) {
      throw const EditorDocumentRejection(
        '文档绑定尚不支持清理临时块历史',
        code: 'history_remap_unsupported',
      );
    }
    _HistoryEntry clean(_HistoryEntry entry) {
      final blocks = entry.blocks.where((block) => block.id != blockId).toList();
      if (blocks.length == entry.blocks.length) return entry;
      final selection = entry.selection;
      return _HistoryEntry(
        blocks: List.unmodifiable(_ensureTextBlock(blocks)),
        selection: selection?.base.blockId == blockId || selection?.extent.blockId == blockId
            ? null : selection,
      );
    }
    for (var i = 0; i < _undoStack.length; i++) { _undoStack[i] = clean(_undoStack[i]); }
    for (var i = 0; i < _redoStack.length; i++) { _redoStack[i] = clean(_redoStack[i]); }
  }

  /// 块 id 发号(结构命令新建块用,与内部序列一致不撞号)。
  String nextBlockId() => _nextId();

  /// 在 [blockId] 之后插入孤岛块。
  void insertIslandAfter(String blockId, BlockNode node) {
    _flushIrActiveBlockInternal(deactivate: true, notify: false);
    final i = indexOfBlock(blockId);
    if (i < 0) return;
    if (documentBinding == null) sealHistory();
    final islandId = _nextId();
    final newBlocks = [..._blocks];
    newBlocks.insert(i + 1, IslandBlock(id: islandId, node: node));
    _commit(
      newBlocks,
      EditorSelection(
        base: EditorPosition(blockId: islandId, offset: 0),
        extent: EditorPosition(blockId: islandId, offset: 1),
      ),
      sealBeforeCommit: true,
      intent: const EditorStructureIntent('insertIslandAfter'),
      groupWithPrevious: false,
    );
    sealHistory();
  }

  /// 将落在原始插入串 [raw]（从 [baseStart] 起插入）坐标系下的偏移 [pos]
  /// 映射到经 [EditableTextContent.sanitizeText] 清洗后的坐标系。
  static int _mapOffsetAfterSanitize(
    String raw,
    String sanitized,
    int baseStart,
    int pos,
  ) {
    if (identical(raw, sanitized) || pos <= baseStart) return pos;
    final rawEnd = baseStart + raw.length;
    if (pos >= rawEnd) return pos - (raw.length - sanitized.length);
    final rel = pos - baseStart;
    var mappedRel = 0;
    for (var k = 0; k < rel; k++) {
      final cu = raw.codeUnitAt(k);
      if (cu == 0xFFFC) continue;
      if (cu == 0x0D && k + 1 < raw.length && raw.codeUnitAt(k + 1) == 0x0A) {
        continue;
      }
      mappedRel++;
    }
    return baseStart + mappedRel;
  }

  /// IME 主路径:替换 [blockId] 块内 `[start, end)` 为 [replacement],
  /// 光标置于 [caretOffset],composing 透传。
  ///
  /// `start == end && replacement.isEmpty` = 纯选区/composing 更新
  /// (IME 移动光标 / 仅更新 composing 标记),**不记历史**。
  ///
  /// 入口统一调用 [EditableTextContent.sanitizeText] 兜底清洗裸哨兵与 CRLF，
  /// 并同步修正 [caretOffset] 与 [composing] 偏移。
  void imeReplace(
    String blockId,
    int start,
    int end,
    String replacement, {
    required int caretOffset,
    TextRange composing = TextRange.empty,
  }) {
    final i = indexOfBlock(blockId);
    if (i < 0) return;
    final block = _blocks[i];
    if (block is! TextBlock) return;

    // IR 活跃块路径：在恒定源坐标系上处理 IME 纯移动、composing 冻结局部脏缓冲与上屏回写。
    final irBuf = _irBuffer;
    if (_mode == EditorMode.ir && irBuf != null && irBuf.blockId == blockId) {
      _imeReplaceInIrActiveBlock(
        irBuf,
        i,
        block,
        start,
        end,
        replacement,
        caretOffset: caretOffset,
        composing: composing,
      );
      return;
    }

    final safeStart = start.clamp(0, block.content.length);
    final safeEnd = end.clamp(safeStart, block.content.length);
    final sanitized = EditableTextContent.sanitizeText(replacement);
    final sanitizedCaret = _mapOffsetAfterSanitize(
      replacement,
      sanitized,
      safeStart,
      caretOffset,
    );
    final sanitizedComposing = composing.isValid
        ? TextRange(
            start: _mapOffsetAfterSanitize(
              replacement,
              sanitized,
              safeStart,
              composing.start,
            ),
            end: _mapOffsetAfterSanitize(
              replacement,
              sanitized,
              safeStart,
              composing.end,
            ),
          )
        : TextRange.empty;
    final isTextChange = safeStart != safeEnd || sanitized.isNotEmpty;

    if (!isTextChange) {
      final prevBlockId = _selection?.extent.blockId;
      final prevSel = _selection;
      _selection = _clampSelection(EditorSelection.collapsed(
        EditorPosition(blockId: blockId, offset: sanitizedCaret),
      ));
      // 平台驱动的光标移动(IME 方向键/点击回喂)同样中断连续编辑与输入规则回滚窗口;
      // 选区没实际变化(纯 composing 更新)不清。
      if (_selection != prevSel) {
        _lastEditPos = null;
        _clearInputRuleUndo();
      }
      _composing = _clampComposing(sanitizedComposing, _selection);
      if (hasComposing) _clearInputRuleUndo();
      if (!hasComposing &&
          (_selection != prevSel || _pendingConsumedInComposing)) {
        _clearPending();
      }
      // ir 大一统:平台驱动的纯光标移动同样走「进入物化/离开折叠」
      // 收口(IME 方向键/点击由平台回喂 setEditingState 的路径)。
      // composing 活跃时 hasComposing 在收口内部挡住,不折不物化。
      _reconcileLiteralsAfterCaretMove(prevBlockId);
      notifyListeners();
      return;
    }

    // 软键盘单步退格紧跟输入规则触发时，同样命中即时回滚恢复原始字面文本。
    if (sanitized.isEmpty &&
        (!sanitizedComposing.isValid || sanitizedComposing.isCollapsed) &&
        _lastInputRuleUndo != null &&
        _selection != null &&
        _selection!.isCollapsed &&
        blockId == _lastInputRuleUndo!.appliedSelection.blockId &&
        safeEnd == _lastInputRuleUndo!.appliedSelection.offset &&
        sanitizedCaret == safeStart &&
        safeStart < safeEnd) {
      final beforeText = block.content.text.substring(0, safeEnd);
      final lastCluster =
          beforeText.characters.isEmpty ? '' : beforeText.characters.last;
      if (lastCluster.isNotEmpty &&
          safeStart == safeEnd - lastCluster.length &&
          _tryUndoInputRule()) {
        return;
      }
    }

    // 选中单张行内图片原子时直接输入文本：改为在图片右侧插入，不覆写删图；
    // 仅空串删除（Backspace/Delete）才移除图片。
    var effStart = safeStart;
    var effEnd = safeEnd;
    var effCaret = sanitizedCaret;
    var effComposing = sanitizedComposing;
    if (sanitized.isNotEmpty &&
        safeEnd == safeStart + 1 &&
        block.content.atoms[safeStart] is ImageRun) {
      effStart = safeEnd;
      effEnd = safeEnd;
      effCaret = sanitizedCaret + 1;
      if (sanitizedComposing.isValid && !sanitizedComposing.isCollapsed) {
        effComposing = TextRange(
          start: sanitizedComposing.start + 1,
          end: sanitizedComposing.end + 1,
        );
      }
    }

    // 末端延伸(inclusive marks;仅纯插入形态生效,replace 内部判定):
    // 粗体末尾继续打字 = 继续粗体。pending 锚点命中时不隐式延伸(下方
    // applyExactMarks 按用户显式意图整段重设)。含定界符字符的插入同样
    // 不延伸:格式符是语法不是内容(与 insertText 同口径 —— 吸进 mark
    // 会得到 em("123*") 假内容,spin 折不回,永远解不开)。
    final pendingHit = _pendingMarks != null &&
        _pendingAnchor != null &&
        _pendingAnchor!.blockId == blockId &&
        _pendingAnchor!.offset == effStart;
    final continuousEdit = _isContinuousEditAt(blockId, effStart);
    var content = block.content.replace(
      effStart,
      effEnd,
      sanitized,
      extendMarksAtEnd: !pendingHit &&
          !_suppressEndExtension(block.content, blockId, effStart, sanitized),
      extendAttrMarksAtEnd: continuousEdit,
    );
    // pending marks:替换起点命中锚点(打字第一个字符)时施加。
    // composing 进行中保留 pending(候选切换会反复 replace 同区间);
    // 非 composing 或 composing 结束(含分段上屏/扩展上屏/纯删除)统一由
    // [_commit] 清理,杜绝过期锚点滞留。
    final appliedPending = pendingHit && sanitized.isNotEmpty;
    if (appliedPending) {
      content = content.applyExactMarks(
        effStart,
        effStart + sanitized.length,
        _pendingMarks!,
      );
      if (_pendingClearAttrMarks) {
        content = _stripNonLinkAttrMarks(
          content,
          effStart,
          effStart + sanitized.length,
        );
      }
    }
    final newBlocks = [..._blocks];
    // ir spin(移动端退格主通道:IME 退格不走 backspace(),文本变更全
    // 从这里过):composing 无效/collapsed 时对落地后的内容整块扫描,
    // 删出的完整字面对立即折叠。composing 活跃跳过 —— 预编辑文本是
    // 临时的,折叠会撕坏候选窗口。折叠改写了文本时,调用方
    // (EditorImeClient)的 reconcile 检查(文档 != 平台窗口)会兜底
    // 强制回喂,无需额外通知。
    final composingActive =
        effComposing.isValid && !effComposing.isCollapsed;
    var caret = effCaret;
    if (!composingActive) {
      final spun = _maybeSpin(content, effCaret.clamp(0, content.length));
      content = spun.content;
      caret = spun.caret;
    }
    final keepPendingForComposing =
        composingActive && (appliedPending || _pendingConsumedInComposing);
    newBlocks[i] = block.copyWith(content: content);
    _commit(
      newBlocks,
      EditorSelection.collapsed(
        EditorPosition(blockId: blockId, offset: caret),
      ),
      intent: const EditorStructureIntent('imeReplace'),
      groupWithPrevious: true,
      composing: effComposing,
      clearPendingOnCommit: !keepPendingForComposing,
    );
    if (keepPendingForComposing && appliedPending) {
      _pendingConsumedInComposing = true;
    }
  }

  /// IR 活跃块内的 `imeReplace` 专用路径：
  /// - 纯移动光标（`!isTextChange && !composingActive && !wasComposing`）：
  ///   绝对不调用 `_commit`、不修改 `blocks`、不自增 `docRevision`；
  /// - `composingActive == true`：局部写入源缓冲并标 `dirty = true`，冻结展开集仅平移
  ///   冻结偏移，不触发 `_commit` 与语义树校验，避免打断中文拼字；
  /// - `composingActive == false`（普通输入或上屏落地）：将源缓冲折叠结果原子写回
  ///   L1 `blocks` 与文档绑定，同时维持源缓冲展开态与恒定源坐标。
  void _imeReplaceInIrActiveBlock(
    IrActiveBlockBuffer buf,
    int blockIndex,
    TextBlock rawBlock,
    int start,
    int end,
    String replacement, {
    required int caretOffset,
    TextRange composing = TextRange.empty,
  }) {
    final source = buf.sourceContent;
    final safeStart = start.clamp(0, source.length);
    final safeEnd = end.clamp(safeStart, source.length);
    final sanitized = EditableTextContent.sanitizeText(replacement);
    final sanitizedCaret = _mapOffsetAfterSanitize(
      replacement,
      sanitized,
      safeStart,
      caretOffset,
    );
    final sanitizedComposing = composing.isValid
        ? TextRange(
            start: _mapOffsetAfterSanitize(
              replacement,
              sanitized,
              safeStart,
              composing.start,
            ),
            end: _mapOffsetAfterSanitize(
              replacement,
              sanitized,
              safeStart,
              composing.end,
            ),
          )
        : TextRange.empty;
    final isTextChange = safeStart != safeEnd || sanitized.isNotEmpty;
    final composingActive =
        sanitizedComposing.isValid && !sanitizedComposing.isCollapsed;

    if (!isTextChange) {
      final prevSel = _selection;
      final wasComposing = hasComposing;
      _selection = _clampSelection(
        EditorSelection.collapsed(
          EditorPosition(blockId: rawBlock.id, offset: sanitizedCaret),
        ),
      );
      if (_selection != prevSel) {
        _lastEditPos = null;
        _clearInputRuleUndo();
      }
      _composing = _clampComposing(sanitizedComposing, _selection);
      if (hasComposing) {
        _clearInputRuleUndo();
      } else {
        if (wasComposing && buf.dirty) {
          // 组合态收尾（无文本变化，如微软拼音第二步清空 composing）：落盘脏缓冲。
          _flushIrActiveBlockInternal(deactivate: false, notify: false);
        }
        if (_selection != prevSel || _pendingConsumedInComposing) {
          _clearPending();
        }
        buf.frozenRevealOffset = _selection!.extent.offset;
      }
      _irReconcilePending = false;
      _pendingIrReconcileFrom = null;
      _irVisualRevision++;
      notifyListeners();
      return;
    }

    // 软键盘单步退格紧跟输入规则触发时，同样命中即时回滚恢复原始字面文本。
    if (sanitized.isEmpty &&
        !composingActive &&
        _lastInputRuleUndo != null &&
        _selection != null &&
        _selection!.isCollapsed &&
        rawBlock.id == _lastInputRuleUndo!.appliedSelection.blockId &&
        safeEnd == _lastInputRuleUndo!.appliedSelection.offset &&
        sanitizedCaret == safeStart &&
        safeStart < safeEnd) {
      final beforeText = source.text.substring(0, safeEnd);
      final lastCluster =
          beforeText.characters.isEmpty ? '' : beforeText.characters.last;
      if (lastCluster.isNotEmpty &&
          safeStart == safeEnd - lastCluster.length &&
          _tryUndoInputRule()) {
        return;
      }
    }

    var effStart = safeStart;
    var effEnd = safeEnd;
    var effCaret = sanitizedCaret;
    var effComposing = sanitizedComposing;
    if (sanitized.isNotEmpty &&
        safeEnd == safeStart + 1 &&
        source.atoms[safeStart] is ImageRun) {
      effStart = safeEnd;
      effEnd = safeEnd;
      effCaret = sanitizedCaret + 1;
      if (composingActive) {
        effComposing = TextRange(
          start: sanitizedComposing.start + 1,
          end: sanitizedComposing.end + 1,
        );
      }
    }

    final pendingHit = _pendingMarks != null &&
        _pendingAnchor != null &&
        _pendingAnchor!.blockId == rawBlock.id &&
        _pendingAnchor!.offset == effStart;
    final continuousEdit = _isContinuousEditAt(rawBlock.id, effStart);
    var nextSource = source.replace(
      effStart,
      effEnd,
      sanitized,
      extendMarksAtEnd: !pendingHit &&
          !_suppressEndExtension(source, rawBlock.id, effStart, sanitized),
      extendAttrMarksAtEnd: continuousEdit,
    );
    final appliedPending = pendingHit && sanitized.isNotEmpty;
    if (appliedPending) {
      nextSource = nextSource.applyExactMarks(
        effStart,
        effStart + sanitized.length,
        _pendingMarks!,
      );
      if (_pendingClearAttrMarks) {
        nextSource = _stripNonLinkAttrMarks(
          nextSource,
          effStart,
          effStart + sanitized.length,
        );
      }
    }

    if (composingActive) {
      // IME 组词进行中：仅更新活跃块源缓冲并冻结展开集（仅平移冻结偏移），
      // 绝不中途 _commit 或切展开态打断拼字。
      final keepPending = appliedPending || _pendingConsumedInComposing;
      if (!keepPending) _clearPending();
      _clearInputRuleUndo();
      buf.updateSource(nextSource, isDirty: true);
      buf.shiftFrozenRevealForEdit(effStart, effEnd, sanitized.length);
      _selection = _clampSelection(
        EditorSelection.collapsed(
          EditorPosition(blockId: rawBlock.id, offset: effCaret),
        ),
      );
      _composing = _clampComposing(effComposing, _selection);
      if (keepPending && appliedPending) {
        _pendingConsumedInComposing = true;
      }
      _irReconcilePending = false;
      _pendingIrReconcileFrom = null;
      _irVisualRevision++;
      notifyListeners();
      return;
    }

    _commitIrSourceEdit(
      buf: buf,
      blockIndex: blockIndex,
      rawBlock: rawBlock,
      nextSource: nextSource,
      nextSourceCaret: effCaret.clamp(0, nextSource.length),
      intentCommand: 'imeReplace',
      groupWithPrevious: true,
      rederiveFromFolded: appliedPending,
    );
  }

  /// Replaces a cross-block selection as one typing transaction. IME offsets
  /// here are relative to the inserted string, not its previous input window.
  bool replaceCrossBlockSelection(String inserted, {
    required int caretOffset,
    TextRange composing = TextRange.empty,
  }) {
    final selection = _selection;
    final normalized = normalizedSelection();
    if (selection == null || selection.isSingleBlock || normalized == null) return false;
    _flushIrActiveBlockInternal(deactivate: true, notify: false);
    var (from, to) = normalizedSelection()!;
    var first = indexOfBlock(from.blockId);
    var last = indexOfBlock(to.blockId);
    final text = EditableTextContent.sanitizeText(inserted);
    final mappedCaret =
        _mapOffsetAfterSanitize(inserted, text, 0, caretOffset);
    final mappedComposing = composing.isValid
        ? TextRange(
            start: _mapOffsetAfterSanitize(inserted, text, 0, composing.start)
                .clamp(0, text.length),
            end: _mapOffsetAfterSanitize(inserted, text, 0, composing.end)
                .clamp(0, text.length),
          )
        : TextRange.empty;
    if (_blocks[first] is IslandBlock && from.offset >= 1) {
      first++;
      if (first > last) {
        // 零内容跨岛选区（如 islandA@1 -> islandB@0）：在缝隙新建段落插入文本，打破死锁。
        final newId = _nextId();
        final insAt = first.clamp(0, _blocks.length);
        var content = EditableTextContent(text: text);
        var caret = mappedCaret.clamp(0, text.length);
        final composingActive =
            mappedComposing.isValid && !mappedComposing.isCollapsed;
        if (!composingActive) {
          final spun = _maybeSpin(content, caret);
          content = spun.content;
          caret = spun.caret;
        }
        if (documentBinding == null) sealHistory();
        _commit(
          [
            ..._blocks.sublist(0, insAt),
            TextBlock(id: newId, content: content),
            ..._blocks.sublist(insAt),
          ],
          EditorSelection.collapsed(EditorPosition(blockId: newId, offset: caret)),
          sealBeforeCommit: true,
          intent: const EditorStructureIntent('replaceCrossBlockSelection'),
          groupWithPrevious: true,
          composing: mappedComposing,
        );
        return true;
      }
      from = EditorPosition(blockId: _blocks[first].id, offset: 0);
    }
    if (_blocks[last] is IslandBlock && to.offset <= 0) {
      last--;
      if (last < first) {
        final newId = _nextId();
        final insAt = first.clamp(0, _blocks.length);
        var content = EditableTextContent(text: text);
        var caret = mappedCaret.clamp(0, text.length);
        final composingActive =
            mappedComposing.isValid && !mappedComposing.isCollapsed;
        if (!composingActive) {
          final spun = _maybeSpin(content, caret);
          content = spun.content;
          caret = spun.caret;
        }
        if (documentBinding == null) sealHistory();
        _commit(
          [
            ..._blocks.sublist(0, insAt),
            TextBlock(id: newId, content: content),
            ..._blocks.sublist(insAt),
          ],
          EditorSelection.collapsed(EditorPosition(blockId: newId, offset: caret)),
          sealBeforeCommit: true,
          intent: const EditorStructureIntent('replaceCrossBlockSelection'),
          groupWithPrevious: true,
          composing: mappedComposing,
        );
        return true;
      }
      to = EditorPosition(blockId: _blocks[last].id, offset: _blocks[last].selectionLength);
    }
    final head = _blocks[first];
    final tail = _blocks[last];
    final prefix = head is TextBlock ? head.content.slice(0, from.offset) : EditableTextContent.empty;
    final suffix = tail is TextBlock ? tail.content.slice(to.offset, tail.content.length) : EditableTextContent.empty;
    var merged = prefix.concat(suffix).insert(prefix.length, text);
    var caret = prefix.length + mappedCaret.clamp(0, text.length);
    final composingActive =
        mappedComposing.isValid && !mappedComposing.isCollapsed;
    if (!composingActive) {
      final spun = _maybeSpin(merged, caret);
      merged = spun.content;
      caret = spun.caret;
    }
    final block = head is TextBlock ? head : tail is TextBlock ? tail : TextBlock(id: _nextId(), content: EditableTextContent.empty);
    if (documentBinding == null) sealHistory();
    _commit([
      ..._blocks.sublist(0, first),
      block.copyWith(content: merged),
      ..._blocks.sublist(last + 1),
    ], EditorSelection.collapsed(EditorPosition(blockId: block.id, offset: caret)),
      sealBeforeCommit: true,
      intent: const EditorStructureIntent('replaceCrossBlockSelection'),
      groupWithPrevious: true,
      composing: mappedComposing.isValid ? TextRange(
        start: prefix.length + mappedComposing.start,
        end: prefix.length + mappedComposing.end,
      ) : TextRange.empty,
    );
    return true;
  }

  /// 删除当前选区(跨块支持;孤岛按端点四象限归一)。
  void deleteSelection() {
    final norm = normalizedSelection();
    if (norm == null) return;
    var (from, to) = norm;
    if (_selection!.isCollapsed) return;
    if (documentBinding == null) sealHistory();

    var fi = indexOfBlock(from.blockId);
    var ti = indexOfBlock(to.blockId);
    if (fi < 0 || ti < 0) return;

    // 端点四象限归一:岛端点按 offset 决定计入/保留。
    if (_blocks[fi] is IslandBlock) {
      if (from.offset >= 1) {
        // 起于岛后 → 岛保留,起点顺移到下一块头
        fi += 1;
        if (fi > ti) {
          // 零内容跨岛选区（如 islandA@1 -> islandB@0）：折叠到最近可编辑块打破死锁。
          updateSelection(_selectionAfterBlockRemoval(_blocks, fi));
          return;
        }
        from = EditorPosition(blockId: _blocks[fi].id, offset: 0);
      } else {
        from = EditorPosition(blockId: _blocks[fi].id, offset: 0);
      }
    }
    if (_blocks[ti] is IslandBlock) {
      if (to.offset <= 0) {
        // 止于岛前 → 岛保留,终点回移到上一块尾
        ti -= 1;
        if (ti < fi) {
          updateSelection(_selectionAfterBlockRemoval(_blocks, fi));
          return;
        }
        to = EditorPosition(
          blockId: _blocks[ti].id,
          offset: _blocks[ti].selectionLength,
        );
      } else {
        to = EditorPosition(blockId: _blocks[ti].id, offset: 1);
      }
    }

    final fromBlock = _blocks[fi];
    // IR 活跃块内的单块选区删除（含删除展开态定界符片段）：直接在源缓冲执行并折叠回 L1。
    final irBuf = _irBuffer;
    if (fi == ti &&
        _mode == EditorMode.ir &&
        fromBlock is TextBlock &&
        irBuf != null &&
        irBuf.blockId == fromBlock.id) {
      final nextSource = irBuf.sourceContent.delete(from.offset, to.offset);
      _commitIrSourceEdit(
        buf: irBuf,
        blockIndex: fi,
        rawBlock: fromBlock,
        nextSource: nextSource,
        nextSourceCaret: from.offset,
        intentCommand: 'deleteSelection',
        sealBeforeCommit: true,
        groupWithPrevious: false,
      );
      sealHistory();
      return;
    }
    if (irBuf != null) {
      _flushIrActiveBlockInternal(deactivate: true, notify: false);
      final refreshed = normalizedSelection();
      if (refreshed == null || _selection!.isCollapsed) return;
      from = refreshed.$1;
      to = refreshed.$2;
      fi = indexOfBlock(from.blockId);
      ti = indexOfBlock(to.blockId);
      if (fi < 0 || ti < 0) return;
    }
    final refreshedFromBlock = _blocks[fi];
    final refreshedToBlock = _blocks[ti];
    final newBlocks = <EditorBlock>[..._blocks.sublist(0, fi)];
    EditorPosition? caret;
    ({
      String blockId,
      EditableTextContent baseContent,
      EditableTextContent sourceContent,
      int sourceCaret,
    })? pendingIrSource;

    if (fi == ti) {
      if (refreshedFromBlock is TextBlock) {
        final nextRaw = refreshedFromBlock.content.delete(from.offset, to.offset);
        if (_mode == EditorMode.ir) {
          final folded = foldInlineMarksForExport(nextRaw, carets: [from.offset]);
          newBlocks.add(refreshedFromBlock.copyWith(content: folded.content));
          caret = EditorPosition(
            blockId: refreshedFromBlock.id,
            offset: folded.carets.first,
          );
          if (!identical(folded.content, nextRaw)) {
            pendingIrSource = (
              blockId: refreshedFromBlock.id,
              baseContent: folded.content,
              sourceContent: nextRaw,
              sourceCaret: from.offset.clamp(0, nextRaw.length),
            );
          }
        } else {
          final spun = _maybeSpin(nextRaw, from.offset);
          newBlocks.add(refreshedFromBlock.copyWith(content: spun.content));
          caret = EditorPosition(blockId: refreshedFromBlock.id, offset: spun.caret);
        }
      }
      // 单岛整选:直接不加(删除),光标由 _selectionAfterBlockRemoval 落到最近邻文本块
    } else {
      // 首块残余
      EditableTextContent? headContent;
      TextBlock? headBlock;
      if (refreshedFromBlock is TextBlock) {
        headBlock = refreshedFromBlock;
        headContent =
            refreshedFromBlock.content.delete(from.offset, refreshedFromBlock.content.length);
      }
      // 尾块残余
      EditableTextContent? tailContent;
      TextBlock? tailBlock;
      if (refreshedToBlock is TextBlock) {
        tailBlock = refreshedToBlock;
        tailContent = refreshedToBlock.content.delete(0, to.offset);
      }

      if (headBlock != null && tailContent != null) {
        // 文-文:合并(首块 kind 胜出)。
        final mergedRaw = headContent!.concat(tailContent);
        if (_mode == EditorMode.ir) {
          final folded = foldInlineMarksForExport(
            mergedRaw,
            carets: [from.offset],
          );
          newBlocks.add(headBlock.copyWith(content: folded.content));
          caret = EditorPosition(
            blockId: headBlock.id,
            offset: folded.carets.first,
          );
          if (!identical(folded.content, mergedRaw)) {
            pendingIrSource = (
              blockId: headBlock.id,
              baseContent: folded.content,
              sourceContent: mergedRaw,
              sourceCaret: from.offset.clamp(0, mergedRaw.length),
            );
          }
        } else {
          final spun = _maybeSpin(mergedRaw, from.offset);
          newBlocks.add(headBlock.copyWith(content: spun.content));
          caret = EditorPosition(blockId: headBlock.id, offset: spun.caret);
        }
      } else if (headBlock != null) {
        // 文-岛:首块残余保留,岛删除
        newBlocks.add(headBlock.copyWith(content: headContent!));
        caret = EditorPosition(blockId: headBlock.id, offset: from.offset);
      } else if (tailBlock != null) {
        // 岛-文:尾块残余保留
        newBlocks.add(tailBlock.copyWith(content: tailContent!));
        caret = EditorPosition(blockId: tailBlock.id, offset: 0);
      }
      // 岛-岛:两端都删,光标由 _selectionAfterBlockRemoval 落到最近邻文本块
    }

    newBlocks.addAll(_blocks.sublist(ti + 1));
    final ensured = _ensureTextBlock(newBlocks);
    final nextSelection = caret != null
        ? EditorSelection.collapsed(caret)
        : _selectionAfterBlockRemoval(ensured, fi);
    _commit(
      ensured,
      nextSelection,
      sealBeforeCommit: true,
      intent: const EditorStructureIntent('deleteSelection'),
      groupWithPrevious: false,
    );
    if (pendingIrSource != null) {
      _irBuffer = IrActiveBlockBuffer.fromPair(
        blockId: pendingIrSource.blockId,
        baseContent: pendingIrSource.baseContent,
        sourceContent: pendingIrSource.sourceContent,
        revealOffset: pendingIrSource.sourceCaret,
      );
      _selection = _clampSelection(
        EditorSelection.collapsed(
          EditorPosition(
            blockId: pendingIrSource.blockId,
            offset: pendingIrSource.sourceCaret,
          ),
        ),
      );
      _irVisualRevision++;
      notifyListeners();
    } else if (_mode == EditorMode.ir) {
      _activateIrBufferForCurrentCollapsedSelection(notify: false);
    }
    sealHistory();
  }

  /// 光标前删一个 grapheme(折叠态 Backspace)。
  ///
  /// - 块首 + 前块是文本块 → 合并;
  /// - 块首 + 前块是岛 → **第一次整选岛**(两段式删除,再按才删);
  /// - 光标在岛上(整选态由 deleteSelection 处理,折叠在岛 offset 上
  ///   理论不出现,防御为选中岛)。
  void backspace() {
    if (documentBinding != null && !_atomicEditActive) {
      return runAtomicEdit(() => backspace());
    }
    final sel = _selection;
    if (sel == null) return;
    if (!sel.isCollapsed) {
      deleteSelection();
      return;
    }
    if (_tryUndoInputRule()) return;
    final pos = sel.extent;
    final i = indexOfBlock(pos.blockId);
    if (i < 0) return;
    final block = _blocks[i];

    if (block is IslandBlock) {
      _selectIsland(block.id);
      return;
    }
    block as TextBlock;

    if (pos.offset == 0) {
      if (_irBuffer != null) {
        _flushIrActiveBlockInternal(deactivate: true, notify: false);
      }
      // 列表项/标题/容器块首退格:先降级(对齐 Discourse keymap.js),不合并。
      if (block.isListItem) {
        _demoteListItemWithSubtree(i);
        return;
      }
      if (block.isHeading) {
        _updateBlockAttrs(i, block.asParagraph());
        return;
      }
      if (block.containers.isNotEmpty) {
        // 容器内非首段且有内容时优先与同容器上一段合并；
        // 首段或空段仍按原语义弹出最内层容器。
        if (block.content.length > 0 &&
            i > 0 &&
            _blocks[i - 1] is TextBlock &&
            listEquals(_blocks[i - 1].containers, block.containers)) {
          mergeWithPrevious(pos.blockId);
          return;
        }
        // 弹出最内层容器(退出 quote/spoiler/details/callout 一层)
        _updateBlockAttrs(
          i,
          block.copyWith(
            containers:
                block.containers.sublist(0, block.containers.length - 1),
          ),
        );
        return;
      }
      if (i == 0) return;
      final prev = _blocks[i - 1];
      if (prev is IslandBlock) {
        _selectIsland(prev.id);
        return;
      }
      mergeWithPrevious(pos.blockId);
      return;
    }

    // IR 活跃块块内退格：直接在源缓冲按 grapheme 删除（支持直接删改 `**`/`/``/`](url)`）。
    final irBuf = _irBuffer;
    if (_mode == EditorMode.ir && irBuf != null && irBuf.blockId == block.id) {
      final source = irBuf.sourceContent;
      final before = source.text.substring(0, pos.offset.clamp(0, source.length));
      final lastCluster =
          before.characters.isEmpty ? '' : before.characters.last;
      if (lastCluster.isEmpty) return;
      final delStart = before.length - lastCluster.length;
      final nextSource = source.delete(delStart, before.length);
      _commitIrSourceEdit(
        buf: irBuf,
        blockIndex: i,
        rawBlock: block,
        nextSource: nextSource,
        nextSourceCaret: delStart,
        intentCommand: 'backspace',
        groupWithPrevious: true,
      );
      return;
    }

    // 找光标前一个 grapheme 的起点(原子 FFFC 恒 1)
    final before = block.content.text.substring(0, pos.offset);
    final lastCluster =
        before.characters.isEmpty ? '' : before.characters.last;
    final delStart = pos.offset - lastCluster.length;
    // ir spin:删字可能拼出完整字面标记对(`**bold***` 删掉尾 `*`),
    // 同一事务折叠(见 inline_spin.dart)。
    final spun =
        _maybeSpin(block.content.delete(delStart, pos.offset), delStart);
    final newBlocks = [..._blocks];
    newBlocks[i] = block.copyWith(content: spun.content);
    _commit(
      newBlocks,
      EditorSelection.collapsed(pos.copyWith(offset: spun.caret)),
      intent: const EditorStructureIntent('backspace'),
      groupWithPrevious: true,
    );
  }

  /// ir spin 门:仅 ir 模式对 [content] 整块「物化→重折叠」(见
  /// inline_spin.dart);wysiwyg 原样返回。在既有事务 _commit 前对新
  /// content 施加 = 同一 undo 步。
  ///
  /// 守卫统一闭区间(Vditor「移出才折叠」):编辑事务后光标必然贴在
  /// 编辑点,字面对保持展开(打完 `*x*` 不立即折,内容由视图层语法
  /// 着色出格式效果);真正的折叠只发生在光标移动收口
  /// (_reconcileLiteralsAfterCaretMove)光标彻底离开字面区之后。
  SpinResult _maybeSpin(EditableTextContent content, int caret) {
    if (_mode != EditorMode.ir) return (content: content, caret: caret);
    return spinInlineMarks(content, caret: caret, guardInclusive: true);
  }

  /// 光标后删一个 grapheme(Forward Delete;段尾对岛同样两段式)。
  void deleteForward() {
    if (documentBinding != null && !_atomicEditActive) {
      return runAtomicEdit(() => deleteForward());
    }
    final sel = _selection;
    if (sel == null) return;
    if (!sel.isCollapsed) {
      deleteSelection();
      return;
    }
    _clearInputRuleUndo();
    final pos = sel.extent;
    final i = indexOfBlock(pos.blockId);
    if (i < 0) return;
    final block = _blocks[i];

    if (block is IslandBlock) {
      _selectIsland(block.id);
      return;
    }
    block as TextBlock;

    final irBuf = _irBuffer;
    final activeInIr =
        _mode == EditorMode.ir && irBuf != null && irBuf.blockId == block.id;
    final activeContent = activeInIr ? irBuf.sourceContent : block.content;

    if (pos.offset >= activeContent.length) {
      if (activeInIr) {
        _flushIrActiveBlockInternal(deactivate: true, notify: false);
      }
      if (i + 1 >= _blocks.length) return;
      final next = _blocks[i + 1];
      if (next is IslandBlock) {
        _selectIsland(next.id);
        return;
      }
      mergeWithPrevious(next.id);
      return;
    }
    if (activeInIr) {
      final after = activeContent.text.substring(pos.offset);
      final step = after.characters.isEmpty ? 0 : after.characters.first.length;
      if (step == 0) return;
      final nextSource = activeContent.delete(pos.offset, pos.offset + step);
      _commitIrSourceEdit(
        buf: irBuf,
        blockIndex: i,
        rawBlock: block,
        nextSource: nextSource,
        nextSourceCaret: pos.offset,
        intentCommand: 'deleteForward',
        groupWithPrevious: true,
      );
      return;
    }
    final after = block.content.text.substring(pos.offset);
    final step = after.characters.isEmpty ? 0 : after.characters.first.length;
    if (step == 0) return;
    // ir spin:同 backspace,前删也可能拼出完整字面对。
    final spun = _maybeSpin(
        block.content.delete(pos.offset, pos.offset + step), pos.offset);
    final newBlocks = [..._blocks];
    newBlocks[i] = block.copyWith(content: spun.content);
    _commit(
      newBlocks,
      EditorSelection.collapsed(pos.copyWith(offset: spun.caret)),
      intent: const EditorStructureIntent('deleteForward'),
      groupWithPrevious: true,
    );
  }

  void _selectIsland(String islandId) {
    sealHistory();
    updateSelection(EditorSelection(
      base: EditorPosition(blockId: islandId, offset: 0),
      extent: EditorPosition(blockId: islandId, offset: 1),
    ));
  }

  /// 回车是否插**软换行**(段内 `\n` → cook 成 `<br>`)而非新建块。
  ///
  /// 宿主偏好,硬件按键链与 IME 两条回车路径共用(见 [insertNewline])。
  /// 默认 false = 保持"回车即分块"的历史语义,由宿主显式打开。
  ///
  /// 背景:块间序列化用 `\n\n`,cook 成两个 `<p>`,行距比 Discourse
  /// 网页版 composer(回车插单个 `\n`)明显大。
  bool enterInsertsSoftBreak = false;

  /// 回车的统一入口:按 [enterInsertsSoftBreak] 决定软换行还是分块。
  ///
  /// 列表项、标题、容器内的块始终分块 —— 前两者要接着开下一条 / 退出
  /// 标题,软换行没有意义;容器内(引用/剧透/…)必须走 splitBlock,
  /// 因为"回车退出容器"的逐级弹出只写在 splitBlock 里 —— 若软换行只
  /// insertText('\n'),光标会被永远困在容器最后一个非空段里,回车多少
  /// 次都出不去(容器内软换行本身对 BBCode/blockquote 序列化也没意义)。
  void insertNewline() {
    if (!enterInsertsSoftBreak) {
      splitBlock();
      return;
    }
    final sel = _selection;
    final norm = normalizedSelection();
    if (sel == null || norm == null) {
      splitBlock();
      return;
    }
    // 判定最终承载换行的目标块：跨块选区按归一化首/尾归约（避免反向选区误判）。
    TextBlock? block;
    if (sel.isSingleBlock) {
      block = textBlockById(norm.$1.blockId);
    } else {
      final (from, to) = norm;
      var fi = indexOfBlock(from.blockId);
      var ti = indexOfBlock(to.blockId);
      if (fi >= 0 && ti >= 0) {
        if (_blocks[fi] is IslandBlock && from.offset >= 1) fi++;
        if (_blocks[ti] is IslandBlock && to.offset <= 0) ti--;
        if (fi <= ti) {
          final head = _blocks[fi];
          final tail = _blocks[ti];
          block = head is TextBlock ? head : (tail is TextBlock ? tail : null);
        }
      }
    }
    if (block == null ||
        block.isListItem ||
        block.isHeading ||
        block.containers.isNotEmpty) {
      splitBlock();
      return;
    }
    // 软换行模式下，若光标停在软换行产生的空行（紧跟 '\n' 且当前行无字符），
    // 再次回车转为真正分段：移除多余的分隔 '\n' 后 splitBlock，让移动端无
    // Shift+Enter 时也能自然另起段落。
    if (sel.isCollapsed) {
      final activeBlock = displayBlockFor(block);
      final offset = sel.extent.offset;
      final text = activeBlock.content.text;
      if (offset > 0 &&
          offset <= text.length &&
          text[offset - 1] == '\n' &&
          (offset == text.length || text[offset] == '\n')) {
        runAtomicEdit(() {
          _flushIrActiveBlockInternal(deactivate: true, notify: false);
          final curOffset = _selection?.extent.offset ?? 0;
          final idx = indexOfBlock(block!.id);
          if (idx < 0 || curOffset <= 0) return;
          final cur = _blocks[idx] as TextBlock;
          final newBlocks = [..._blocks];
          newBlocks[idx] = cur.copyWith(
            content: cur.content.delete(curOffset - 1, curOffset),
          );
          _commit(
            newBlocks,
            EditorSelection.collapsed(
              EditorPosition(blockId: block.id, offset: curOffset - 1),
            ),
            sealBeforeCommit: true,
            intent: const EditorStructureIntent('backspace'),
            groupWithPrevious: false,
          );
          splitBlock();
        });
        return;
      }
    }
    if (sel.isCollapsed && !hasComposing) {
      runAtomicEdit(() {
        if (_irBuffer == null) {
          applyAutoLinkifyBeforeOffset(block!.id, sel.extent.offset);
        } else {
          final foldedOffset = _irBuffer!.mapSourceOffsetToFolded(sel.extent.offset);
          _flushIrActiveBlockInternal(deactivate: true, notify: false);
          applyAutoLinkifyBeforeOffset(block!.id, foldedOffset);
          _activateIrBufferForCurrentCollapsedSelection(notify: false);
        }
        insertText('\n');
      });
      return;
    }
    insertText('\n');
  }

  /// 光标处回车分块(属性感知,语义表见计划)。
  void splitBlock() {
    if (!_atomicEditActive) {
      return runAtomicEdit(() => splitBlock());
    }
    if (_irBuffer != null) {
      _flushIrActiveBlockInternal(deactivate: true, notify: false);
    }
    final sel = _selection;
    if (sel == null) return;
    // 岛整选态回车:不删岛,岛后建空段(Notion 等主流的"选中块回车")。
    if (!sel.isCollapsed && sel.isSingleBlock) {
      final b = blockById(sel.extent.blockId);
      if (b is IslandBlock) {
        _insertParagraphNear(
          indexOfBlock(b.id),
          after: true,
          containers: b.containers,
        );
        return;
      }
    }
    if (!sel.isCollapsed) deleteSelection();
    final pos = _selection!.extent;
    final i = indexOfBlock(pos.blockId);
    if (i < 0) return;
    final rawBlock = _blocks[i];

    // 岛上折叠光标回车:offset 0 → 岛前建段;1 → 岛后建段。
    if (rawBlock is IslandBlock) {
      _insertParagraphNear(
        i,
        after: pos.offset > 0,
        containers: rawBlock.containers,
      );
      return;
    }
    var block = rawBlock as TextBlock;

    // 空列表项回车:原地降级并同步提升紧随子项(逐级退出),不分裂。
    if (block.isListItem && block.content.length == 0) {
      _demoteListItemWithSubtree(i);
      return;
    }
    // 容器内空段回车:弹出最内层容器(逐级退出 quote/spoiler/…)。
    if (block.containers.isNotEmpty &&
        block.isParagraph &&
        block.content.length == 0) {
      _updateBlockAttrs(
        i,
        block.copyWith(
          containers:
              block.containers.sublist(0, block.containers.length - 1),
        ),
      );
      return;
    }

    // 非 composing 态回车前，对光标前的裸 URL / 邮箱执行实时自动链接化。
    if (!hasComposing && pos.offset > 0) {
      if (applyAutoLinkifyBeforeOffset(block.id, pos.offset)) {
        block = _blocks[i] as TextBlock;
      }
    }

    if (documentBinding == null) sealHistory();
    final (before, after) = block.content.split(pos.offset);
    final newId = _nextId();

    // 新块属性:heading 尾回车 → 段落;其余继承(heading 中部两半同级,
    // listItem 同 kind/depth,容器同栈)。
    final atTail = pos.offset >= block.content.length;
    final TextBlock newBlock;
    if (block.isHeading && atTail) {
      newBlock = TextBlock(
        id: newId,
        content: after,
        containers: block.containers,
      );
    } else {
      newBlock = block
          .copyWith(content: after)
          .let((b) => TextBlock(
                id: newId,
                content: b.content,
                kind: b.kind,
                headingLevel: b.headingLevel,
                ordered: b.ordered,
                listLoose: b.listLoose,
                depth: b.depth,
                // listStart 只属于 run 首项,分裂出的新项不带
                containers: b.containers,
              ));
    }

    final newBlocks = [..._blocks];
    newBlocks[i] = block.copyWith(content: before);
    newBlocks.insert(i + 1, newBlock);
    _commit(
      newBlocks,
      EditorSelection.collapsed(EditorPosition(blockId: newId, offset: 0)),
      sealBeforeCommit: true,
      intent: const EditorStructureIntent('splitBlock'),
      groupWithPrevious: false,
    );
    if (_mode == EditorMode.ir) {
      _activateIrBufferForCurrentCollapsedSelection(notify: false);
    }
    sealHistory();
  }

  /// 纯按偏移拆分文本块：不触发空列表项降级、空容器退壳或标题尾转段，
  /// 供软行隔离与块级输入规则复用；返回新块 id。
  String? _splitTextBlockRaw(String blockId, int offset) {
    final i = indexOfBlock(blockId);
    if (i < 0) return null;
    final block = _blocks[i];
    if (block is! TextBlock) return null;
    final safeOffset = offset.clamp(0, block.content.length);
    final (before, after) = block.content.split(safeOffset);
    final newId = _nextId();
    final newBlock = TextBlock(
      id: newId,
      content: after,
      kind: block.kind,
      headingLevel: block.headingLevel,
      ordered: block.ordered,
      listLoose: block.listLoose,
      depth: block.depth,
      containers: block.containers,
    );
    final newBlocks = [..._blocks];
    newBlocks[i] = block.copyWith(content: before);
    newBlocks.insert(i + 1, newBlock);
    _commit(
      newBlocks,
      EditorSelection.collapsed(EditorPosition(blockId: newId, offset: 0)),
      sealBeforeCommit: true,
      intent: const EditorStructureIntent('splitBlock'),
      groupWithPrevious: false,
    );
    return newId;
  }

  /// 在 [index] 块前/后插入空段并聚焦(岛回车路径共用)。
  /// 在岛前/后插入空段并落光标(岛选中态「加段」把手;splitBlock 的
  /// 岛路径同语义,公开给视图层直调)。
  void insertParagraphNearIsland(String islandId, {required bool after}) {
    final i = indexOfBlock(islandId);
    if (i < 0 || _blocks[i] is! IslandBlock) return;
    _insertParagraphNear(
      i,
      after: after,
      containers: _blocks[i].containers,
    );
  }

  /// 仅当文档末块为顶层普通段落且以空行结尾时返回 true；
  /// 标题/列表项/容器内空块需要由 [continueAfterDocument] 在文末新建顶层空段逃出。
  bool get endsWithBlankLine {
    final last = _blocks.last;
    if (last is! TextBlock) return false;
    if (!last.isParagraph || last.containers.isNotEmpty) return false;
    final text = last.content.text;
    final contentEnd = text.trimRight().length;
    return contentEnd == 0 || text.indexOf('\n', contentEnd) >= 0;
  }

  /// 已有空行时只放置光标，否则在文末新增一个可撤销的顶层段落。
  void continueAfterDocument() {
    if (endsWithBlankLine) {
      final last = _blocks.last;
      updateSelection(EditorSelection.collapsed(
        EditorPosition(blockId: last.id, offset: last.selectionLength),
      ));
      return;
    }
    _insertParagraphNear(_blocks.length - 1, after: true);
  }

  /// 从对象回到输入：优先使用同行文字或同容器邻段，边界或跨容器边界时创建空段。
  void placeCaretBesideObject(
    String blockId, {
    int? atomOffset,
    required bool after,
  }) {
    final index = indexOfBlock(blockId);
    if (index < 0) return;
    final block = _blocks[index];
    final offset = (atomOffset ?? 0) + (after ? 1 : 0);
    if (block is TextBlock &&
        atomOffset != null &&
        (after ? offset < block.content.length : offset > 0)) {
      updateSelection(
        EditorSelection.collapsed(
          EditorPosition(blockId: blockId, offset: offset),
        ),
      );
      return;
    }
    final neighborIndex = index + (after ? 1 : -1);
    if (neighborIndex >= 0 &&
        neighborIndex < _blocks.length &&
        _blocks[neighborIndex] is TextBlock &&
        listEquals(_blocks[neighborIndex].containers, block.containers)) {
      final neighbor = _blocks[neighborIndex] as TextBlock;
      updateSelection(
        EditorSelection.collapsed(
          EditorPosition(
            blockId: neighbor.id,
            offset: after ? 0 : neighbor.content.length,
          ),
        ),
      );
      return;
    }
    if (block is IslandBlock) {
      _insertParagraphNear(
        index,
        after: after,
        containers: block.containers,
      );
    } else if (block is TextBlock && atomOffset != null) {
      updateSelection(
        EditorSelection.collapsed(
          EditorPosition(blockId: blockId, offset: offset),
        ),
      );
      splitBlock();
      if (!after) {
        updateSelection(
          EditorSelection.collapsed(
            EditorPosition(blockId: blockId, offset: 0),
          ),
        );
      }
    }
  }

  void _insertParagraphNear(
    int index, {
    required bool after,
    List<ContainerFrame> containers = const [],
  }) {
    if (index < 0) return;
    if (_irBuffer != null) {
      _flushIrActiveBlockInternal(deactivate: true, notify: false);
    }
    if (documentBinding == null) sealHistory();
    final newId = _nextId();
    final newBlocks = [..._blocks];
    newBlocks.insert(
      after ? index + 1 : index,
      TextBlock(
        id: newId,
        content: EditableTextContent.empty,
        containers: containers,
      ),
    );
    _commit(
      newBlocks,
      EditorSelection.collapsed(EditorPosition(blockId: newId, offset: 0)),
      sealBeforeCommit: true,
      intent: const EditorStructureIntent('_insertParagraphNear'),
      groupWithPrevious: false,
    );
    if (_mode == EditorMode.ir) {
      _activateIrBufferForCurrentCollapsedSelection(notify: false);
    }
    sealHistory();
  }

  /// [blockId] 与上一块合并(块首退格;前块 kind 胜出)。
  /// 首块/前块是岛时无操作(岛路径由 backspace 处理)。
  void mergeWithPrevious(String blockId) {
    if (_irBuffer != null) {
      _flushIrActiveBlockInternal(deactivate: true, notify: false);
    }
    final i = indexOfBlock(blockId);
    if (i <= 0) return;
    final prev = _blocks[i - 1];
    final cur = _blocks[i];
    if (prev is! TextBlock || cur is! TextBlock) return;
    if (documentBinding == null) sealHistory();
    final joinOffset = prev.content.length;
    final newBlocks = [..._blocks];
    newBlocks[i - 1] = prev.copyWith(content: prev.content.concat(cur.content));
    newBlocks.removeAt(i);
    _commit(
      newBlocks,
      EditorSelection.collapsed(
        EditorPosition(blockId: prev.id, offset: joinOffset),
      ),
      sealBeforeCommit: true,
      intent: const EditorStructureIntent('mergeWithPrevious'),
      groupWithPrevious: false,
    );
    if (_mode == EditorMode.ir) {
      _activateIrBufferForCurrentCollapsedSelection(notify: false);
    }
    sealHistory();
  }

  // -----------------------------------------------------------------
  // 格式命令
  // -----------------------------------------------------------------

  /// toggle 行内样式:选区非空 → 区间 toggle;折叠 → pending(下次输入生效)。
  ///
  /// [MarkKind.link] 不走本方法(带 href,用 [applyLink]/[removeLink])。
  void toggleMark(MarkKind kind) {
    assert(kind != MarkKind.link, 'link 用 applyLink/removeLink');
    final sel = _selection;
    if (sel == null) return;

    if (sel.isCollapsed) {
      final block = textBlockById(sel.extent.blockId);
      if (block == null) return;
      final current = (_pendingMarks != null && _pendingAnchor == sel.extent)
          ? _pendingMarks!
          : effectiveMarksAtCaret();
      final next = {...current};
      if (!next.remove(kind)) next.add(kind);
      _clearInputRuleUndo();
      _pendingMarks = next;
      _pendingAnchor = sel.extent;
      _pendingConsumedInComposing = false;
      _pendingClearAttrMarks = false;
      notifyListeners();
      return;
    }

    // 区间 toggle:支持单块与跨块文本选区。
    if (_irBuffer != null) {
      _flushIrActiveBlockInternal(deactivate: true, notify: false);
    }
    final activeSel = _selection!;
    final norm = normalizedSelection()!;
    final (from, to) = norm;
    final fromIdx = indexOfBlock(from.blockId);
    final toIdx = indexOfBlock(to.blockId);
    if (fromIdx < 0 || toIdx < 0) return;
    if (fromIdx == toIdx) {
      final block = _blocks[fromIdx];
      if (block is! TextBlock) return;
      if (documentBinding == null) sealHistory();
      final newBlocks = [..._blocks];
      newBlocks[fromIdx] = block.copyWith(
        content: block.content.toggleMarkInRange(from.offset, to.offset, kind),
      );
      _commit(
        newBlocks,
        activeSel,
        sealBeforeCommit: true,
        intent: const EditorStructureIntent('toggleMark'),
        groupWithPrevious: false,
      );
      sealHistory();
      return;
    }
    // 跨块选区:收集各文本块内的非空覆盖区间，全覆盖则移除，否则统一施加。
    final targets = <(int index, TextBlock block, int start, int end)>[];
    for (var i = fromIdx; i <= toIdx; i++) {
      final block = _blocks[i];
      if (block is! TextBlock) continue;
      final start = i == fromIdx ? from.offset.clamp(0, block.content.length) : 0;
      final end = i == toIdx
          ? to.offset.clamp(0, block.content.length)
          : block.content.length;
      if (start < end) {
        targets.add((i, block, start, end));
      }
    }
    if (targets.isEmpty) return;
    final allMarked = targets.every(
      (t) => t.$2.content.isRangeFullyMarked(t.$3, t.$4, kind),
    );
    if (documentBinding == null) sealHistory();
    final newBlocks = [..._blocks];
    for (final (idx, block, start, end) in targets) {
      newBlocks[idx] = block.copyWith(
        content: allMarked
            ? block.content.removeMark(start, end, kind)
            : block.content.applyMark(start, end, kind),
      );
    }
    _commit(
      newBlocks,
      activeSel,
      sealBeforeCommit: true,
      intent: const EditorStructureIntent('toggleMark'),
      groupWithPrevious: false,
    );
    sealHistory();
  }

  /// 移除指定区间内除 [MarkKind.link] 外的带属性行内样式（供折叠态清除格式续打使用）。
  static EditableTextContent _stripNonLinkAttrMarks(
    EditableTextContent content,
    int start,
    int end,
  ) {
    var out = content;
    for (final kind in MarkKind.values) {
      if (kind.requiresAttr && kind != MarkKind.link) {
        out = out.removeMark(start, end, kind);
      }
    }
    return out;
  }

  /// 清除行内格式：
  /// - 非折叠选区（支持单块和跨块）：清除选区覆盖范围内除 [MarkKind.link] 外的全部行内样式，
  ///   保留超链接、全部行内原子及文本内容；范围内无可清除样式时空操作且不产历史；
  /// - 折叠光标：清空当前光标处除超链接外的续打样式态，确保后续输入以纯文本打出。
  void clearFormatting() {
    final sel = _selection;
    if (sel == null) return;

    if (sel.isCollapsed) {
      final block = textBlockById(sel.extent.blockId);
      if (block == null) return;
      _clearInputRuleUndo();
      _pendingMarks = const <MarkKind>{};
      _pendingAnchor = sel.extent;
      _pendingConsumedInComposing = false;
      _pendingClearAttrMarks = true;
      _lastEditPos = null;
      notifyListeners();
      return;
    }

    if (_irBuffer != null) {
      _flushIrActiveBlockInternal(deactivate: true, notify: false);
    }
    final activeSel = _selection;
    final norm = normalizedSelection();
    if (activeSel == null || norm == null) return;
    final (from, to) = norm;
    final fromIdx = indexOfBlock(from.blockId);
    final toIdx = indexOfBlock(to.blockId);
    if (fromIdx < 0 || toIdx < 0) return;

    final newBlocks = [..._blocks];
    var changed = false;
    for (var i = fromIdx; i <= toIdx; i++) {
      final block = newBlocks[i];
      if (block is! TextBlock) continue;
      final start = i == fromIdx ? from.offset.clamp(0, block.content.length) : 0;
      final end = i == toIdx
          ? to.offset.clamp(0, block.content.length)
          : block.content.length;
      if (start >= end) continue;
      final kindsToRemove = <MarkKind>{
        for (final m in block.content.marks)
          if (m.kind != MarkKind.link && m.start < end && m.end > start) m.kind,
      };
      if (kindsToRemove.isEmpty) continue;
      var nextContent = block.content;
      for (final kind in kindsToRemove) {
        nextContent = nextContent.removeMark(start, end, kind);
      }
      if (nextContent != block.content) {
        newBlocks[i] = block.copyWith(content: nextContent);
        changed = true;
      }
    }
    if (!changed) return;

    if (documentBinding == null) sealHistory();
    _commit(
      newBlocks,
      activeSel,
      sealBeforeCommit: true,
      intent: const EditorStructureIntent('clearFormatting'),
      groupWithPrevious: false,
    );
    sealHistory();
  }

  /// 对选区施加链接(单块选区;覆盖旧链接)。折叠选区无操作 ——
  /// 视图层负责"无选区时插入 [text](url) 文本"的路径。
  void applyLink(String href) {
    if (_irBuffer != null) {
      _flushIrActiveBlockInternal(deactivate: true, notify: false);
    }
    final norm = normalizedSelection();
    if (norm == null || _selection!.isCollapsed) return;
    final (from, to) = norm;
    if (from.blockId != to.blockId) return;
    final i = indexOfBlock(from.blockId);
    if (i < 0) return;
    final block = _blocks[i];
    if (block is! TextBlock) return;
    if (documentBinding == null) sealHistory();
    final newBlocks = [..._blocks];
    newBlocks[i] = block.copyWith(
      content: block.content
          .applyMark(from.offset, to.offset, MarkKind.link,
              attr: href, isAutoLink: false),
    );
    _commit(newBlocks, _selection,
      sealBeforeCommit: true,
      intent: const EditorStructureIntent('applyLink'),
      groupWithPrevious: false,
    );
    sealHistory();
  }

  /// 将 [LinkRun] 原子展开为富文本片段，保留其全部子 marks/atoms/softBreaks，
  /// 并叠加 [host] 中覆盖 [atomOffset] 的外层非 [MarkKind.link] 样式。
  static EditableTextContent _expandLinkAtom(
    EditableTextContent host,
    int atomOffset,
    LinkRun atom,
  ) {
    var expanded = EditableTextContent.fromInlines(atom.children);
    if (expanded.text.isEmpty) return expanded;
    for (final m in host.marks) {
      if (m.kind == MarkKind.link) continue;
      if (m.start <= atomOffset && atomOffset < m.end) {
        expanded = expanded.applyMark(
          0,
          expanded.length,
          m.kind,
          attr: m.attr,
          isAutoLink: m.isAutoLink,
        );
      }
    }
    return expanded;
  }

  /// 移除选区或当前光标所在处的链接(单块)。
  ///
  /// - 折叠光标落在非自动裸链的 [MarkKind.link] 内时整链移除（光标留在原位）；
  ///   裸自动链在折叠态不拆链；
  /// - 折叠光标紧邻或选区包含 [LinkRun] 原子时，通过
  ///   [EditableTextContent.fromInlines] 展开保留子 marks/atoms/softBreaks 并
  ///   继承外层非链接 marks，非折叠选区同步调整为覆盖展开后的完整范围（保持方向）。
  void removeLink() {
    if (_irBuffer != null) {
      _flushIrActiveBlockInternal(deactivate: true, notify: false);
    }
    final sel = _selection;
    final norm = normalizedSelection();
    if (sel == null || norm == null) return;
    final (from, to) = norm;
    if (from.blockId != to.blockId) return;
    final i = indexOfBlock(from.blockId);
    if (i < 0) return;
    final block = _blocks[i];
    if (block is! TextBlock) return;

    if (sel.isCollapsed) {
      final pos = from.offset.clamp(0, block.content.length);
      final probe = block.content.text.isEmpty ? -1 : (pos > 0 ? pos - 1 : 0);
      MarkSpan? targetLink;
      if (probe >= 0) {
        for (final m in block.content.marks) {
          if (m.kind == MarkKind.link && m.start <= probe && probe < m.end) {
            targetLink = m;
            break;
          }
        }
      }
      if (targetLink != null) {
        if (block.content.isBareLink(targetLink)) return;
        if (documentBinding == null) sealHistory();
        final newBlocks = [..._blocks];
        newBlocks[i] = block.copyWith(
          content: block.content.removeMark(
            targetLink.start,
            targetLink.end,
            MarkKind.link,
          ),
        );
        _commit(
          newBlocks,
          sel,
          sealBeforeCommit: true,
          intent: const EditorStructureIntent('removeLink'),
          groupWithPrevious: false,
        );
        sealHistory();
        return;
      }
      int? atomOffset;
      if (pos > 0 && block.content.atoms[pos - 1] is LinkRun) {
        atomOffset = pos - 1;
      } else if (block.content.atoms[pos] is LinkRun) {
        atomOffset = pos;
      }
      if (atomOffset == null) return;
      final atom = block.content.atoms[atomOffset] as LinkRun;
      final expanded = _expandLinkAtom(block.content, atomOffset, atom);
      final newContent = _spliceContent(
        block.content.delete(atomOffset, atomOffset + 1),
        atomOffset,
        expanded,
      );
      final nextCaret =
          pos > atomOffset ? atomOffset + expanded.length : atomOffset;
      if (documentBinding == null) sealHistory();
      final newBlocks = [..._blocks];
      newBlocks[i] = block.copyWith(content: newContent);
      _commit(
        newBlocks,
        EditorSelection.collapsed(
          EditorPosition(blockId: from.blockId, offset: nextCaret),
        ),
        sealBeforeCommit: true,
        intent: const EditorStructureIntent('removeLink'),
        groupWithPrevious: false,
      );
      sealHistory();
      return;
    }

    if (documentBinding == null) sealHistory();
    var content = block.content;
    final linkAtomOffsets = [
      for (final e in content.atoms.entries)
        if (e.key >= from.offset && e.key < to.offset && e.value is LinkRun)
          e.key,
    ]..sort((a, b) => b.compareTo(a));
    var delta = 0;
    for (final atomOff in linkAtomOffsets) {
      final atom = content.atoms[atomOff] as LinkRun;
      final expanded = _expandLinkAtom(content, atomOff, atom);
      content = _spliceContent(
        content.delete(atomOff, atomOff + 1),
        atomOff,
        expanded,
      );
      delta += expanded.length - 1;
    }
    final nextEnd = (to.offset + delta).clamp(from.offset, content.length);
    content = content.removeMark(from.offset, nextEnd, MarkKind.link);
    final isReversed = sel.base.offset > sel.extent.offset;
    final nextSel = delta == 0
        ? sel
        : EditorSelection(
            base: EditorPosition(
              blockId: from.blockId,
              offset: isReversed ? nextEnd : from.offset,
            ),
            extent: EditorPosition(
              blockId: from.blockId,
              offset: isReversed ? from.offset : nextEnd,
            ),
          );
    final newBlocks = [..._blocks];
    newBlocks[i] = block.copyWith(content: content);
    _commit(newBlocks, nextSel,
      sealBeforeCommit: true,
      intent: const EditorStructureIntent('removeLink'),
      groupWithPrevious: false,
    );
    sealHistory();
  }

  /// 物化事务:把 [mark] 从样式区间还原为**真实字面文本**(投影显形的
  /// 反向操作)。mark 摘除,mark.start 前插开定界符、mark.end 后插闭
  /// 定界符(与序列化 [markOpeningDelimiter]/[markClosingDelimiter]
  /// 单一真相),文本变成普通可编辑内容 —— 用户改完字面(`**`→`*`)
  /// 由 input rules 重新识别折叠。
  ///
  /// - 单次 _commit = 独立 undo 步(undo 一步整体回滚:mark 回来、
  ///   字面消失、光标还原);
  /// - 只物化目标 mark:其余 marks/atoms 经 [EditableTextContent.insert]
  ///   的区间调整语义平移(跨插入点的区间拉伸、其后的整体右移),
  ///   先插闭定界符再插开(先尾后头,避免偏移平移);
  /// - [mark] 必须是 content.marks 里现存的区间(displaced/陈旧 span
  ///   无操作);
  /// - **边界(本阶段不做)**:link 的 href 原位编辑走物化后的字面
  ///   `](href)` 修改;原子(图片/emoji/date chip)不参与物化 ——
  ///   它们没有"字面定界符"形态,序列化时整体重写。
  void materializeMarkAt(String blockId, MarkSpan mark, {int? caretOffset}) {
    if (_irBuffer != null) {
      _flushIrActiveBlockInternal(deactivate: true, notify: false);
    }
    final i = indexOfBlock(blockId);
    if (i < 0) return;
    final block = _blocks[i];
    if (block is! TextBlock) return;
    final content = block.content;
    if (!content.marks.contains(mark)) return;
    final opening = markOpeningDelimiter(mark);
    final closing = markClosingDelimiter(mark);
    if (opening.isEmpty && closing.isEmpty) return; // 覆盖不了的 kind
    if (documentBinding == null) sealHistory();
    // 摘掉目标 mark(其余 marks/atoms 原样),再插字面定界符
    var next = EditableTextContent(
      text: content.text,
      marks: [
        for (final m in content.marks)
          if (m != mark) m,
      ],
      atoms: content.atoms,
      softBreaks: content.softBreaks,
    );
    next = next.insert(mark.end, closing);
    next = next.insert(mark.start, opening);
    // 光标:显式指定(如点击进入 link 字面 —— 落在点击处对应的字面
    // 坐标)或默认闭定界符末尾(mark.end 退格物化的自然落点:再退格 =
    // 删字面字符,行为连贯)。
    final caret = caretOffset?.clamp(0, next.length) ??
        mark.end + opening.length + closing.length;
    final newBlocks = [..._blocks];
    newBlocks[i] = block.copyWith(content: next);
    _commit(
      newBlocks,
      EditorSelection.collapsed(
        EditorPosition(blockId: blockId, offset: caret),
      ),
      sealBeforeCommit: true,
      intent: const EditorStructureIntent('materializeMarkAt'),
      groupWithPrevious: false,
    );
    sealHistory();
  }

  // -----------------------------------------------------------------
  // 块命令
  // -----------------------------------------------------------------

  /// 选区(或光标)覆盖的 TextBlock 下标区间;无选区返回 null。
  (int, int)? _selectedTextBlockRange() {
    final norm = normalizedSelection();
    if (norm == null) return null;
    final fi = indexOfBlock(norm.$1.blockId);
    final ti = indexOfBlock(norm.$2.blockId);
    if (fi < 0 || ti < 0) return null;
    return (fi, ti);
  }

  void _updateBlockAttrs(int index, TextBlock updated) {
    if (_irBuffer != null) {
      _flushIrActiveBlockInternal(deactivate: true, notify: false);
    }
    if (documentBinding == null) sealHistory();
    final newBlocks = [..._blocks];
    newBlocks[index] = updated;
    _commit(newBlocks, _selection,
      sealBeforeCommit: true,
      intent: const EditorStructureIntent('_updateBlockAttrs'),
      groupWithPrevious: false,
    );
    if (_mode == EditorMode.ir) {
      _activateIrBufferForCurrentCollapsedSelection(notify: false);
    }
    sealHistory();
  }

  /// 将 [index] 处列表项降级一层（`depth == 0` 时退回段落），
  /// 并同步将其下方紧随的同容器连续子项（`depth > origDepth`）整体提升一层，
  /// 防止父项降级/退出后子项悬空或跳级。
  void _demoteListItemWithSubtree(int index) {
    if (_irBuffer != null) {
      _flushIrActiveBlockInternal(deactivate: true, notify: false);
    }
    if (index < 0 || index >= _blocks.length) return;
    final raw = _blocks[index];
    if (raw is! TextBlock || !raw.isListItem) return;
    if (documentBinding == null) sealHistory();
    final origDepth = raw.depth;
    final newBlocks = [..._blocks];
    newBlocks[index] =
        origDepth > 0 ? raw.copyWith(depth: origDepth - 1) : raw.asParagraph();
    for (var k = index + 1; k < newBlocks.length; k++) {
      final b = newBlocks[k];
      if (b is! TextBlock ||
          !b.isListItem ||
          !listEquals(b.containers, raw.containers) ||
          b.depth <= origDepth) {
        break;
      }
      newBlocks[k] = b.copyWith(depth: b.depth - 1);
    }
    _commit(
      newBlocks,
      _selection,
      sealBeforeCommit: true,
      intent: const EditorStructureIntent('_updateBlockAttrs'),
      groupWithPrevious: false,
    );
    if (_mode == EditorMode.ir) {
      _activateIrBufferForCurrentCollapsedSelection(notify: false);
    }
    sealHistory();
  }

  /// 批量改写选区覆盖的文本块(结构命令共用)。
  void _mapSelectedTextBlocks(TextBlock Function(TextBlock) f) {
    if (_irBuffer != null) {
      _flushIrActiveBlockInternal(deactivate: true, notify: false);
    }
    final range = _selectedTextBlockRange();
    if (range == null) return;
    if (documentBinding == null) sealHistory();
    final newBlocks = [..._blocks];
    var changed = false;
    for (var i = range.$1; i <= range.$2; i++) {
      final b = newBlocks[i];
      if (b is TextBlock) {
        final nb = f(b);
        if (nb != b) {
          newBlocks[i] = nb;
          changed = true;
        }
      }
    }
    if (!changed) return;
    _commit(newBlocks, _selection,
      sealBeforeCommit: true,
      intent: const EditorStructureIntent('_mapSelectedTextBlocks'),
      groupWithPrevious: false,
    );
    if (_mode == EditorMode.ir) {
      _activateIrBufferForCurrentCollapsedSelection(notify: false);
    }
    sealHistory();
  }

  /// 若选区落在单个含软换行 `\n` 的文本块内、且覆盖的逻辑行严格小于整块，
  /// 则先按逻辑行边界拆分该块（移除分隔 `\n`），使后续块级命令仅作用于当前行。
  /// 必须在 [runAtomicEdit] 内调用。
  void _isolateSelectedSoftLines() {
    if (_irBuffer != null) {
      _flushIrActiveBlockInternal(deactivate: true, notify: false);
    }
    final sel = _selection;
    if (sel == null || !sel.isSingleBlock) return;
    final norm = normalizedSelection();
    if (norm == null) return;
    final block = textBlockById(norm.$1.blockId);
    if (block == null) return;
    final text = block.content.text;
    if (!text.contains('\n')) return;
    final from = norm.$1.offset.clamp(0, text.length);
    final to = norm.$2.offset.clamp(0, text.length);
    final lineStart = from == 0 ? 0 : text.lastIndexOf('\n', from - 1) + 1;
    final nlAfter = text.indexOf('\n', to);
    final lineEnd = nlAfter < 0 ? text.length : nlAfter;
    if (lineStart == 0 && lineEnd == text.length) return;

    final reversed = sel.base.offset > sel.extent.offset;
    final targetBlockId = block.id;

    // 1. 先切开当前行之后的软行（使用纯拆块，不触发空列表项/容器误退壳）
    if (lineEnd < text.length) {
      final idx = indexOfBlock(targetBlockId);
      final cur = _blocks[idx] as TextBlock;
      final nextBlocks = [..._blocks];
      nextBlocks[idx] = cur.copyWith(
        content: cur.content.delete(lineEnd, lineEnd + 1),
      );
      _commit(
        nextBlocks,
        EditorSelection.collapsed(
          EditorPosition(blockId: targetBlockId, offset: lineEnd),
        ),
        sealBeforeCommit: true,
        intent: const EditorStructureIntent('deleteForward'),
        groupWithPrevious: false,
      );
      _splitTextBlockRaw(targetBlockId, lineEnd);
    }

    // 2. 再切开当前行之前的软行，使目标行成为独立新块
    var activeBlockId = targetBlockId;
    if (lineStart > 0) {
      final idx = indexOfBlock(targetBlockId);
      final cur = _blocks[idx] as TextBlock;
      final nextBlocks = [..._blocks];
      nextBlocks[idx] = cur.copyWith(
        content: cur.content.delete(lineStart - 1, lineStart),
      );
      _commit(
        nextBlocks,
        EditorSelection.collapsed(
          EditorPosition(blockId: targetBlockId, offset: lineStart - 1),
        ),
        sealBeforeCommit: true,
        intent: const EditorStructureIntent('backspace'),
        groupWithPrevious: false,
      );
      activeBlockId =
          _splitTextBlockRaw(targetBlockId, lineStart - 1) ?? targetBlockId;
    }

    // 3. 将选区平移到目标块内
    final relFrom = from - lineStart;
    final relTo = to - lineStart;
    _selection = EditorSelection(
      base: EditorPosition(
        blockId: activeBlockId,
        offset: reversed ? relTo : relFrom,
      ),
      extent: EditorPosition(
        blockId: activeBlockId,
        offset: reversed ? relFrom : relTo,
      ),
    );
  }

  /// 设置标题级别;null = 回段落。软换行段内仅作用于光标/选区覆盖的逻辑行；
  /// 若目标块已全为目标类型则直接早退，避免无意义的软行拆分与空历史步。
  void setHeading(int? level) => runAtomicEdit(() {
        final preRange = _selectedTextBlockRange();
        if (preRange == null) return;
        final preBlocks = _blocks
            .sublist(preRange.$1, preRange.$2 + 1)
            .whereType<TextBlock>()
            .toList();
        if (preBlocks.isEmpty) return;
        final alreadyTarget = level == null
            ? preBlocks.every((b) => b.isParagraph)
            : preBlocks.every((b) => b.isHeading && b.headingLevel == level);
        if (alreadyTarget) return;
        _isolateSelectedSoftLines();
        _mapSelectedTextBlocks(
          (b) => level == null ? b.asParagraph() : b.asHeading(level),
        );
      });

  /// toggle 标题:选区全为该级 heading → 回段落;否则设为该级。
  void toggleHeading(int level) => runAtomicEdit(() {
        _isolateSelectedSoftLines();
        final range = _selectedTextBlockRange();
        if (range == null) return;
        final all = _blocks
            .sublist(range.$1, range.$2 + 1)
            .whereType<TextBlock>()
            .toList();
        if (all.isEmpty) return;
        final isAll =
            all.every((b) => b.isHeading && b.headingLevel == level);
        _mapSelectedTextBlocks(
          (b) => isAll ? b.asParagraph() : b.asHeading(level),
        );
      });

  /// toggle 列表:选区全为同类列表 → 还原段落（并提升紧随子项防悬空）;
  /// 否则统一转为该类列表（保留已有列表项嵌套深度 depth）。
  void toggleList({required bool ordered}) => runAtomicEdit(() {
        _isolateSelectedSoftLines();
        final range = _selectedTextBlockRange();
        if (range == null) return;
        final all = _blocks
            .sublist(range.$1, range.$2 + 1)
            .whereType<TextBlock>()
            .toList();
        if (all.isEmpty) return;
        final isAll = all.every((b) => b.isListItem && b.ordered == ordered);
        if (!isAll) {
          _mapSelectedTextBlocks(
            (b) => b.isListItem
                ? b.asListItem(
                    ordered: ordered,
                    depth: b.depth,
                    listStart: b.ordered == ordered ? b.listStart : 1,
                  )
                : b.asListItem(ordered: ordered),
          );
          return;
        }
        if (documentBinding == null) sealHistory();
        final newBlocks = [..._blocks];
        List<ContainerFrame>? lastExitedContainers;
        var changed = false;
        for (var i = range.$1; i <= range.$2; i++) {
          final b = newBlocks[i];
          if (b is TextBlock) {
            final nb = b.asParagraph();
            if (nb != b) {
              newBlocks[i] = nb;
              changed = true;
            }
            lastExitedContainers = b.containers;
          }
        }
        // 若选区之后紧随同容器深层子项，按首项深度整体归零防悬空。
        if (lastExitedContainers != null && range.$2 + 1 < newBlocks.length) {
          final firstAfter = newBlocks[range.$2 + 1];
          if (firstAfter is TextBlock &&
              firstAfter.isListItem &&
              listEquals(firstAfter.containers, lastExitedContainers) &&
              firstAfter.depth > 0) {
            final shift = firstAfter.depth;
            var prevDepth = -1;
            for (var k = range.$2 + 1; k < newBlocks.length; k++) {
              final b = newBlocks[k];
              if (b is! TextBlock ||
                  !b.isListItem ||
                  !listEquals(b.containers, lastExitedContainers) ||
                  b.depth == 0) {
                break;
              }
              var nextDepth = math.max(0, b.depth - shift);
              if (prevDepth >= 0 && nextDepth > prevDepth + 1) {
                nextDepth = prevDepth + 1;
              }
              if (nextDepth != b.depth) {
                newBlocks[k] = b.copyWith(depth: nextDepth);
                changed = true;
              }
              prevDepth = nextDepth;
            }
          }
        }
        if (!changed) return;
        _commit(
          newBlocks,
          _selection,
          sealBeforeCommit: true,
          intent: const EditorStructureIntent('_mapSelectedTextBlocks'),
          groupWithPrevious: false,
        );
        if (_mode == EditorMode.ir) {
          _activateIrBufferForCurrentCollapsedSelection(notify: false);
        }
        sealHistory();
      });

  /// 列表项缩进(Tab)。上限 = 前一同容器相邻 listItem.depth + 1（禁止跨容器挂接）。
  void indentListItem() {
    final sel = _selection;
    if (sel == null || !sel.isCollapsed) return;
    final i = indexOfBlock(sel.extent.blockId);
    if (i < 0) return;
    final block = _blocks[i];
    if (block is! TextBlock || !block.isListItem) return;
    final prev = i > 0 ? _blocks[i - 1] : null;
    final maxDepth = prev is TextBlock &&
            prev.isListItem &&
            listEquals(prev.containers, block.containers)
        ? prev.depth + 1
        : 0;
    if (block.depth >= maxDepth) return;
    _updateBlockAttrs(i, block.copyWith(depth: block.depth + 1));
  }

  /// 列表项反缩进(Shift+Tab):depth>0 减层;0 → 退出列表，并同步提升紧随子项。
  void outdentListItem() {
    final sel = _selection;
    if (sel == null || !sel.isCollapsed) return;
    final i = indexOfBlock(sel.extent.blockId);
    if (i < 0) return;
    final block = _blocks[i];
    if (block is! TextBlock || !block.isListItem) return;
    _demoteListItemWithSubtree(i);
  }

  /// toggle 引用:选区覆盖块全在引用内 → 弹出最外层 Quote;否则包一层。
  void toggleQuote() => runAtomicEdit(() {
        _isolateSelectedSoftLines();
        final range = _selectedTextBlockRange();
        if (range == null) return;
        final all = _blocks
            .sublist(range.$1, range.$2 + 1)
            .whereType<TextBlock>()
            .toList();
        if (all.isEmpty) return;
        final isAll = all.every((b) => b.containers.any((f) => f is QuoteFrame));
        // 包层:选区覆盖块共享**同一个**新帧(一个引用包全部)
        final newFrame = QuoteFrame(groupId: nextFrameGroupId());
        _mapSelectedTextBlocks((b) {
          if (isAll) {
            // 弹出最内层的 QuoteFrame(保留其他容器)
            final idx = b.containers.lastIndexWhere((f) => f is QuoteFrame);
            if (idx < 0) return b;
            final next = [...b.containers]..removeAt(idx);
            return b.copyWith(containers: next);
          }
          // 外面再包一层引用(栈头插入 —— 语义上新引用包住现有容器)
          return b.copyWith(
            containers: [newFrame, ...b.containers],
          );
        });
      });

  /// 对选区覆盖块统一包一层容器(工具栏/插入菜单:spoiler/details/
  /// callout 可进入化)。包在最外层。
  void wrapInContainer(ContainerFrame frame) => runAtomicEdit(() {
        _isolateSelectedSoftLines();
        _mapSelectedTextBlocks(
          (b) => b.copyWith(containers: [frame, ...b.containers]),
        );
      });

  /// 替换 [groupId] 容器帧为 [newFrame](壳标题原位编辑:改
  /// details summary / callout title)。同时更新 [TextBlock] 与 [IslandBlock]；
  /// 传入 [anchorBlockId] 时仅更新包含该块的连续容器 run。undo 一步。
  void updateContainerFrame(
    String groupId,
    ContainerFrame newFrame, {
    String? anchorBlockId,
  }) {
    assert(newFrame.groupId == groupId, '保持 groupId 才能不破坏分组');
    if (_irBuffer != null && _irBuffer!.dirty) {
      _flushIrActiveBlockInternal(deactivate: false, notify: false);
    }
    if (documentBinding == null) sealHistory();
    final newBlocks = <EditorBlock>[..._blocks];
    var start = 0;
    var end = newBlocks.length - 1;
    if (anchorBlockId != null) {
      final anchorIdx = indexOfBlock(anchorBlockId);
      if (anchorIdx < 0) return;
      if (!newBlocks[anchorIdx].containers.any((f) => f.groupId == groupId)) {
        return;
      }
      start = anchorIdx;
      while (start > 0 &&
          newBlocks[start - 1].containers.any((f) => f.groupId == groupId)) {
        start--;
      }
      end = anchorIdx;
      while (end + 1 < newBlocks.length &&
          newBlocks[end + 1].containers.any((f) => f.groupId == groupId)) {
        end++;
      }
    }
    var changed = false;
    for (var i = start; i <= end; i++) {
      final b = newBlocks[i];
      final idx = b.containers.indexWhere((f) => f.groupId == groupId);
      if (idx < 0) continue;
      final next = [...b.containers];
      next[idx] = newFrame;
      newBlocks[i] = switch (b) {
        final TextBlock tb => tb.copyWith(containers: next),
        final IslandBlock ib => ib.copyWith(containers: next),
      };
      changed = true;
    }
    if (!changed) return;
    _commit(newBlocks, _selection,
      sealBeforeCommit: true,
      intent: const EditorStructureIntent('updateContainerFrame'),
      groupWithPrevious: false,
    );
    sealHistory();
  }

  // -----------------------------------------------------------------
  // input rules(markdown 快捷语法,input_rules.dart 调用)
  // -----------------------------------------------------------------

  static final RegExp _unsafeUrlControlRe = RegExp(r'[\x00-\x20]');
  static final RegExp _urlSchemePrefixRe = RegExp(r'^([a-zA-Z][a-zA-Z0-9+.-]*):');
  static final RegExp _pasteSingleUrlRe = RegExp(
    r'^(https?://[^\s<>]+|mailto:[^\s<>@]+@[^\s<>@]+\.[^\s<>@]+)$',
    caseSensitive: false,
  );
  static final RegExp _autoHttpUrlRe = RegExp(
    r'^https?://[^\s<>]+$',
    caseSensitive: false,
  );
  static final RegExp _autoWwwUrlRe = RegExp(
    r'^www\.[a-zA-Z0-9-]+(?:\.[a-zA-Z0-9-]+)+(?:/[^\s<>]*)?$',
    caseSensitive: false,
  );
  static final RegExp _autoEmailRe = RegExp(
    r'^[a-zA-Z0-9.!#$%&*+/=?^_`{|}~-]+@[a-zA-Z0-9-]+(?:\.[a-zA-Z0-9-]+)+$',
  );
  static const Set<String> _autoLinkLeadingWrappers = {
    '(', '（', '「', '『', '【', '《', '"', "'",
  };
  static const Set<String> _autoLinkTrailingPunct = {
    '.', ',', ';', ':', '!', '?', '"', "'", ')', ']', '>',
    '」', '』', '）', '】', '》', '、', '。', '，', '；', '：', '！', '？',
  };

  static bool _isSafeLinkHref(String href, {bool allowRelative = true}) {
    if (href.isEmpty || _unsafeUrlControlRe.hasMatch(href)) return false;
    final m = _urlSchemePrefixRe.firstMatch(href);
    if (m == null) return allowRelative;
    final scheme = m.group(1)!.toLowerCase();
    return scheme == 'http' ||
        scheme == 'https' ||
        scheme == 'mailto' ||
        (allowRelative && scheme == 'upload');
  }

  /// 块级规则应用:删标记字符 + [transform] 换块属性,光标落到内容起点。
  /// 独立 undo 步(undo 回到字面文本)。
  ///
  /// [lineStart]:标记所在**软行**的行首偏移(input_rules 计算)。
  /// 当所在块含多个软行时，同时隔离当前软行**之前与之后**的软行（三段隔离），
  /// 避免后续软行被连带转换成标题/列表/引用/分隔线。
  void applyBlockInputRule(
    String blockId, {
    required int markerLength,
    int lineStart = 0,
    required TextBlock Function(TextBlock) transform,
    bool recordInputRuleUndo = true,
  }) {
    if (!_atomicEditActive) {
      return runAtomicEdit(
        () => applyBlockInputRule(
          blockId,
          markerLength: markerLength,
          lineStart: lineStart,
          transform: transform,
          recordInputRuleUndo: recordInputRuleUndo,
        ),
      );
    }
    if (_irBuffer != null) {
      _flushIrActiveBlockInternal(deactivate: true, notify: false);
    }
    final i = indexOfBlock(blockId);
    if (i < 0) return;
    final block = _blocks[i];
    if (block is! TextBlock) return;
    final beforeEntry = _currentHistoryEntry;
    final revBefore = _docRevision;
    final text = block.content.text;
    final safeLineStart = lineStart.clamp(0, text.length);
    final nlAfter = text.indexOf('\n', safeLineStart);
    final lineEnd = nlAfter < 0 ? text.length : nlAfter;

    // 1. 先切开当前软行之后的软行（避免后续软行被块级转换连坐）
    if (lineEnd < text.length) {
      final idx = indexOfBlock(blockId);
      final cur = _blocks[idx] as TextBlock;
      final nextBlocks = [..._blocks];
      nextBlocks[idx] = cur.copyWith(
        content: cur.content.delete(lineEnd, lineEnd + 1),
      );
      _commit(
        nextBlocks,
        EditorSelection.collapsed(
          EditorPosition(blockId: blockId, offset: lineEnd),
        ),
        sealBeforeCommit: true,
        intent: const EditorStructureIntent('deleteForward'),
        groupWithPrevious: false,
      );
      _splitTextBlockRaw(blockId, lineEnd);
    }

    // 2. 再切开当前软行之前的软行
    var targetId = blockId;
    if (safeLineStart > 0) {
      final idx = indexOfBlock(blockId);
      final cur = _blocks[idx] as TextBlock;
      final nextBlocks = [..._blocks];
      nextBlocks[idx] = cur.copyWith(
        content: cur.content.delete(safeLineStart - 1, safeLineStart),
      );
      _commit(
        nextBlocks,
        EditorSelection.collapsed(
          EditorPosition(blockId: blockId, offset: safeLineStart - 1),
        ),
        sealBeforeCommit: true,
        intent: const EditorStructureIntent('backspace'),
        groupWithPrevious: false,
      );
      targetId =
          _splitTextBlockRaw(blockId, safeLineStart - 1) ?? blockId;
    }

    // 3. 在隔离后的目标块中删除行首标记并应用块级转换
    final targetIdx = indexOfBlock(targetId);
    if (targetIdx < 0) return;
    final target = _blocks[targetIdx] as TextBlock;
    final len = markerLength.clamp(0, target.content.length);
    final newBlocks = [..._blocks];
    newBlocks[targetIdx] = transform(
      target.copyWith(content: target.content.delete(0, len)),
    );
    _commit(
      newBlocks,
      EditorSelection.collapsed(EditorPosition(blockId: targetId, offset: 0)),
      sealBeforeCommit: true,
      intent: const EditorStructureIntent('applyBlockInputRule'),
      groupWithPrevious: false,
    );
    if (_mode == EditorMode.ir) {
      _activateIrBufferForCurrentCollapsedSelection(notify: false);
    }
    sealHistory();
    if (recordInputRuleUndo) {
      _recordInputRuleUndo(before: beforeEntry, revisionBefore: revBefore);
    }
  }

  /// 行内规则应用:`[matchStart, matchStart+delim+content+delim)` 区间,
  /// 删两侧定界符、对内容施加 [kind],光标落内容尾。独立 undo 步。
  /// `![alt](src)` input rule:整段字面换成图片原子。
  void applyImageInputRule(
    String blockId, {
    required int start,
    required int end,
    required InlineNode image,
  }) {
    if (_irBuffer != null) {
      _flushIrActiveBlockInternal(deactivate: true, notify: false);
    }
    final i = indexOfBlock(blockId);
    if (i < 0) return;
    final block = _blocks[i];
    if (block is! TextBlock) return;
    if (end > block.content.length) return;
    final beforeEntry = _currentHistoryEntry;
    final revBefore = _docRevision;
    final content = block.content.delete(start, end).insertAtom(start, image);
    final newBlocks = [..._blocks];
    newBlocks[i] = block.copyWith(content: content);
    _commit(
      newBlocks,
      EditorSelection.collapsed(
        EditorPosition(blockId: blockId, offset: start + 1),
      ),
      intent: const EditorStructureIntent('applyImageInputRule'),
      groupWithPrevious: false,
    );
    if (_mode == EditorMode.ir) {
      _activateIrBufferForCurrentCollapsedSelection(notify: false);
    }
    _recordInputRuleUndo(before: beforeEntry, revisionBefore: revBefore);
  }

  /// `[文字](href)` / `[文字](href "title")` input rule:
  /// - 无 title 时保留锚文本与既有内外样式,仅删除定界符并施加 link mark；
  /// - 带 title 时在原子事务内删除字面区间并经 [insertAtom] 插入带
  ///   `editorLinkTitle` 的 [LinkRun]，保证单步 undo 与语义层无损保存。
  void applyLinkInputRule(
    String blockId, {
    required int start,
    required int end,
    required String label,
    required String href,
    String? title,
  }) {
    if (!_isSafeLinkHref(href)) return;
    if (_irBuffer != null) {
      _flushIrActiveBlockInternal(deactivate: true, notify: false);
    }
    final i = indexOfBlock(blockId);
    if (i < 0) return;
    final block = _blocks[i];
    if (block is! TextBlock) return;
    final labelStart = start + 1;
    final labelEnd = labelStart + label.length;
    if (start < 0 || end > block.content.length || labelEnd > end) return;
    bool hasInlineCodeOverlap(int rangeStart, int rangeEnd) {
      if (rangeStart >= rangeEnd) return false;
      return block.content.marks.any(
        (m) =>
            m.kind == MarkKind.inlineCode &&
            m.start < rangeEnd &&
            m.end > rangeStart,
      );
    }
    if (hasInlineCodeOverlap(start, labelStart) ||
        hasInlineCodeOverlap(labelEnd, end)) {
      return;
    }
    final matchesSyntax = block.content.text[start] == '[' &&
        block.content.text.substring(labelStart, labelEnd) == label;

    if (title != null) {
      final children = matchesSyntax
          ? block.content.slice(labelStart, labelEnd).toInlines()
          : <InlineNode>[TextRun(label)];
      runAtomicEdit(() {
        final idx = indexOfBlock(blockId);
        if (idx < 0) return;
        final beforeEntry = _currentHistoryEntry;
        final revBefore = _docRevision;
        final cur = _blocks[idx] as TextBlock;
        final nextBlocks = [..._blocks];
        nextBlocks[idx] = cur.copyWith(content: cur.content.delete(start, end));
        _commit(
          nextBlocks,
          EditorSelection.collapsed(
            EditorPosition(blockId: blockId, offset: start),
          ),
          sealBeforeCommit: true,
          intent: const EditorStructureIntent('deleteSelection'),
          groupWithPrevious: false,
        );
        insertAtom(LinkRun(
          href: href,
          children: children.isEmpty ? [TextRun(label)] : children,
          editorLinkTitle: title,
          editorLinkSource: (isAutoLink: false),
        ));
        _recordInputRuleUndo(before: beforeEntry, revisionBefore: revBefore);
      });
      return;
    }

    final beforeEntry = _currentHistoryEntry;
    final revBefore = _docRevision;
    final content = (matchesSyntax
            ? block.content
                .delete(labelEnd, end)
                .delete(start, labelStart)
            : block.content.delete(start, end).insert(start, label))
        .applyMark(start, start + label.length, MarkKind.link,
            attr: href, isAutoLink: false);
    final newBlocks = [..._blocks];
    newBlocks[i] = block.copyWith(content: content);
    _commit(
      newBlocks,
      EditorSelection.collapsed(
        EditorPosition(blockId: blockId, offset: start + label.length),
      ),
      intent: const EditorStructureIntent('applyLinkInputRule'),
      groupWithPrevious: false,
    );
    if (_mode == EditorMode.ir) {
      _activateIrBufferForCurrentCollapsedSelection(notify: false);
    }
    sealHistory();
    _recordInputRuleUndo(before: beforeEntry, revisionBefore: revBefore);
  }

  /// `<https://...>` / `<user@example.com>` 尖括号自动链接 input rule：
  /// 校验安全协议与非代码区后，在原子事务内先删字面再经 [insertAtom]
  /// 写入 `editorAngleLink: true` 的 [LinkRun]，同时兼容无绑定与语义绑定。
  void applyAngleAutolinkInputRule(
    String blockId, {
    required int start,
    required int end,
    required String display,
    required String href,
  }) {
    if (display.isEmpty || !_isSafeLinkHref(href, allowRelative: false)) return;
    if (_irBuffer != null) {
      _flushIrActiveBlockInternal(deactivate: true, notify: false);
    }
    final i = indexOfBlock(blockId);
    if (i < 0) return;
    final block = _blocks[i];
    if (block is! TextBlock) return;
    if (start < 0 || end > block.content.length || start >= end) return;
    final overlapsCode = block.content.marks.any(
      (m) => m.kind == MarkKind.inlineCode && m.start < end && m.end > start,
    );
    if (overlapsCode) return;
    runAtomicEdit(() {
      final idx = indexOfBlock(blockId);
      if (idx < 0) return;
      final beforeEntry = _currentHistoryEntry;
      final revBefore = _docRevision;
      final cur = _blocks[idx] as TextBlock;
      final nextBlocks = [..._blocks];
      nextBlocks[idx] = cur.copyWith(content: cur.content.delete(start, end));
      _commit(
        nextBlocks,
        EditorSelection.collapsed(
          EditorPosition(blockId: blockId, offset: start),
        ),
        sealBeforeCommit: true,
        intent: const EditorStructureIntent('deleteSelection'),
        groupWithPrevious: false,
      );
      insertAtom(LinkRun(
        href: href,
        children: [TextRun(display)],
        editorAngleLink: true,
        editorLinkSource: (isAutoLink: false),
      ));
      if (_mode == EditorMode.ir) {
        _activateIrBufferForCurrentCollapsedSelection(notify: false);
      }
      _recordInputRuleUndo(before: beforeEntry, revisionBefore: revBefore);
    });
  }

  /// 扫描 [blockId] 中 [boundaryOffset] 之前的当前词，若为安全裸 URL / 邮箱
  /// 则施加 `isAutoLink: true` 的 [MarkKind.link] 并提交。未命中返回 false。
  bool applyAutoLinkifyBeforeOffset(String blockId, int boundaryOffset) {
    if (_irBuffer != null && _irBuffer!.dirty) {
      _flushIrActiveBlockInternal(deactivate: false, notify: false);
    }
    final i = indexOfBlock(blockId);
    if (i < 0) return false;
    final block = _blocks[i];
    if (block is! TextBlock) return false;
    final text = block.content.text;
    if (boundaryOffset <= 0 || boundaryOffset > text.length) return false;

    bool isDelimiter(int cu) =>
        cu == 0x20 ||
        cu == 0x09 ||
        cu == 0x0A ||
        cu == 0x0D ||
        cu == 0x3000 ||
        cu == 0xFFFC;

    var tokenStart = boundaryOffset;
    while (tokenStart > 0 && !isDelimiter(text.codeUnitAt(tokenStart - 1))) {
      tokenStart--;
    }
    if (tokenStart >= boundaryOffset) return false;

    var linkStart = tokenStart;
    while (linkStart < boundaryOffset &&
        _autoLinkLeadingWrappers.contains(text[linkStart])) {
      // 跳过括号前确认不是 Markdown `[label](url)` 形态
      if (text[linkStart] == '(' &&
          linkStart > 0 &&
          text[linkStart - 1] == ']') {
        return false;
      }
      linkStart++;
    }
    if (linkStart > 0) {
      final prevChar = text[linkStart - 1];
      if (prevChar == '`' || prevChar == '<') return false;
      if (prevChar == '(' && linkStart >= 2 && text[linkStart - 2] == ']') {
        return false;
      }
    }

    var linkEnd = boundaryOffset;
    while (linkEnd > linkStart) {
      final tail = text[linkEnd - 1];
      if (!_autoLinkTrailingPunct.contains(tail)) break;
      if (tail == ')') {
        final slice = text.substring(linkStart, linkEnd);
        final opens = '('.allMatches(slice).length;
        final closes = ')'.allMatches(slice).length;
        if (closes <= opens) break;
      }
      linkEnd--;
    }
    if (linkEnd <= linkStart) return false;

    for (final atomOffset in block.content.atoms.keys) {
      if (atomOffset >= linkStart && atomOffset < linkEnd) return false;
    }
    final overlapsProtected = block.content.marks.any(
      (m) =>
          (m.kind == MarkKind.inlineCode || m.kind == MarkKind.link) &&
          m.start < linkEnd &&
          m.end > linkStart,
    );
    if (overlapsProtected) return false;

    final candidate = text.substring(linkStart, linkEnd);
    String? href;
    if (_autoHttpUrlRe.hasMatch(candidate)) {
      final uri = Uri.tryParse(candidate);
      if (uri != null &&
          uri.host.isNotEmpty &&
          (uri.host.contains('.') || uri.host.toLowerCase() == 'localhost')) {
        href = candidate;
      }
    } else if (_autoWwwUrlRe.hasMatch(candidate)) {
      // 对齐 Discourse linkify-it 与 isBareLinkText 口径：裸 www. 默认补 http://。
      href = 'http://$candidate';
    } else if (_autoEmailRe.hasMatch(candidate)) {
      href = 'mailto:$candidate';
    }
    if (href == null || !_isSafeLinkHref(href, allowRelative: false)) {
      return false;
    }

    if (_irBuffer != null && _irBuffer!.blockId == blockId) {
      _flushIrActiveBlockInternal(deactivate: true, notify: false);
    }
    if (!_atomicEditActive && documentBinding == null) {
      sealHistory();
    }
    final beforeEntry = _currentHistoryEntry;
    final revBefore = _docRevision;
    final newBlocks = [..._blocks];
    newBlocks[i] = block.copyWith(
      content: block.content.applyMark(
        linkStart,
        linkEnd,
        MarkKind.link,
        attr: href,
        isAutoLink: true,
      ),
    );
    _commit(
      newBlocks,
      _selection,
      sealBeforeCommit: true,
      intent: const EditorStructureIntent('applyLink'),
      groupWithPrevious: false,
    );
    if (_mode == EditorMode.ir) {
      _activateIrBufferForCurrentCollapsedSelection(notify: false);
    }
    if (!_atomicEditActive) {
      sealHistory();
    }
    _recordInputRuleUndo(before: beforeEntry, revisionBefore: revBefore);
    return true;
  }

  /// 选中单块非空文本时粘贴单个合法安全 URL（`http(s)://` / `mailto:`），
  /// 直接将选区包装为超链接而不是替换文本；不满足条件返回 false 交由常规粘贴处理。
  bool tryPasteUrlOverSelection(String text) {
    final sel = _selection;
    if (sel == null || sel.isCollapsed || !sel.isSingleBlock) return false;
    if (_isSingleImageAtomSelection(sel)) return false;
    final norm = normalizedSelection();
    if (norm == null) return false;
    final (from, to) = norm;
    final block = textBlockById(from.blockId);
    if (block == null || from.offset >= to.offset) return false;
    final overlapsCode = block.content.marks.any(
      (m) =>
          m.kind == MarkKind.inlineCode &&
          m.start < to.offset &&
          m.end > from.offset,
    );
    if (overlapsCode) return false;
    final trimmed = text.trim();
    if (!_pasteSingleUrlRe.hasMatch(trimmed) ||
        !_isSafeLinkHref(trimmed, allowRelative: false)) {
      return false;
    }
    final uri = Uri.tryParse(trimmed);
    if (uri == null) return false;
    final scheme = uri.scheme.toLowerCase();
    if ((scheme == 'http' || scheme == 'https') && uri.host.isEmpty) {
      return false;
    }
    if (scheme == 'mailto' && !uri.path.contains('@')) {
      return false;
    }
    applyLink(trimmed);
    return true;
  }

  void applyInlineInputRule(
    String blockId, {
    required int matchStart,
    required int delimLength,
    required int contentLength,
    required MarkKind kind,
    /// 光标落在内容尾(默认,对应"刚打完闭定界符")还是内容首。
    ///
    /// 补打**开**定界符时光标本来就在内容首,甩到尾巴上等于替用户跳一次
    /// 光标 —— 那不是他的意图。
    bool caretAtEnd = true,
    /// 开定界符长度(不传则同 [delimLength],对称定界符如 `**`/`~~`)。
    /// BBCode 属性标记(`[size=150]`/`[/size]`)开闭不等长,需要分开传。
    int? openLength,
    /// mark 附加值(color/size 的色值/百分比),同 [MarkSpan.attr]。
    String? attr,
    /// WYSIWYG 闭定界符收尾时自动退出当前 [kind]，使后续打字自然回到正文；
    /// 填内容（insidePair）与 `inlineCode` 传 false 保持样式延续。
    bool exitMarkAtEnd = false,
  }) {
    if (_irBuffer != null) {
      _flushIrActiveBlockInternal(deactivate: true, notify: false);
    }
    final i = indexOfBlock(blockId);
    if (i < 0) return;
    final block = _blocks[i];
    if (block is! TextBlock) return;
    final openLen = openLength ?? delimLength;
    final contentStart = matchStart + openLen;
    final contentEnd = contentStart + contentLength;
    final matchEnd = contentEnd + delimLength;
    if (matchEnd > block.content.length) return;
    final beforeEntry = _currentHistoryEntry;
    final revBefore = _docRevision;

    // 先删尾定界符再删头(避免偏移平移),再对留下的内容区间加 mark
    var content = block.content
        .delete(contentEnd, matchEnd)
        .delete(matchStart, contentStart);
    content = content.applyMark(
      matchStart,
      matchStart + contentLength,
      kind,
      attr: attr,
    );
    final newBlocks = [..._blocks];
    newBlocks[i] = block.copyWith(content: content);
    final caretOffset = caretAtEnd ? matchStart + contentLength : matchStart;
    _commit(
      newBlocks,
      EditorSelection.collapsed(
        EditorPosition(
          blockId: blockId,
          offset: caretOffset,
        ),
      ),
      intent: const EditorStructureIntent('applyInlineInputRule'),
      groupWithPrevious: false,
    );
    _recordInputRuleUndo(before: beforeEntry, revisionBefore: revBefore);
    if (exitMarkAtEnd && caretAtEnd && _mode == EditorMode.wysiwyg) {
      final remaining = {...content.marksAt(caretOffset)}..remove(kind);
      _pendingMarks = remaining;
      _pendingAnchor = EditorPosition(blockId: blockId, offset: caretOffset);
      _pendingConsumedInComposing = false;
      _pendingClearAttrMarks = false;
      notifyListeners();
    }
    sealHistory();
  }

  // -----------------------------------------------------------------
  // 剪贴板(复制/剪切/粘贴)
  // -----------------------------------------------------------------

  /// 提取当前选区为独立块片段(复制)。空/折叠选区返回空表。
  ///
  /// 端点四象限与 [deleteSelection] 同口径:岛端点 @0/@1 决定计入与否;
  /// 文本块取 slice 子区间。块属性(kind/depth/quote)原样保留 ——
  /// 序列化 markdown 后列表/标题/引用结构不丢。
  List<EditorBlock> copySelectionAsBlocks() {
    final norm = normalizedSelection();
    if (norm == null || _selection!.isCollapsed) return const [];
    var (from, to) = norm;
    var fi = indexOfBlock(from.blockId);
    var ti = indexOfBlock(to.blockId);
    if (fi < 0 || ti < 0) return const [];

    // 岛端点归一(deleteSelection 同款四象限)
    if (_blocks[fi] is IslandBlock && from.offset >= 1) {
      fi += 1;
      if (fi > ti) return const [];
      from = EditorPosition(blockId: _blocks[fi].id, offset: 0);
    }
    if (_blocks[ti] is IslandBlock && to.offset <= 0) {
      ti -= 1;
      if (ti < fi) return const [];
      to = EditorPosition(
        blockId: _blocks[ti].id,
        offset: _blocks[ti].selectionLength,
      );
    }

    final out = <EditorBlock>[];
    for (var i = fi; i <= ti; i++) {
      final b = _blocks[i];
      if (b is IslandBlock) {
        out.add(b); // 原引用直存(不可变节点,共享安全)
        continue;
      }
      b as TextBlock;
      final effective = displayBlockFor(b);
      final s = i == fi ? from.offset.clamp(0, effective.content.length) : 0;
      final e = i == ti
          ? to.offset.clamp(0, effective.content.length)
          : effective.content.length;
      out.add(effective.copyWith(content: effective.content.slice(s, e)));
    }
    return out;
  }

  /// 将活跃编辑坐标 [livePos] 折算到折叠态坐标（对应 [exportBlocks] 输出）。
  ///
  /// 非 IR 模式或目标块无须折叠时原样返回；IR 模式下优先通过当前活跃源缓冲
  /// 折算，其余块与 [exportBlocks] / [exportNormalizedSnapshot] 共享
  /// [foldInlineMarksForExport] 统一口径。
  EditorPosition toFoldedPosition(
    EditorPosition livePos, {
    List<EditorBlock>? blocks,
  }) {
    if (_mode != EditorMode.ir) return livePos;
    if (blocks == null &&
        _irBuffer != null &&
        _irBuffer!.blockId == livePos.blockId) {
      final foldedOffset = _irBuffer!.mapSourceOffsetToFolded(livePos.offset);
      if (foldedOffset == livePos.offset) return livePos;
      return livePos.copyWith(offset: foldedOffset);
    }
    final source = blocks ?? _blocks;
    final block = source.where((b) => b.id == livePos.blockId).firstOrNull;
    if (block is! TextBlock) return livePos;
    final foldedOffset = mapLiveOffsetToFolded(block.content, livePos.offset);
    if (foldedOffset == livePos.offset) return livePos;
    return livePos.copyWith(offset: foldedOffset);
  }

  /// 将活跃编辑选区 [liveSel]（支持单块、跨块与反向选区）折算到折叠态坐标。
  EditorSelection toFoldedSelection(
    EditorSelection liveSel, {
    List<EditorBlock>? blocks,
  }) {
    if (_mode != EditorMode.ir) return liveSel;
    if (blocks == null &&
        liveSel.isSingleBlock &&
        _irBuffer != null &&
        _irBuffer!.blockId == liveSel.base.blockId) {
      if (liveSel.isCollapsed) {
        final folded = _irBuffer!.mapSourceOffsetToFolded(liveSel.base.offset);
        if (folded == liveSel.base.offset) return liveSel;
        return EditorSelection.collapsed(liveSel.base.copyWith(offset: folded));
      }
      final mapped = _irBuffer!.mapSourceOffsetsToFolded([
        liveSel.base.offset,
        liveSel.extent.offset,
      ]);
      if (mapped[0] == liveSel.base.offset &&
          mapped[1] == liveSel.extent.offset) {
        return liveSel;
      }
      return EditorSelection(
        base: liveSel.base.copyWith(offset: mapped[0]),
        extent: liveSel.extent.copyWith(offset: mapped[1]),
      );
    }
    final source = blocks ?? _blocks;
    if (liveSel.isSingleBlock) {
      final block =
          source.where((b) => b.id == liveSel.base.blockId).firstOrNull;
      if (block is! TextBlock) return liveSel;
      if (liveSel.isCollapsed) {
        final folded =
            mapLiveOffsetToFolded(block.content, liveSel.base.offset);
        if (folded == liveSel.base.offset) return liveSel;
        return EditorSelection.collapsed(liveSel.base.copyWith(offset: folded));
      }
      final mapped = mapLiveOffsetsToFolded(
        block.content,
        [liveSel.base.offset, liveSel.extent.offset],
      );
      if (mapped[0] == liveSel.base.offset &&
          mapped[1] == liveSel.extent.offset) {
        return liveSel;
      }
      return EditorSelection(
        base: liveSel.base.copyWith(offset: mapped[0]),
        extent: liveSel.extent.copyWith(offset: mapped[1]),
      );
    }
    final foldedBase = toFoldedPosition(liveSel.base, blocks: source);
    final foldedExtent = toFoldedPosition(liveSel.extent, blocks: source);
    if (foldedBase == liveSel.base && foldedExtent == liveSel.extent) {
      return liveSel;
    }
    return EditorSelection(base: foldedBase, extent: foldedExtent);
  }

  /// 一次性导出当前文档的折叠态块列表与同步折算后的折叠态选区（不改变编辑状态）。
  ({List<EditorBlock> blocks, EditorSelection? selection})
      exportNormalizedSnapshot() {
    if (_mode != EditorMode.ir) {
      return (blocks: List<EditorBlock>.unmodifiable(_blocks), selection: _selection);
    }
    if (_irBuffer != null && _irBuffer!.dirty) {
      _flushIrActiveBlockInternal(deactivate: false, notify: false);
    }
    var foldedBase = _selection?.base;
    var foldedExtent = _selection?.extent;
    final outBlocks = <EditorBlock>[];
    for (final block in _blocks) {
      if (block is! TextBlock) {
        outBlocks.add(block);
        continue;
      }
      final display = displayBlockFor(block);
      final baseHere = foldedBase != null && foldedBase.blockId == block.id;
      final extentHere =
          foldedExtent != null && foldedExtent.blockId == block.id;
      final carets = <int>[
        if (baseHere) foldedBase.offset,
        if (extentHere) foldedExtent.offset,
      ];
      final res = foldInlineMarksForExport(display.content, carets: carets);
      outBlocks.add(
        identical(res.content, block.content)
            ? block
            : block.copyWith(content: res.content),
      );
      var idx = 0;
      if (baseHere) {
        foldedBase = foldedBase.copyWith(offset: res.carets[idx++]);
      }
      if (extentHere) {
        foldedExtent = foldedExtent.copyWith(offset: res.carets[idx++]);
      }
    }
    final sel = _selection;
    final foldedSel = sel == null
        ? null
        : (foldedBase == sel.base && foldedExtent == sel.extent)
            ? sel
            : EditorSelection(base: foldedBase!, extent: foldedExtent!);
    return (
      blocks: List<EditorBlock>.unmodifiable(outBlocks),
      selection: foldedSel,
    );
  }

  /// 导出当前文档或 [fragment] 的只读语义块快照，不经过 Markdown。
  ///
  /// IR 仅在快照中关闭光标守卫、折叠完整行内语法；若活跃源缓冲存在脏改动，
  /// 先无损落盘回 L1。非脏状态下不改变正文引用、选区、composing、修订、
  /// 撤销历史，也不发送通知。不可变块可与原文档共享。
  List<EditorBlock> exportBlocks({List<EditorBlock>? fragment}) {
    if (fragment == null && _irBuffer != null && _irBuffer!.dirty) {
      _flushIrActiveBlockInternal(deactivate: false, notify: false);
    }
    final source = fragment ?? _blocks;
    if (_mode != EditorMode.ir) return List.unmodifiable(source);
    return List<EditorBlock>.unmodifiable([
      for (final block in source)
        if (block is TextBlock)
          () {
            final res = foldInlineMarksForExport(block.content);
            return identical(res.content, block.content)
                ? block
                : block.copyWith(content: res.content);
          }()
        else
          block,
    ]);
  }

  /// 导出当前编辑文档或原坐标切出的片段，不改变编辑状态（若活跃源缓冲脏则先落盘）。
  String exportMarkdown({List<EditorBlock>? fragment}) {
    if (fragment == null && _irBuffer != null && _irBuffer!.dirty) {
      _flushIrActiveBlockInternal(deactivate: false, notify: false);
    }
    final binding = documentBinding;
    if (binding is EditorDocumentExportBinding) {
      return (binding as EditorDocumentExportBinding).exportDocument(
        _documentBindingState!, fragment: fragment,
      );
    }
    return docToMarkdown(exportBlocks(fragment: fragment));
  }

  /// 当前选区 → markdown(系统剪贴板文本;跨 app 粘贴通用格式)。
  String copySelectionAsMarkdown() {
    if (_irBuffer != null && _irBuffer!.dirty) {
      _flushIrActiveBlockInternal(deactivate: false, notify: false);
    }
    final binding = documentBinding;
    if (binding is EditorDocumentExportBinding) {
      final selection = _selection;
      if (selection == null || selection.isCollapsed) return '';
      return (binding as EditorDocumentExportBinding).exportSelection(
        _documentBindingState!,
        selection,
        blocks: _displayBlocksSnapshot(),
      );
    }
    final blocks = copySelectionAsBlocks();
    if (blocks.isEmpty) return '';
    return exportMarkdown(fragment: blocks);
  }

  /// 粘贴块片段(内部结构化路径;markdown → 块由视图层经 cook 链路转)。
  ///
  /// 拼接语义(主流编辑器):
  /// - 片段首块与光标块**内联合并**(纯文本类内容接在光标处,光标块
  ///   属性胜出);
  /// - 中间块整块插入(re-id 防碰撞);
  /// - 片段尾块与光标块尾段合并;单块片段=纯内联插入。
  /// - 首/尾块是岛 → 不合并,按整块插入。
  /// 删除选区与插入片段在隔离状态中计算，一次提交正文和撤销快照。
  void pasteBlocks(List<EditorBlock> fragment) {
    if (documentBinding != null && !_atomicEditActive) {
      return runAtomicEdit(() => pasteBlocks(fragment));
    }
    if (fragment.isEmpty || normalizedSelection() == null) return;
    if (_irBuffer != null) {
      _flushIrActiveBlockInternal(deactivate: true, notify: false);
    }
    final draft = EditorState(blocks: _blocks);
    draft._idCounter = _idCounter;
    draft._selection = _selection;
    draft._mode = _mode;
    try {
      draft._pasteBlocksImpl(fragment);
      if (documentBinding == null) {
        _idCounter = draft._idCounter;
        sealHistory();
      }
      _commit(draft._blocks, draft._selection,
        sealBeforeCommit: true,
      intent: EditorStructureIntent('pasteBlocks', fragment: exportBlocks(fragment: fragment)),
        groupWithPrevious: false,
      );
      if (documentBinding != null) {
        _idCounter = draft._idCounter;
      }
      if (_mode == EditorMode.ir) {
        _activateIrBufferForCurrentCollapsedSelection(notify: false);
      }
      sealHistory();
    } finally {
      draft.dispose();
    }
  }

  void _pasteBlocksImpl(List<EditorBlock> fragment) {
    if (fragment.isEmpty) return;
    if (normalizedSelection() == null) return;
    if (!(_selection?.isCollapsed ?? true)) {
      deleteSelection();
    }
    final pos = _selection!.extent;
    final i = indexOfBlock(pos.blockId);
    if (i < 0) return;
    final host = _blocks[i];

    sealHistory();
    _clearPending();

    // 片段容器帧 groupId 重发(自我复制粘贴时旧 id 会与原文档同组吸并;
    // 片段内同组映射同一个新 id —— 粘贴的多块卡保持一张卡)。
    fragment = _reGroupFragment(fragment);

    // 光标在岛上(理论只有整选态,防御):落到岛后插整段
    if (host is! TextBlock) {
      final newBlocks = [..._blocks];
      final inserted = <EditorBlock>[
        for (final b in fragment) _reIdBlock(b),
      ];
      newBlocks.insertAll(i + 1, inserted);
      final last = inserted.last;
      _commit(
        newBlocks,
        EditorSelection.collapsed(
          EditorPosition(blockId: last.id, offset: last.selectionLength),
        ),
      intent: const EditorStructureIntent('_pasteBlocksImpl'),
        groupWithPrevious: false,
      );
      sealHistory();
      return;
    }

    final offset = pos.offset.clamp(0, host.content.length);
    final first = fragment.first;

    // 单**纯段落**片段:纯内联并入(不分裂宿主)。带块属性的单块
    // (容器壳/列表项/标题)不能内联 —— 内联只拿 content,容器帧/
    // 列表性会静默蒸发(插入菜单 [quote]/[spoiler] 模板全是这形态)。
    final firstPlain = first is TextBlock &&
        first.containers.isEmpty &&
        first.isParagraph;
    if (fragment.length == 1 && firstPlain) {
      final newBlocks = [..._blocks];
      newBlocks[i] = host.copyWith(
        content: _spliceContent(host.content, offset, first.content),
      );
      _commit(
        newBlocks,
        EditorSelection.collapsed(
          pos.copyWith(offset: offset + first.content.length),
        ),
      intent: const EditorStructureIntent('_pasteBlocksImpl'),
        groupWithPrevious: false,
      );
      sealHistory();
      return;
    }

    // 多块(或带块属性的单块):宿主在光标处劈开,纯段落首块并入前半,
    // 纯段落尾块并入后半;带块属性的首/尾块整块插入。
    final (head, tail) = host.content.split(offset);
    final newBlocks = [..._blocks];
    newBlocks.removeAt(i);

    final assembled = <EditorBlock>[];
    // 首块内联并入条件 = 纯段落(同上);否则整块插入
    final firstText = firstPlain ? first : null;
    // 宿主前半:有内容、或首块要并入时保留;空且不并入 → 不留孤儿空段
    // (空文档插容器模板不该在壳上方多一个空行)
    if (firstText != null || head.length > 0) {
      assembled.add(host.copyWith(
        content: firstText != null
            ? _spliceContent(head, head.length, firstText.content)
            : head,
      ));
    }

    final last = fragment.last;
    final lastPlain = fragment.length > 1 &&
        last is TextBlock &&
        last.containers.isEmpty &&
        last.isParagraph;
    final lastText = lastPlain ? last : null;

    for (var k = (firstText != null ? 1 : 0);
        k < fragment.length - (lastText != null ? 1 : 0);
        k++) {
      final item = _reIdBlock(fragment[k]);
      // 宿主在容器/列表内粘贴多段纯段落时，中间纯段落继承宿主容器与列表归属，
      // 防止将外层容器劈裂成两半。
      if (item is TextBlock &&
          item.isParagraph &&
          item.containers.isEmpty &&
          (host.containers.isNotEmpty || host.isListItem)) {
        assembled.add(TextBlock(
          id: item.id,
          content: item.content,
          kind: host.isListItem ? host.kind : item.kind,
          ordered: host.isListItem ? host.ordered : item.ordered,
          depth: host.isListItem ? host.depth : item.depth,
          listLoose: host.isListItem ? host.listLoose : item.listLoose,
          containers: host.containers,
        ));
      } else {
        assembled.add(item);
      }
    }

    EditorPosition caret;
    if (lastText != null) {
      // 纯段落尾块:并入宿主后半(tail 接在其后)，继承宿主容器与列表归属
      final tailId = _nextId();
      assembled.add(TextBlock(
        id: tailId,
        content: lastText.content.concat(tail),
        kind: host.isListItem ? host.kind : lastText.kind,
        headingLevel: lastText.headingLevel,
        ordered: host.isListItem ? host.ordered : lastText.ordered,
        depth: host.isListItem ? host.depth : lastText.depth,
        listStart: 1,
        listLoose: host.isListItem ? host.listLoose : lastText.listLoose,
        containers: host.containers,
      ));
      caret = EditorPosition(blockId: tailId, offset: lastText.content.length);
    } else {
      // 尾块整块插入(岛/容器块/列表项):tail 残余单独成段。
      // tail 为空也保留 —— 容器/岛后的空段是继续打字的落点；
      // 若尾块已切换出宿主容器且 tail 为空，则空落点落在顶层避免多造孤儿空容器。
      final tailId = _nextId();
      final dropEmptyHostContainers = tail.length == 0 &&
          host.containers.isNotEmpty &&
          !listEquals(last.containers, host.containers);
      assembled.add(TextBlock(
        id: tailId,
        content: tail,
        kind: dropEmptyHostContainers ? TextBlockKind.paragraph : host.kind,
        headingLevel: host.headingLevel,
        ordered: host.ordered,
        listLoose: host.listLoose,
        depth: dropEmptyHostContainers ? 0 : host.depth,
        containers: dropEmptyHostContainers ? const [] : host.containers,
      ));
      caret = EditorPosition(blockId: tailId, offset: 0);
    }

    newBlocks.insertAll(i, assembled);
    _commit(
      newBlocks,
      EditorSelection.collapsed(caret),
      intent: const EditorStructureIntent('_pasteBlocksImpl'),
      groupWithPrevious: false,
    );
    sealHistory();
  }

  /// 纯文本粘贴降级(cook 不可用/剪贴板无结构):按段落与基础块级语法拆分插入。
  ///
  /// 连续/多层嵌套引用行（`> ` / `> > `）按层共享 [QuoteFrame] 帧栈，
  /// 遇空行或非引用行重置，避免每行碎成独立引用卡片。
  void pastePlainText(String text) {
    if (documentBinding != null && !_atomicEditActive) {
      return runAtomicEdit(() => pastePlainText(text));
    }
    final sanitized = EditableTextContent.sanitizeText(text)
        .replaceAll('\r\n', '\n')
        .replaceAll('\r', '\n');
    if (sanitized.isEmpty) return;
    final blocks = <EditorBlock>[];
    var n = 0;
    final hrRe = RegExp(r'^\s*(-{3,}|\*{3,}|_{3,})\s*$');
    final blockLineRe = RegExp(r'^(#{1,6} |[-*] |\d{1,9}[.)] )');
    final quotePrefixRe = RegExp(r'^>(?: |$)');
    // 双换行分段；段内遇到单行分隔线或连续块级前缀时逐行拆块，
    // 避免单换行模板被整体揉进首行并触发不必要的反斜杠转义。
    for (final para in sanitized.split('\n\n')) {
      final lines = para.split('\n');
      final buf = <String>[];
      final quoteStack = <QuoteFrame>[];
      void flushBuf() {
        if (buf.isEmpty) return;
        blocks.add(_paragraphFromMarkdown('p_${n++}', buf.join('\n')));
        buf.clear();
      }
      for (final line in lines) {
        var quoteDepth = 0;
        var rest = line;
        while (quotePrefixRe.hasMatch(rest)) {
          quoteDepth++;
          rest = rest.length >= 2 && rest[1] == ' '
              ? rest.substring(2)
              : rest.substring(1);
        }
        if (quoteDepth > 0) {
          flushBuf();
          if (quoteStack.length > quoteDepth) {
            quoteStack.removeRange(quoteDepth, quoteStack.length);
          }
          while (quoteStack.length < quoteDepth) {
            quoteStack.add(QuoteFrame(groupId: nextFrameGroupId()));
          }
          final containers = List<ContainerFrame>.unmodifiable(quoteStack);
          if (hrRe.hasMatch(rest)) {
            final id = 'p_${n++}';
            blocks.add(IslandBlock(
              id: id,
              node: HorizontalRuleNode(id: id),
              containers: containers,
            ));
          } else {
            blocks.add(_paragraphFromMarkdown(
              'p_${n++}',
              rest,
              quoteContainers: containers,
            ));
          }
          continue;
        }
        quoteStack.clear();
        if (hrRe.hasMatch(line)) {
          flushBuf();
          final id = 'p_${n++}';
          blocks.add(IslandBlock(id: id, node: HorizontalRuleNode(id: id)));
        } else if (blockLineRe.hasMatch(line)) {
          flushBuf();
          blocks.add(_paragraphFromMarkdown('p_${n++}', line));
        } else {
          buf.add(line);
        }
      }
      flushBuf();
    }
    if (blocks.isEmpty) return;
    pasteBlocks(blocks);
  }

  /// 一段纯文本 → 块:行首块级标记(`# `/`- `/`1. `/`> `)转结构,
  /// 正文走轻量行内解析(`**加粗**` 不该原样躺成字面星号)。
  static TextBlock _paragraphFromMarkdown(
    String id,
    String source, {
    List<ContainerFrame>? quoteContainers,
  }) {
    var body = source;
    List<ContainerFrame> containers = quoteContainers ?? const [];
    if (quoteContainers == null && body.startsWith('> ')) {
      final parsed = <QuoteFrame>[];
      while (body.startsWith('> ')) {
        body = body.substring(2);
        parsed.add(QuoteFrame(groupId: nextFrameGroupId()));
      }
      containers = parsed;
    }
    final heading = RegExp(r'^(#{1,6}) ').firstMatch(body);
    final bullet = RegExp(r'^[-*] ').firstMatch(body);
    final ordered = RegExp(r'^(\d{1,9})[.)] ').firstMatch(body);
    final marker = heading ?? bullet ?? ordered;
    if (marker != null) body = body.substring(marker.group(0)!.length);

    var block = TextBlock(id: id, content: parseInlineMarkdown(body));
    if (heading != null) {
      block = block.asHeading(heading.group(1)!.length);
    } else if (bullet != null) {
      block = block.asListItem(ordered: false);
    } else if (ordered != null) {
      block = block.asListItem(
        ordered: true,
        listStart: int.tryParse(ordered.group(1)!) ?? 1,
      );
    }
    if (containers.isNotEmpty) {
      block = block.copyWith(containers: containers);
    }
    return block;
  }

  /// 片段块重发 id(粘贴片段可能来自本文档自身的复制,原 id 会碰撞)。
  EditorBlock _reIdBlock(EditorBlock b) => switch (b) {
        final TextBlock tb => TextBlock(
            id: _nextId(),
            content: tb.content,
            kind: tb.kind,
            headingLevel: tb.headingLevel,
            ordered: tb.ordered,
            depth: tb.depth,
            listStart: tb.listStart,
            listLoose: tb.listLoose,
            containers: tb.containers,
          ),
        final IslandBlock ib => ib.copyWith(id: _nextId()),
      };

  /// 片段容器帧 groupId 重发:片段内同组 → 同一个新 id(保持分组),
  /// 与原文档的旧 id 隔离(自我复制粘贴不吸并进原容器)。同时覆盖 [IslandBlock]。
  static List<EditorBlock> _reGroupFragment(List<EditorBlock> fragment) {
    final mapping = <String, String>{};
    ContainerFrame remap(ContainerFrame f) {
      final newId = mapping.putIfAbsent(f.groupId, nextFrameGroupId);
      return f.withGroupId(newId);
    }

    var changed = false;
    final out = <EditorBlock>[];
    for (final b in fragment) {
      if (b.containers.isNotEmpty) {
        final nextContainers = [for (final f in b.containers) remap(f)];
        out.add(switch (b) {
          final TextBlock tb => tb.copyWith(containers: nextContainers),
          final IslandBlock ib => ib.copyWith(containers: nextContainers),
        });
        changed = true;
      } else {
        out.add(b);
      }
    }
    return changed ? out : fragment;
  }

  /// 原位更新 [islandId] 岛的节点(同类型形变,如图片缩放档切换)。
  /// 与 [replaceIsland] 的区别:不 re-id、不动光标/选区、保留 [IslandBlock.containers]。
  void updateIslandNode(String islandId, BlockNode newNode) {
    if (_irBuffer != null) {
      _flushIrActiveBlockInternal(deactivate: true, notify: false);
    }
    final i = indexOfBlock(islandId);
    if (i < 0 || _blocks[i] is! IslandBlock) return;
    if (documentBinding == null) sealHistory();
    final newBlocks = [..._blocks];
    newBlocks[i] = (_blocks[i] as IslandBlock).copyWith(node: newNode);
    _commit(newBlocks, _selection,
      sealBeforeCommit: true,
      intent: const EditorStructureIntent('updateIslandNode'),
      groupWithPrevious: false,
    );
    sealHistory();
  }

  /// 用 [fragment] 整体替换 [islandId] 岛(岛源码编辑确认后调用)。
  ///
  /// 编辑后的 markdown 可能 cook 出多块(如 details 改成两段),故接受
  /// 片段;空片段 = 删岛(用户清空源码)。片段 re-id;光标落片段末尾。
  void replaceIsland(String islandId, List<EditorBlock> fragment) {
    if (_irBuffer != null) {
      _flushIrActiveBlockInternal(deactivate: true, notify: false);
    }
    final i = indexOfBlock(islandId);
    if (i < 0 || _blocks[i] is! IslandBlock) return;
    if (documentBinding == null) sealHistory();
    final newBlocks = [..._blocks];
    newBlocks.removeAt(i);
    if (fragment.isEmpty) {
      // 删岛:光标落最近邻可编辑块，禁止回退到文首或折叠落岛
      final ensured = _ensureTextBlock(newBlocks);
      _commit(
        ensured,
        _selectionAfterBlockRemoval(ensured, i),
        sealBeforeCommit: true,
        intent: const EditorStructureIntent('replaceIsland'),
        groupWithPrevious: false,
      );
      sealHistory();
      return;
    }
    final inserted = [for (final b in fragment) _reIdBlock(b)];
    newBlocks.insertAll(i, inserted);
    final last = inserted.last;
    _commit(
      newBlocks,
      EditorSelection.collapsed(
        EditorPosition(blockId: last.id, offset: last.selectionLength),
      ),
      sealBeforeCommit: true,
      intent: const EditorStructureIntent('replaceIsland'),
      groupWithPrevious: false,
    );
    sealHistory();
  }

  /// 在 [content] 的 [offset] 处拼入另一段内容(text+marks+atoms 全量)。
  static EditableTextContent _spliceContent(
    EditableTextContent content,
    int offset,
    EditableTextContent inserted,
  ) {
    final (head, tail) = content.split(offset);
    return head.concat(inserted).concat(tail);
  }

  // -----------------------------------------------------------------
  // 导航
  // -----------------------------------------------------------------

  /// 全选。
  void selectAll() {
    if (_irBuffer != null) {
      _flushIrActiveBlockInternal(deactivate: true, notify: false);
    }
    final first = _blocks.first;
    final last = _blocks.last;
    updateSelection(EditorSelection(
      base: EditorPosition(blockId: first.id, offset: 0),
      extent: EditorPosition(
        blockId: last.id,
        offset: last.selectionLength,
      ),
    ));
  }

  /// 取 [content] 在字符索引 [charIndex] 处的无属性行内样式集；越界或原子处返回空集。
  static Set<MarkKind> _marksAtChar(EditableTextContent content, int charIndex) {
    if (charIndex < 0 || charIndex >= content.length) return const {};
    if (content.isAtomAt(charIndex)) return const {};
    return {
      for (final m in content.marks)
        if (!m.kind.requiresAttr && m.start <= charIndex && charIndex < m.end)
          m.kind,
    };
  }

  /// 光标在 [offset] 处是否紧贴正在连续续打延伸的带属性行内样式（颜色/背景色/字号，不含链接）。
  bool _hasActiveAttrMarkAtEnd(TextBlock block, int offset) {
    if (offset <= 0 || !_isContinuousEditAt(block.id, offset)) return false;
    return block.content.marks.any(
      (m) =>
          m.kind.requiresAttr &&
          m.kind != MarkKind.link &&
          m.end == offset,
    );
  }

  /// 在当前折叠光标处原地更新 pending 样式集（用于行内样式边界进出与逃逸）并通知监听方。
  void _setPendingAtCurrentCaret(EditorPosition pos, Set<MarkKind> marks) {
    _clearInputRuleUndo();
    _pendingMarks = Set<MarkKind>.unmodifiable(marks);
    _pendingAnchor = pos;
    _pendingConsumedInComposing = false;
    _pendingClearAttrMarks = false;
    _lastEditPos = null;
    notifyListeners();
  }

  /// WYSIWYG 模式下将折叠光标移动到 [target]，并原子设置落点处的 pending 样式集。
  void _moveCollapsedCaretWithPending(
    EditorPosition target,
    Set<MarkKind> pendingMarks,
  ) {
    final clamped = _clampSelection(EditorSelection.collapsed(target));
    _selection = clamped;
    _composing = TextRange.empty;
    _clearPending();
    _clearInputRuleUndo();
    _lastEditPos = null;
    _irReconcilePending = false;
    _pendingIrReconcileFrom = null;
    _pendingMarks = Set<MarkKind>.unmodifiable(pendingMarks);
    _pendingAnchor = clamped.extent;
    notifyListeners();
  }

  /// 光标水平移动 ±1 grapheme(跨块衔接;岛两段式跳跃;相邻岛逐个导航;
  /// WYSIWYG 下 `inlineCode` 任意位左右边界四态进出，以及全部非链接行内样式段首/段尾逃逸)。
  void moveCaretHorizontal(int direction, {bool extend = false}) {
    final sel = _selection;
    if (sel == null) return;
    // 非扩选且有选中范围:折叠到方向端点。端点若在岛上(整选岛态),
    // 顺移到相邻岛（逐个整选不跳过）或相邻文本块。
    if (!extend && !sel.isCollapsed) {
      final norm = normalizedSelection()!;
      final target = direction < 0 ? norm.$1 : norm.$2;
      final ti = indexOfBlock(target.blockId);
      if (ti >= 0 && _blocks[ti] is IslandBlock) {
        final adjIdx = direction < 0 ? ti - 1 : ti + 1;
        if (adjIdx >= 0 && adjIdx < _blocks.length) {
          final adj = _blocks[adjIdx];
          if (adj is IslandBlock) {
            _selectIsland(adj.id);
            return;
          }
          adj as TextBlock;
          updateSelection(EditorSelection.collapsed(
            EditorPosition(
              blockId: adj.id,
              offset: direction < 0 ? adj.content.length : 0,
            ),
          ));
          return;
        }
        // 已在文档首/尾岛：保持整选当前岛（禁止折叠落岛）。
        _selectIsland(_blocks[ti].id);
        return;
      }
      updateSelection(EditorSelection.collapsed(target));
      return;
    }
    final pos = sel.extent;
    final i = indexOfBlock(pos.blockId);
    if (i < 0) return;
    final block = _blocks[i];
    EditorPosition? next;

    if (block is IslandBlock) {
      if (extend) {
        if (direction < 0) {
          if (pos.offset > 0 && sel.base.blockId != block.id) {
            // 正向扩选退回：先排除当前岛
            final prev = i > 0 ? _blocks[i - 1] : null;
            if (prev == null) return;
            next = prev is TextBlock
                ? EditorPosition(blockId: prev.id, offset: prev.content.length)
                : EditorPosition(blockId: prev.id, offset: 1);
          } else if (i > 0) {
            final prev = _blocks[i - 1];
            next = prev is TextBlock
                ? EditorPosition(blockId: prev.id, offset: prev.content.length)
                : EditorPosition(blockId: prev.id, offset: 0);
            final base = sel.base.blockId == block.id && sel.base.offset == 0
                ? EditorPosition(blockId: block.id, offset: 1)
                : sel.base;
            updateSelection(EditorSelection(base: base, extent: next));
            return;
          } else {
            return;
          }
        } else {
          if (pos.offset == 0 && sel.base.blockId != block.id) {
            // 反向扩选向右退回：先排除当前岛
            final nextBlock = i + 1 < _blocks.length ? _blocks[i + 1] : null;
            if (nextBlock == null) return;
            next = EditorPosition(blockId: nextBlock.id, offset: 0);
          } else if (i + 1 < _blocks.length) {
            final nextBlock = _blocks[i + 1];
            next = nextBlock is TextBlock
                ? EditorPosition(blockId: nextBlock.id, offset: 0)
                : EditorPosition(blockId: nextBlock.id, offset: 1);
          } else {
            return;
          }
        }
        updateSelection(EditorSelection(base: sel.base, extent: next));
        return;
      }
      final adjIdx = direction < 0 ? i - 1 : i + 1;
      if (adjIdx < 0 || adjIdx >= _blocks.length) return;
      final adj = _blocks[adjIdx];
      if (adj is IslandBlock) {
        _selectIsland(adj.id);
        return;
      }
      adj as TextBlock;
      updateSelection(EditorSelection.collapsed(
        EditorPosition(
          blockId: adj.id,
          offset: direction < 0 ? adj.content.length : 0,
        ),
      ));
      return;
    }
    block as TextBlock;

    final wysiwygCollapsed =
        !extend && _mode == EditorMode.wysiwyg && sel.isCollapsed;
    final content = displayBlockFor(block).content;
    final offset = pos.offset;
    final len = content.length;

    if (wysiwygCollapsed) {
      final leftMarks = _marksAtChar(content, offset - 1);
      final rightMarks = _marksAtChar(content, offset);
      final codeLeft = leftMarks.contains(MarkKind.inlineCode);
      final codeRight = rightMarks.contains(MarkKind.inlineCode);
      final currentMarks = effectiveMarksAtCaret();
      final inCode = currentMarks.contains(MarkKind.inlineCode);

      if (direction > 0) {
        // 1. inlineCode 左边界外侧按 →：原地切入代码框内侧。
        if (!codeLeft && codeRight && !inCode) {
          _setPendingAtCurrentCaret(pos, rightMarks);
          return;
        }
        // 2. inlineCode 右边界内侧按 →：原地逃出代码框外侧（段尾同时剥离其余行内样式）。
        if (codeLeft && !codeRight && inCode) {
          final escapedMarks = offset == len
              ? const <MarkKind>{}
              : leftMarks.intersection(rightMarks);
          _setPendingAtCurrentCaret(pos, escapedMarks);
          return;
        }
        // 3. 段尾按 →：原地剥离全部非链接行内样式（含连续续打中的颜色/背景色/字号）。
        if (offset == len &&
            len > 0 &&
            (currentMarks.isNotEmpty ||
                _hasActiveAttrMarkAtEnd(block, offset))) {
          _setPendingAtCurrentCaret(pos, const <MarkKind>{});
          return;
        }
      } else {
        // 1. inlineCode 右边界外侧按 ←：原地切入代码框内侧。
        if (codeLeft && !codeRight && !inCode) {
          _setPendingAtCurrentCaret(pos, leftMarks);
          return;
        }
        // 2. inlineCode 左边界内侧按 ←：原地逃出代码框外侧（段首同时剥离其余行内样式）。
        if (!codeLeft && codeRight && inCode) {
          final escapedMarks = offset == 0 ? const <MarkKind>{} : leftMarks;
          _setPendingAtCurrentCaret(pos, escapedMarks);
          return;
        }
        // 3. 段首按 ←：原地剥离全部非链接行内样式，方便在段首格式前输入纯文本。
        if (offset == 0 && len > 0 && currentMarks.isNotEmpty) {
          _setPendingAtCurrentCaret(pos, const <MarkKind>{});
          return;
        }
      }
    }

    // ir 大一统:左右键是纯移动。光标落进 mark 簇由 updateSelection 的
    // 收口物化(文字变字面,后续移动全是真实坐标);无二态停位特判。
    if (direction < 0) {
      if (offset > 0) {
        final before = content.text.substring(0, offset);
        final step =
            before.characters.isEmpty ? 1 : before.characters.last.length;
        final nextOffset = offset - step;
        next = pos.copyWith(offset: nextOffset);
        if (wysiwygCollapsed) {
          final nextLeft = _marksAtChar(content, nextOffset - 1);
          final nextRight = _marksAtChar(content, nextOffset);
          final nextCodeLeft = nextLeft.contains(MarkKind.inlineCode);
          final nextCodeRight = nextRight.contains(MarkKind.inlineCode);
          if (nextCodeLeft && !nextCodeRight) {
            // 从右侧跨入 inlineCode 右边界：先落代码框外侧，再按 ← 切入内侧。
            _moveCollapsedCaretWithPending(
              next,
              nextLeft.intersection(nextRight),
            );
            return;
          }
          if (!nextCodeLeft && nextCodeRight && nextOffset > 0) {
            // 从代码内部退至段中 inlineCode 左边界：先落代码框内侧，再按 ← 逃出外侧。
            _moveCollapsedCaretWithPending(next, nextRight);
            return;
          }
        }
      } else if (i > 0) {
        final prev = _blocks[i - 1];
        if (prev is IslandBlock && !extend) {
          // 岛两段式:第一步整选,再按一步才落到另一侧。
          _selectIsland(prev.id);
          return;
        }
        if (prev is TextBlock && wysiwygCollapsed) {
          final prevEnd = prev.content.length;
          final prevLeft = _marksAtChar(prev.content, prevEnd - 1);
          if (prevLeft.contains(MarkKind.inlineCode)) {
            // 跨块落入上一段尾 inlineCode 右边界：先落代码框外侧。
            _moveCollapsedCaretWithPending(
              EditorPosition(blockId: prev.id, offset: prevEnd),
              const <MarkKind>{},
            );
            return;
          }
        }
        next = prev is IslandBlock
            ? EditorPosition(blockId: prev.id, offset: 0)
            : EditorPosition(
                blockId: prev.id,
                offset: (prev as TextBlock).content.length,
              );
      }
    } else {
      if (offset < len) {
        final after = content.text.substring(offset);
        final step =
            after.characters.isEmpty ? 1 : after.characters.first.length;
        next = pos.copyWith(offset: math.min(offset + step, len));
      } else {
        if (i + 1 < _blocks.length) {
          final nextBlock = _blocks[i + 1];
          if (nextBlock is IslandBlock && !extend) {
            _selectIsland(nextBlock.id);
            return;
          }
          if (nextBlock is TextBlock && wysiwygCollapsed) {
            final nextRight = _marksAtChar(nextBlock.content, 0);
            if (nextRight.contains(MarkKind.inlineCode)) {
              // 跨块落入下一段首 inlineCode 左边界：先落代码框外侧。
              _moveCollapsedCaretWithPending(
                EditorPosition(blockId: nextBlock.id, offset: 0),
                const <MarkKind>{},
              );
              return;
            }
          }
          next = nextBlock is IslandBlock
              ? EditorPosition(blockId: nextBlock.id, offset: 1)
              : EditorPosition(blockId: nextBlock.id, offset: 0);
        }
      }
    }
    if (next == null) {
      // 走不动(段首/段尾)也要中断连续编辑与输入规则回滚窗口:
      // 光标在段尾 mark.end 时画在闭定界符内侧(连续编辑归属),右键预期是走出格式。
      _clearInputRuleUndo();
      if (_lastEditPos != null) {
        _lastEditPos = null;
        notifyListeners();
      }
      return;
    }
    if (extend) {
      updateSelection(EditorSelection(base: sel.base, extent: next));
      return;
    }
    updateSelection(EditorSelection.collapsed(next));
  }
}

extension<T> on T {
  R let<R>(R Function(T) f) => f(this);
}
