import { EditorState, Plugin, PluginKey, TextSelection, NodeSelection, AllSelection } from "prosemirror-state";
import { EditorView, Decoration, DecorationSet } from "prosemirror-view";
import { keymap } from "prosemirror-keymap";
import { history, undo, redo } from "prosemirror-history";
import {
  baseKeymap,
  toggleMark,
  setBlockType,
  wrapIn,
  lift,
  newlineInCode,
  chainCommands,
  exitCode
} from "prosemirror-commands";
import {
  inputRules,
  InputRule,
  textblockTypeInputRule,
  wrappingInputRule
} from "prosemirror-inputrules";
import {
  wrapInList,
  splitListItem,
  liftListItem,
  sinkListItem
} from "prosemirror-schema-list";
import {
  tableEditing,
  columnResizing,
  columnResizingPluginKey,
  updateColumnsOnResize,
  goToNextCell,
  addRowBefore,
  addRowAfter,
  deleteRow,
  addColumnBefore,
  addColumnAfter,
  deleteColumn,
  selectedRect,
  TableMap,
  isInTable
} from "prosemirror-tables";
import { dropCursor } from "prosemirror-dropcursor";
import { gapCursor } from "prosemirror-gapcursor";
import { Slice, Fragment } from "prosemirror-model";
import { AttrStep } from "prosemirror-transform";

import { notesSchema } from "./schema.js";
import {
  parseMarkdownToDoc,
  serializeDocToMarkdown,
  serializeBlockNode,
  computeDefaultTableColumnLayout,
  clampImageRowRatio,
  computeHeadingNumbers,
  formatHeadingNumber,
  hasLeadingHeadingNumber,
  leadingHeadingNumberLength,
  extractOutlineFromDoc,
  computeDocInsertByteOffset
} from "./markdown.js";
import { iconSvg } from "./icons.js";
import { texToMathML } from "./mathml.js";
import { renderMermaidSvg } from "./mermaid.js";
import { tokenizeCode } from "./code_highlight.js";
import {
  copyTextFallback,
  createTextStatsAccumulator,
  addTextToStats,
  finalizeTextStats,
  resolveImageUrl,
  sanitizeLinkUrl,
  utf8Len
} from "./utils.js";

const codeHighlightKey = new PluginKey("zwCodeHighlight");
const headingNumberKey = new PluginKey("zwHeadingNumbers");
const findKey = new PluginKey("zwFind");
const placeholderKey = new PluginKey("zwPlaceholder");

const CODE_LANGUAGES = [
  "plain text", "zig", "typescript", "javascript", "python", "rust", "go",
  "c", "cpp", "swift", "bash", "json", "yaml", "sql", "html", "css", "markdown"
];

const CALLOUT_VARIANTS = [
  { id: "note", label: "信息", icon: "calloutNote" },
  { id: "tip", label: "提示", icon: "calloutTip" },
  { id: "important", label: "重要", icon: "calloutImportant" },
  { id: "warning", label: "注意", icon: "calloutWarning" },
  { id: "caution", label: "警告", icon: "calloutCaution" }
];

function createPlaceholderPlugin() {
  return new Plugin({
    key: placeholderKey,
    props: {
      decorations(state) {
        if (!state.selection.empty) return DecorationSet.empty;
        const { $from } = state.selection;
        if (
          $from.depth === 1 &&
          $from.parent.type.name === "paragraph" &&
          $from.parent.content.size === 0
        ) {
          const pos = $from.before(1);
          return DecorationSet.create(state.doc, [
            Decoration.node(pos, pos + $from.parent.nodeSize, {
              class: "zw-empty-line",
              "data-placeholder": "输入 / 插入块，或直接开始写作…"
            })
          ]);
        }
        return DecorationSet.empty;
      }
    }
  });
}

function createCodeBlockDecorations(node, pos) {
  const decos = [];
  const tokens = tokenizeCode(node.textContent);
  const basePos = pos + 1;
  for (const tok of tokens) {
    decos.push(
      Decoration.inline(basePos + tok.from, basePos + tok.to, { class: tok.cls })
    );
  }
  return decos;
}

function createCodeHighlightDecorations(doc) {
  const decos = [];
  doc.descendants((node, pos) => {
    if (node.type.name === "code_block") {
      const tokens = tokenizeCode(node.textContent);
      const basePos = pos + 1;
      for (const tok of tokens) {
        decos.push(
          Decoration.inline(basePos + tok.from, basePos + tok.to, { class: tok.cls })
        );
      }
      return false;
    }
    return true;
  });
  return DecorationSet.create(doc, decos);
}

export function computeDirtyRanges(tr) {
  if (!tr.docChanged || tr.steps.length === 0) return [];
  const raw = [];
  for (let i = 0; i < tr.mapping.maps.length; i++) {
    const map = tr.mapping.maps[i];
    const rest = tr.mapping.slice(i + 1);
    map.forEach((_oldStart, _oldEnd, newStart, newEnd) => {
      const mappedStart = Math.max(0, rest.map(newStart, -1));
      const mappedEnd = Math.min(tr.doc.content.size, Math.max(mappedStart, rest.map(newEnd, 1)));
      raw.push({ from: mappedStart, to: mappedEnd });
    });
  }
  if (raw.length === 0) return [];
  raw.sort((a, b) => a.from - b.from || a.to - b.to);
  const merged = [raw[0]];
  for (let i = 1; i < raw.length; i++) {
    const prev = merged[merged.length - 1];
    if (raw[i].from <= prev.to + 1) {
      if (raw[i].to > prev.to) prev.to = raw[i].to;
    } else {
      merged.push(raw[i]);
    }
  }
  return merged;
}

const CODE_HIGHLIGHT_INIT_DOC_THRESHOLD = 48000;
const CODE_HIGHLIGHT_SYNC_BUDGET = 24000;
const CODE_HIGHLIGHT_SLICE_BUDGET = 20000;

function buildInitialCodeHighlightState(doc) {
  const defer = doc.content.size > CODE_HIGHLIGHT_INIT_DOC_THRESHOLD;
  const decos = [];
  const pending = [];
  let budgetUsed = 0;
  doc.descendants((node, pos) => {
    if (node.type.name === "code_block") {
      const len = node.textContent.length;
      if (defer && budgetUsed + len > CODE_HIGHLIGHT_SYNC_BUDGET && len > 0) {
        pending.push({ pos, nodeSize: node.nodeSize });
      } else {
        decos.push(...createCodeBlockDecorations(node, pos));
        budgetUsed += len;
      }
      return false;
    }
    return true;
  });
  return {
    decos: DecorationSet.create(doc, decos),
    pending
  };
}

function mapPendingCodeBlocks(pending, mapping) {
  if (!pending || pending.length === 0) return [];
  const out = [];
  for (let i = 0; i < pending.length; i++) {
    const item = pending[i];
    const from = mapping.map(item.pos, 1);
    const to = mapping.map(item.pos + item.nodeSize, -1);
    if (to > from + 1) out.push({ pos: from, nodeSize: to - from });
  }
  return out;
}

function createCodeHighlightPlugin() {
  return new Plugin({
    key: codeHighlightKey,
    state: {
      init(_, state) {
        return buildInitialCodeHighlightState(state.doc);
      },
      apply(tr, prev) {
        const meta = tr.getMeta(codeHighlightKey);
        if (meta && meta.addDecos) {
          let nextDecos = prev.decos;
          if (tr.docChanged) nextDecos = nextDecos.map(tr.mapping, tr.doc);
          if (meta.clearRanges && meta.clearRanges.length) {
            const toRemove = [];
            for (const cr of meta.clearRanges) {
              const found = nextDecos.find(cr.from, cr.to);
              if (found.length) toRemove.push(...found);
            }
            if (toRemove.length) nextDecos = nextDecos.remove(toRemove);
          }
          if (meta.addDecos.length) nextDecos = nextDecos.add(tr.doc, meta.addDecos);
          return {
            decos: nextDecos,
            pending: meta.pending !== undefined ? meta.pending : (tr.docChanged ? mapPendingCodeBlocks(prev.pending, tr.mapping) : prev.pending)
          };
        }
        if (!tr.docChanged) return prev;
        const ranges = computeDirtyRanges(tr);
        let nextDecos = prev.decos.map(tr.mapping, tr.doc);
        let pending = mapPendingCodeBlocks(prev.pending, tr.mapping);
        if (ranges.length === 0) return { decos: nextDecos, pending };
        const toRemove = [];
        const toAdd = [];
        const seenBlocks = new Set();
        for (const range of ranges) {
          // Unconditionally clear mapped decorations across each changed range so
          // converting a code_block into a paragraph/heading cannot leave stale tokens.
          const rangeExisting = nextDecos.find(range.from, range.to);
          if (rangeExisting.length) toRemove.push(...rangeExisting);
          tr.doc.nodesBetween(range.from, range.to, (node, pos) => {
            if (node.type.name === "code_block") {
              if (!seenBlocks.has(pos)) {
                seenBlocks.add(pos);
                const existing = nextDecos.find(pos, pos + node.nodeSize);
                if (existing.length) toRemove.push(...existing);
                toAdd.push(...createCodeBlockDecorations(node, pos));
                // Remove from pending queue if the user just edited it synchronously.
                if (pending.length) {
                  pending = pending.filter((p) => p.pos !== pos);
                }
              }
              return false;
            }
            return true;
          });
        }
        if (toRemove.length) nextDecos = nextDecos.remove(toRemove);
        if (toAdd.length) nextDecos = nextDecos.add(tr.doc, toAdd);
        return { decos: nextDecos, pending };
      }
    },
    props: {
      decorations(state) {
        const st = this.getState(state);
        return st ? st.decos : DecorationSet.empty;
      }
    }
  });
}

function createHeadingNumberDecorations(doc) {
  const entries = computeHeadingNumbers(doc);
  const decos = [];
  let idx = 0;
  let pos = 0;
  for (let i = 0; i < doc.childCount; i++) {
    const child = doc.child(i);
    if (child.type.name === "heading" && idx < entries.length && entries[idx].blockIndex === i) {
      if (!hasLeadingHeadingNumber(child.textContent)) {
        const displayNum = formatHeadingNumber(entries[idx].level, entries[idx].number);
        decos.push(
          Decoration.node(pos, pos + child.nodeSize, { "data-hnum": displayNum })
        );
      }
      idx += 1;
    }
    pos += child.nodeSize;
  }
  return DecorationSet.create(doc, decos);
}

function findHeadingPrefixRange(headingNode, headingPos, prefixLen) {
  if (prefixLen <= 0) return { from: headingPos + 1, to: headingPos + 1 };
  let remaining = prefixLen;
  let offset = 0;
  for (let j = 0; j < headingNode.childCount; j++) {
    const inline = headingNode.child(j);
    if (!inline.isText) return null;
    const textLen = inline.text.length;
    if (remaining <= textLen) {
      return { from: headingPos + 1, to: headingPos + 1 + offset + remaining };
    }
    remaining -= textLen;
    offset += inline.nodeSize;
  }
  return null;
}

function docRangeHasHeading(doc, from, to) {
  let found = false;
  const clampedFrom = Math.max(0, Math.min(from, doc.content.size));
  const clampedTo = Math.max(clampedFrom, Math.min(to, doc.content.size));
  doc.nodesBetween(clampedFrom, clampedTo, (node) => {
    if (found) return false;
    if (node.type.name === "heading") {
      found = true;
      return false;
    }
    return true;
  });
  return found;
}

function transactionTouchesHeading(tr, oldDoc) {
  if (!tr.docChanged) return false;
  for (let i = 0; i < tr.mapping.maps.length; i++) {
    const map = tr.mapping.maps[i];
    const stepDoc = (tr.docs && tr.docs[i]) || oldDoc;
    const toNew = tr.mapping.slice(i + 1);
    let sawRange = false;
    let found = false;
    map.forEach((oldStart, oldEnd, newStart, newEnd) => {
      sawRange = true;
      if (found) return;
      if (docRangeHasHeading(stepDoc, oldStart, oldEnd)) {
        found = true;
        return;
      }
      if (docRangeHasHeading(tr.doc, toNew.map(newStart, -1), toNew.map(newEnd, 1))) {
        found = true;
      }
    });
    if (found) return true;
    // AttrStep / DocAttrStep has an empty StepMap; check targeted node directly.
    if (!sawRange && tr.steps && tr.steps[i] && typeof tr.steps[i].pos === "number") {
      const pos = tr.steps[i].pos;
      if (docRangeHasHeading(stepDoc, pos, pos + 1) || docRangeHasHeading(tr.doc, toNew.map(pos, -1), toNew.map(pos + 1, 1))) {
        return true;
      }
    }
  }
  return false;
}

function createHeadingNumberPlugin() {
  return new Plugin({
    key: headingNumberKey,
    state: {
      init(_, state) {
        return createHeadingNumberDecorations(state.doc);
      },
      apply(tr, prev, oldState) {
        if (!tr.docChanged) return prev;
        if (!transactionTouchesHeading(tr, oldState.doc)) return prev.map(tr.mapping, tr.doc);
        return createHeadingNumberDecorations(tr.doc);
      }
    },
    props: {
      decorations(state) {
        return this.getState(state);
      }
    }
  });
}

function collectDocFindMatches(doc, query, caseSensitive) {
  const matches = [];
  if (!query) return matches;
  const needle = caseSensitive ? query : query.toLowerCase();
  if (!needle) return matches;

  doc.descendants((node, pos) => {
    if (!node.isTextblock) return true;
    const parts = [];
    const map = [];
    node.forEach((child, offset) => {
      if (child.isText) {
        const text = child.text || "";
        for (let i = 0; i < text.length; i++) {
          map.push(pos + 1 + offset + i);
        }
        parts.push(text);
      } else {
        // Inline atom (inline_math / inline_image / hard_break) acts as a single placeholder
        map.push(pos + 1 + offset);
        parts.push("\uFFFC");
      }
    });
    const full = parts.join("");
    const hay = caseSensitive ? full : full.toLowerCase();
    let idx = 0;
    while (idx <= hay.length - needle.length) {
      const found = hay.indexOf(needle, idx);
      if (found === -1) break;
      const from = map[found];
      const to = (found + needle.length < map.length && map[found + needle.length] > from)
        ? map[found + needle.length]
        : (map[found + needle.length - 1] + 1);
      if (typeof from === "number" && typeof to === "number" && to > from) {
        matches.push({ from, to });
      }
      idx = found + Math.max(1, needle.length);
    }
    return false;
  });
  return matches;
}

const FIND_DEFER_DOC_THRESHOLD = 40000;

function createFindPlugin() {
  return new Plugin({
    key: findKey,
    state: {
      init() {
        return { query: "", caseSensitive: false, matches: [], activeIndex: -1, stale: false, decos: DecorationSet.empty };
      },
      apply(tr, prev) {
        const meta = tr.getMeta(findKey);
        if (!meta && !tr.docChanged) return prev;
        const isRefresh = !!(meta && meta.refresh);
        const query = isRefresh ? prev.query : (meta ? meta.query : prev.query);
        const caseSensitive = isRefresh ? prev.caseSensitive : (meta ? !!meta.caseSensitive : prev.caseSensitive);
        if (!query) {
          return { query: "", caseSensitive, matches: [], activeIndex: -1, stale: false, decos: DecorationSet.empty };
        }
        // In large documents, defer full-text find re-scanning while typing or undoing.
        if (!meta && tr.docChanged && tr.doc.content.size > FIND_DEFER_DOC_THRESHOLD) {
          return {
            query,
            caseSensitive,
            matches: prev.matches,
            activeIndex: prev.activeIndex,
            stale: true,
            decos: prev.decos.map(tr.mapping, tr.doc)
          };
        }
        const matches = collectDocFindMatches(tr.doc, query, caseSensitive);
        let activeIndex = meta && typeof meta.activeIndex === "number" ? meta.activeIndex : prev.activeIndex;
        if (matches.length === 0) {
          activeIndex = -1;
        } else if (activeIndex < 0 || activeIndex >= matches.length) {
          activeIndex = 0;
        }
        const decos = matches.map((m, idx) =>
          Decoration.inline(m.from, m.to, {
            class: idx === activeIndex ? "zw-find-match zw-find-match-active" : "zw-find-match"
          })
        );
        return {
          query,
          caseSensitive,
          matches,
          activeIndex,
          stale: false,
          decos: DecorationSet.create(tr.doc, decos)
        };
      }
    },
    props: {
      decorations(state) {
        const st = this.getState(state);
        return st ? st.decos : DecorationSet.empty;
      }
    }
  });
}

function isMarkActive(state, markType) {
  const { from, $from, to, empty } = state.selection;
  if (empty) return !!markType.isInSet(state.storedMarks || $from.marks());
  return state.doc.rangeHasMark(from, to, markType);
}

const CALLOUT_VARIANT_IDS = ["note", "tip", "important", "warning", "caution"];
const FENCE_SPACE_RE = /^ {0,3}(`{3,}|~{3,})([A-Za-z0-9_+#.-]*)\s$/;
const FENCE_ENTER_RE = /^ {0,3}(`{3,}|~{3,})([A-Za-z0-9_+#.-]*)\s*$/;
const MATH_BLOCK_SPACE_RE = /^ {0,3}\$\$\s$/;
const MATH_BLOCK_ENTER_RE = /^ {0,3}\$\$\s*$/;
const MATH_SINGLE_LINE_ENTER_RE = /^ {0,3}\$\$(.+)\$\$\s*$/;
const HR_SPACE_RE = /^ {0,3}(?:-{3,}|\*{3,}|_{3,})\s$/;
const HR_ENTER_RE = /^ {0,3}(?:-{3,}|\*{3,}|_{3,})\s*$/;
const CALLOUT_TOP_SPACE_RE = /^ {0,3}>\s*\[!(note|tip|important|warning|caution)\]\s$/i;
const CALLOUT_TOP_ENTER_RE = /^ {0,3}>\s*\[!(note|tip|important|warning|caution)\]\s*$/i;
const CALLOUT_BQ_SPACE_RE = /^\[!(note|tip|important|warning|caution)\]\s$/i;
const CALLOUT_BQ_ENTER_RE = /^\[!(note|tip|important|warning|caution)\]\s*$/i;

function replaceParagraphWithBlocks(state, $paraPos, replacementNodes, selectFn) {
  const { schema } = state;
  if ($paraPos.parent.type !== schema.nodes.paragraph || $paraPos.depth < 1) return null;
  const nodes = Array.isArray(replacementNodes) ? replacementNodes : [replacementNodes];
  if (nodes.length === 0) return null;
  const frag = Fragment.from(nodes);
  const parentDepth = $paraPos.depth - 1;
  const parent = $paraPos.node(parentDepth);
  const childIndex = $paraPos.index(parentDepth);

  if (parent.canReplace(childIndex, childIndex + 1, frag)) {
    const bStart = $paraPos.before();
    const bEnd = $paraPos.after();
    const tr = state.tr.replaceWith(bStart, bEnd, nodes);
    if (selectFn) selectFn(tr, bStart);
    return { tr, pos: bStart };
  }

  if (
    childIndex === 0 &&
    (parent.type === schema.nodes.list_item || parent.type === schema.nodes.task_item) &&
    parent.childCount === 1 &&
    $paraPos.depth >= 3
  ) {
    const listDepth = $paraPos.depth - 2;
    const listNode = $paraPos.node(listDepth);
    const listParent = $paraPos.node(listDepth - 1);
    const listIdx = $paraPos.index(listDepth - 1);
    const isList =
      listNode.type === schema.nodes.bullet_list ||
      listNode.type === schema.nodes.ordered_list ||
      listNode.type === schema.nodes.task_list;
    if (!isList || !listParent.canReplace(listIdx, listIdx + 1, frag)) return null;

    const itemIndex = $paraPos.index(listDepth);
    const beforeItems = [];
    const afterItems = [];
    listNode.forEach((child, _o, idx) => {
      if (idx < itemIndex) beforeItems.push(child);
      else if (idx > itemIndex) afterItems.push(child);
    });

    const parts = [];
    let targetPos = $paraPos.before(listDepth);
    if (beforeItems.length > 0) {
      const beforeList = listNode.type.create(listNode.attrs, beforeItems);
      parts.push(beforeList);
      targetPos += beforeList.nodeSize;
    }
    parts.push(...nodes);
    if (afterItems.length > 0) {
      const afterAttrs = listNode.type === schema.nodes.ordered_list
        ? { ...listNode.attrs, order: (listNode.attrs.order || 1) + itemIndex + 1 }
        : listNode.attrs;
      parts.push(listNode.type.create(afterAttrs, afterItems));
    }
    const tr = state.tr.replaceWith($paraPos.before(listDepth), $paraPos.after(listDepth), parts);
    if (selectFn) selectFn(tr, targetPos);
    return { tr, pos: targetPos };
  }

  return null;
}

function convertParagraphToFenceBlock(schema, state, $start, prefixEndOffset, langRaw) {
  if ($start.parent.type !== schema.nodes.paragraph) return null;
  const lang = String(langRaw || "").trim();
  const trailingContent = $start.parent.content.cut(prefixEndOffset);
  if (lang.toLowerCase() === "mermaid") {
    if (trailingContent.size > 0) return null;
    const node = schema.nodes.mermaid_block.create({
      code: "flowchart LR\n  A[开始] --> B[结束]",
      viewMode: "split"
    });
    return replaceParagraphWithBlocks(state, $start, node, (tr, pos) => {
      tr.setSelection(selectionForBlock(tr.doc, pos));
    });
  }
  const trailingText = $start.parent.textBetween(prefixEndOffset, $start.parent.content.size);
  const node = schema.nodes.code_block.create(
    { lang, wrap: false, folded: false },
    trailingText ? [schema.text(trailingText)] : []
  );
  return replaceParagraphWithBlocks(state, $start, node, (tr, pos) => {
    tr.setSelection(TextSelection.create(tr.doc, pos + 1));
  });
}

function convertParagraphToMathBlock(schema, state, $start, prefixEndOffset) {
  if ($start.parent.type !== schema.nodes.paragraph) return null;
  if ($start.parent.content.cut(prefixEndOffset).size > 0) return null;
  const mathNode = schema.nodes.math_block.create({ tex: "" });
  const res = replaceParagraphWithBlocks(state, $start, mathNode, (tr, pos) => {
    tr.setSelection(selectionForBlock(tr.doc, pos));
  });
  return res ? { tr: res.tr, mathPos: res.pos } : null;
}

function convertParagraphToSingleLineMathBlock(schema, state, $start, prefixEndOffset, texRaw) {
  if ($start.parent.type !== schema.nodes.paragraph) return null;
  if ($start.parent.content.cut(prefixEndOffset).size > 0) return null;
  const tex = String(texRaw || "").trim();
  if (!tex || $start.parent.textContent.trim() === "$$$$") return null;
  const mathNode = schema.nodes.math_block.create({ tex });
  const para = schema.nodes.paragraph.create();
  return replaceParagraphWithBlocks(state, $start, [mathNode, para], (tr, pos) => {
    const insidePara = Math.min(tr.doc.content.size, pos + 2);
    tr.setSelection(TextSelection.near(tr.doc.resolve(insidePara), 1));
  });
}

function convertParagraphToHorizontalRule(schema, state, $start, prefixEndOffset) {
  if ($start.parent.type !== schema.nodes.paragraph) return null;
  if ($start.parent.content.cut(prefixEndOffset).size > 0) return null;
  const hr = schema.nodes.horizontal_rule.create();
  const para = schema.nodes.paragraph.create();
  return replaceParagraphWithBlocks(state, $start, [hr, para], (tr, pos) => {
    const insidePara = Math.min(tr.doc.content.size, pos + 2);
    tr.setSelection(TextSelection.near(tr.doc.resolve(insidePara), 1));
  });
}

function convertParagraphToCallout(schema, state, $start, prefixEndOffset, variantRaw, insideBlockquote) {
  if ($start.parent.type !== schema.nodes.paragraph) return null;
  const variant = String(variantRaw || "note").toLowerCase();
  if (!CALLOUT_VARIANT_IDS.includes(variant)) return null;
  const afterContent = $start.parent.content.cut(prefixEndOffset);
  const firstPara = schema.nodes.paragraph.create(null, afterContent);

  if (insideBlockquote) {
    if ($start.depth !== 2 || $start.node(1).type !== schema.nodes.blockquote || $start.index(1) !== 0) {
      return null;
    }
    const bq = $start.node(1);
    const extraBlocks = [];
    for (let ci = 1; ci < bq.childCount; ci++) {
      extraBlocks.push(bq.child(ci));
    }
    const bStart = $start.before(1);
    const bEnd = $start.after(1);
    const callout = schema.nodes.callout.create({ variant }, [firstPara, ...extraBlocks]);
    const tr = state.tr.replaceWith(bStart, bEnd, callout);
    tr.setSelection(TextSelection.near(tr.doc.resolve(Math.min(tr.doc.content.size, bStart + 2)), 1));
    return { tr, pos: bStart };
  }

  if ($start.depth !== 1) return null;
  const bStart = $start.before(1);
  const bEnd = $start.after(1);
  const callout = schema.nodes.callout.create({ variant }, [firstPara]);
  const tr = state.tr.replaceWith(bStart, bEnd, callout);
  tr.setSelection(TextSelection.near(tr.doc.resolve(Math.min(tr.doc.content.size, bStart + 2)), 1));
  return { tr, pos: bStart };
}

function hasCodeMarkBeforeCursor(state, $from) {
  const codeMark = state.schema.marks.code;
  if (!codeMark) return false;
  if (codeMark.isInSet(state.storedMarks || $from.marks())) return true;
  let found = false;
  state.doc.nodesBetween($from.start(), $from.pos, (node) => {
    if (found) return false;
    if (node.isInline && node.marks.some((m) => m.type === codeMark)) {
      found = true;
      return false;
    }
    return true;
  });
  return found;
}

export function buildInputRules(schema, callbacks = {}) {
  const rules = [];
  const noCode = { inCodeMark: false };

  // Heading: # .. ######
  rules.push(
    textblockTypeInputRule(/^(#{1,6})\s$/, {
      nodeType: schema.nodes.heading,
      getAttrs: (match) => ({ level: match[1].length }),
      inCodeMark: false
    })
  );
  // Blockquote: >
  rules.push(wrappingInputRule(/^\s*>\s$/, { nodeType: schema.nodes.blockquote, inCodeMark: false }));
  // Task list: - [ ] / - [x] / [ ] / [x] (works at top-level AND right after `- ` created a bullet_list!)
  rules.push(
    new InputRule(/^(?:[-*+]\s+)?\[([ xX])\]\s$/, (state, match, start, end) => {
      const checked = match[1].toLowerCase() === "x";
      const $start = state.doc.resolve(start);
      if ($start.parent.type !== schema.nodes.paragraph) return null;

      // Case 1: top-level paragraph (depth 1) or directly inside blockquote (depth 2)
      if ($start.depth <= 2) {
        const afterContent = $start.parent.content.cut(end - $start.start());
        const newPara = schema.nodes.paragraph.create(null, afterContent);
        const taskItem = schema.nodes.task_item.create({ checked }, [newPara]);
        const taskList = schema.nodes.task_list.create(null, [taskItem]);
        const blockStart = $start.before();
        const blockEnd = $start.after();
        const tr = state.tr.replaceWith(blockStart, blockEnd, taskList);
        const targetPos = Math.min(tr.doc.content.size, blockStart + 3);
        tr.setSelection(TextSelection.near(tr.doc.resolve(targetPos), 1));
        return tr;
      }

      // Case 2: user typed `- ` (turning paragraph into bullet_list > list_item > paragraph) and then `[ ] `
      const parentListItem = $start.node($start.depth - 1);
      const grandList = $start.node($start.depth - 2);
      if (
        parentListItem.type === schema.nodes.list_item &&
        grandList.type === schema.nodes.bullet_list &&
        $start.index($start.depth - 1) === 0
      ) {
        const bulletDepth = $start.depth - 2;
        const itemIndex = $start.index(bulletDepth);
        const bulletStart = $start.before(bulletDepth);
        const bulletEnd = $start.after(bulletDepth);

        const afterContent = $start.parent.content.cut(end - $start.start());
        const newPara = schema.nodes.paragraph.create(null, afterContent);
        const extraBlocks = [];
        for (let ci = 1; ci < parentListItem.childCount; ci++) {
          extraBlocks.push(parentListItem.child(ci));
        }
        const taskItem = schema.nodes.task_item.create({ checked }, [newPara, ...extraBlocks]);
        const taskList = schema.nodes.task_list.create(null, [taskItem]);

        const beforeItems = [];
        const afterItems = [];
        grandList.forEach((child, _o, idx) => {
          if (idx < itemIndex) beforeItems.push(child);
          else if (idx > itemIndex) afterItems.push(child);
        });

        const parts = [];
        let taskOffset = bulletStart;
        if (beforeItems.length > 0) {
          const beforeList = schema.nodes.bullet_list.create(null, beforeItems);
          parts.push(beforeList);
          taskOffset += beforeList.nodeSize;
        }
        parts.push(taskList);
        if (afterItems.length > 0) {
          parts.push(schema.nodes.bullet_list.create(null, afterItems));
        }

        const tr = state.tr.replaceWith(bulletStart, bulletEnd, parts);
        const targetPos = Math.min(tr.doc.content.size, taskOffset + 3);
        tr.setSelection(TextSelection.near(tr.doc.resolve(targetPos), 1));
        return tr;
      }

      return null;
    }, noCode)
  );
  // Bullet list: - / * / +
  rules.push(wrappingInputRule(/^\s*([-*+])\s$/, { nodeType: schema.nodes.bullet_list, inCodeMark: false }));
  // Ordered list: 1.
  rules.push(
    wrappingInputRule(/^(\d+)\.\s$/, {
      nodeType: schema.nodes.ordered_list,
      getAttrs: (match) => ({ order: +match[1] }),
      joinPredicate: (match, node) => node.childCount + node.attrs.order === +match[1],
      inCodeMark: false
    })
  );
  // Horizontal rule: --- / *** / ___ + space (Enter is handled in createBlockMarkdownEnterCommand)
  rules.push(
    new InputRule(HR_SPACE_RE, (state, _match, start, end) => {
      const $start = state.doc.resolve(start);
      const res = convertParagraphToHorizontalRule(schema, state, $start, end - $start.start());
      return res ? res.tr : null;
    }, noCode)
  );
  // Fenced code / mermaid: ```lang<space> / ~~~lang<space>
  rules.push(
    new InputRule(FENCE_SPACE_RE, (state, match, start, end) => {
      const $start = state.doc.resolve(start);
      const res = convertParagraphToFenceBlock(schema, state, $start, end - $start.start(), match[2]);
      return res ? res.tr : null;
    }, noCode)
  );
  // Display math: $$<space>
  rules.push(
    new InputRule(MATH_BLOCK_SPACE_RE, (state, _match, start, end) => {
      const $start = state.doc.resolve(start);
      const res = convertParagraphToMathBlock(schema, state, $start, end - $start.start());
      if (!res) return null;
      setTimeout(() => {
        if (callbacks.onEditMathBlock) callbacks.onEditMathBlock(res.mathPos, "");
      }, 10);
      return res.tr;
    }, noCode)
  );
  // Callout shortcut (top-level): >[!note] / > [!note] + space
  rules.push(
    new InputRule(CALLOUT_TOP_SPACE_RE, (state, match, start, end) => {
      const $start = state.doc.resolve(start);
      const res = convertParagraphToCallout(schema, state, $start, end - $start.start(), match[1], false);
      return res ? res.tr : null;
    }, noCode)
  );
  // Callout shortcut (after `> ` already wrapped paragraph into blockquote): [!note] + space
  rules.push(
    new InputRule(CALLOUT_BQ_SPACE_RE, (state, match, start, end) => {
      const $start = state.doc.resolve(start);
      const res = convertParagraphToCallout(schema, state, $start, end - $start.start(), match[1], true);
      return res ? res.tr : null;
    }, noCode)
  );

  // Inline mark rules (transactional, no regex lookbehind for Safari 16.0-16.3)
  const charBefore = (state, start) => {
    const $start = state.doc.resolve(start);
    return start > $start.start() ? state.doc.textBetween(start - 1, start) : "";
  };

  rules.push(
    new InputRule(/==([^=\n]+)==$/, (state, match, start, end) => {
      const text = match[1];
      if (!text || !text.trim() || charBefore(state, start) === "=") return null;
      const tr = state.tr.replaceWith(start, end, schema.text(text, [schema.marks.highlight.create()]));
      tr.removeStoredMark(schema.marks.highlight);
      return tr;
    }, noCode)
  );
  rules.push(
    new InputRule(/\*\*\*([^*\n]+)\*\*\*$/, (state, match, start, end) => {
      const text = match[1];
      if (!text || !text.trim() || /^\s|\s$/.test(text) || charBefore(state, start) === "*") return null;
      const tr = state.tr.replaceWith(
        start,
        end,
        schema.text(text, [schema.marks.strong.create(), schema.marks.em.create()])
      );
      tr.removeStoredMark(schema.marks.strong);
      tr.removeStoredMark(schema.marks.em);
      return tr;
    }, noCode)
  );
  rules.push(
    new InputRule(/\*\*([^*\n]+)\*\*$/, (state, match, start, end) => {
      const text = match[1];
      if (!text || !text.trim() || /^\s|\s$/.test(text) || charBefore(state, start) === "*") return null;
      const tr = state.tr.replaceWith(start, end, schema.text(text, [schema.marks.strong.create()]));
      tr.removeStoredMark(schema.marks.strong);
      return tr;
    }, noCode)
  );
  rules.push(
    new InputRule(/\*([^*\n]+)\*$/, (state, match, start, end) => {
      const text = match[1];
      if (!text || !text.trim() || /^\s|\s$/.test(text) || charBefore(state, start) === "*") return null;
      const tr = state.tr.replaceWith(start, end, schema.text(text, [schema.marks.em.create()]));
      tr.removeStoredMark(schema.marks.em);
      return tr;
    }, noCode)
  );
  rules.push(
    new InputRule(/___([^_\n]+)___$/, (state, match, start, end) => {
      const text = match[1];
      if (!text || !text.trim() || /^\s|\s$/.test(text) || /[A-Za-z0-9_]/.test(charBefore(state, start))) return null;
      const tr = state.tr.replaceWith(
        start,
        end,
        schema.text(text, [schema.marks.strong.create(), schema.marks.em.create()])
      );
      tr.removeStoredMark(schema.marks.strong);
      tr.removeStoredMark(schema.marks.em);
      return tr;
    }, noCode)
  );
  rules.push(
    new InputRule(/__([^_\n]+)__$/, (state, match, start, end) => {
      const text = match[1];
      if (!text || !text.trim() || /^\s|\s$/.test(text) || /[A-Za-z0-9_]/.test(charBefore(state, start))) return null;
      const tr = state.tr.replaceWith(start, end, schema.text(text, [schema.marks.strong.create()]));
      tr.removeStoredMark(schema.marks.strong);
      return tr;
    }, noCode)
  );
  rules.push(
    new InputRule(/_([^_\n]+)_$/, (state, match, start, end) => {
      const text = match[1];
      if (!text || !text.trim() || /^\s|\s$/.test(text) || /[A-Za-z0-9_]/.test(charBefore(state, start))) return null;
      const tr = state.tr.replaceWith(start, end, schema.text(text, [schema.marks.em.create()]));
      tr.removeStoredMark(schema.marks.em);
      return tr;
    }, noCode)
  );
  rules.push(
    new InputRule(/~~([^~\n]+)~~$/, (state, match, start, end) => {
      const text = match[1];
      if (!text || !text.trim() || charBefore(state, start) === "~") return null;
      const tr = state.tr.replaceWith(start, end, schema.text(text, [schema.marks.strike.create()]));
      tr.removeStoredMark(schema.marks.strike);
      return tr;
    }, noCode)
  );
  rules.push(
    new InputRule(/`([^`\n]+)`$/, (state, match, start, end) => {
      const text = match[1];
      if (!text || charBefore(state, start) === "`") return null;
      const tr = state.tr.replaceWith(start, end, schema.text(text, [schema.marks.code.create()]));
      tr.removeStoredMark(schema.marks.code);
      return tr;
    }, noCode)
  );
  rules.push(
    new InputRule(/\[([^\]]+)\]\(([^)\s]+)\)$/, (state, match, start, end) => {
      const label = match[1];
      const url = match[2];
      if (!sanitizeLinkUrl(url)) return null;
      const tr = state.tr.replaceWith(start, end, schema.text(label, [schema.marks.link.create({ href: url })]));
      tr.removeStoredMark(schema.marks.link);
      return tr;
    }, noCode)
  );
  rules.push(
    new InputRule(/\$([^$\n]+)\$$/, (state, match, start, end) => {
      const tex = (match[1] || "").trim();
      if (!tex) return null;
      if (/^\d/.test(tex) && !/[\\^_=+\-*/]/.test(tex)) return null;
      if (charBefore(state, start) === "$") return null;
      return state.tr.replaceWith(start, end, schema.nodes.inline_math.create({ tex }));
    }, noCode)
  );

  return inputRules({ rules });
}

export function createBlockMarkdownEnterCommand(schema, callbacks = {}) {
  return (state, dispatch) => {
    if (!state.selection.empty) return false;
    const { $from } = state.selection;
    if ($from.parent.type !== schema.nodes.paragraph) return false;
    if (hasCodeMarkBeforeCursor(state, $from)) return false;

    const textBefore = $from.parent.textBetween(0, $from.parentOffset, null, "\ufffc");
    const prefixEndOffset = $from.parentOffset;

    let match = FENCE_ENTER_RE.exec(textBefore);
    if (match) {
      const res = convertParagraphToFenceBlock(schema, state, $from, prefixEndOffset, match[2]);
      if (res) {
        if (dispatch) dispatch(res.tr.scrollIntoView());
        return true;
      }
      return false;
    }

    match = MATH_BLOCK_ENTER_RE.exec(textBefore);
    if (match) {
      const res = convertParagraphToMathBlock(schema, state, $from, prefixEndOffset);
      if (res) {
        if (dispatch) {
          dispatch(res.tr.scrollIntoView());
          setTimeout(() => {
            if (callbacks.onEditMathBlock) callbacks.onEditMathBlock(res.mathPos, "");
          }, 10);
        }
        return true;
      }
      return false;
    }

    match = MATH_SINGLE_LINE_ENTER_RE.exec(textBefore);
    if (match) {
      const res = convertParagraphToSingleLineMathBlock(schema, state, $from, prefixEndOffset, match[1]);
      if (res) {
        if (dispatch) dispatch(res.tr.scrollIntoView());
        return true;
      }
      return false;
    }

    match = HR_ENTER_RE.exec(textBefore);
    if (match) {
      const res = convertParagraphToHorizontalRule(schema, state, $from, prefixEndOffset);
      if (res) {
        if (dispatch) dispatch(res.tr.scrollIntoView());
        return true;
      }
      return false;
    }

    match = CALLOUT_TOP_ENTER_RE.exec(textBefore);
    if (match) {
      const res = convertParagraphToCallout(schema, state, $from, prefixEndOffset, match[1], false);
      if (res) {
        if (dispatch) dispatch(res.tr.scrollIntoView());
        return true;
      }
      return false;
    }

    match = CALLOUT_BQ_ENTER_RE.exec(textBefore);
    if (match) {
      const res = convertParagraphToCallout(schema, state, $from, prefixEndOffset, match[1], true);
      if (res) {
        if (dispatch) dispatch(res.tr.scrollIntoView());
        return true;
      }
      return false;
    }

    return false;
  };
}

export function createRichEnterCommand(schema, callbacks = {}) {
  return chainCommands(
    (state, dispatch) => {
      const { $from } = state.selection;
      if ($from.parent.type === schema.nodes.toggle_summary && $from.depth >= 2) {
        const toggleDepth = $from.depth - 1;
        const togglePos = $from.before(toggleDepth);
        const toggleNode = $from.node(toggleDepth);
        if (dispatch) {
          const tr = state.tr;
          if (!toggleNode.attrs.open) {
            tr.setNodeMarkup(togglePos, null, { ...toggleNode.attrs, open: true });
          }
          const bodyStart = Math.min(tr.doc.content.size, togglePos + 1 + $from.parent.nodeSize + 1);
          tr.setSelection(TextSelection.near(tr.doc.resolve(bodyStart), 1)).scrollIntoView();
          dispatch(tr);
        }
        return true;
      }
      return false;
    },
    (state, dispatch) => {
      const { $from } = state.selection;
      if ($from.parent.type === schema.nodes.table_cell || $from.parent.type === schema.nodes.table_header) {
        if (dispatch) {
          dispatch(state.tr.replaceSelectionWith(schema.nodes.hard_break.create()).scrollIntoView());
        }
        return true;
      }
      return false;
    },
    createBlockMarkdownEnterCommand(schema, callbacks),
    splitListItem(schema.nodes.task_item),
    splitListItem(schema.nodes.list_item),
    newlineInCode
  );
}

export function createRichBackspaceCommand(schema) {
  return (state, dispatch) => {
    const { $from, empty } = state.selection;
    if (empty && $from.parentOffset === 0) {
      if ($from.parent.type === schema.nodes.code_block && $from.parent.content.size === 0) {
        return setBlockType(schema.nodes.paragraph)(state, dispatch);
      }
      if ($from.parent.type === schema.nodes.heading) {
        return setBlockType(schema.nodes.paragraph)(state, dispatch);
      }
      if ($from.depth >= 3 && $from.node($from.depth - 1).type === schema.nodes.task_item && $from.index($from.depth - 1) === 0) {
        return liftListItem(schema.nodes.task_item)(state, dispatch);
      }
      if ($from.depth >= 2 && $from.parent.type === schema.nodes.toggle_summary && $from.parent.content.size === 0) {
        const toggleDepth = $from.depth - 1;
        const togglePos = $from.before(toggleDepth);
        const toggleEnd = $from.after(toggleDepth);
        if (dispatch) {
          const paras = [];
          $from.node(toggleDepth).forEach((child, _o, idx) => {
            if (idx === 0) paras.push(schema.nodes.paragraph.create(null, child.content));
            else paras.push(child);
          });
          const tr = state.tr.replaceWith(togglePos, toggleEnd, paras);
          tr.setSelection(TextSelection.near(tr.doc.resolve(Math.min(tr.doc.content.size, togglePos + 1)), 1));
          dispatch(tr);
        }
        return true;
      }
      if ($from.depth === 2 && $from.node(1).type === schema.nodes.callout && $from.index(1) === 0 && $from.parent.content.size === 0) {
        const cPos = $from.before(1);
        const cEnd = $from.after(1);
        if (dispatch) {
          const blocks = [];
          $from.node(1).forEach((child) => blocks.push(child));
          const tr = state.tr.replaceWith(cPos, cEnd, blocks);
          tr.setSelection(TextSelection.near(tr.doc.resolve(Math.min(tr.doc.content.size, cPos + 1)), 1));
          dispatch(tr);
        }
        return true;
      }
    }
    return false;
  };
}

export function createRichSelectAllCommand(schema) {
  return (state, dispatch) => {
    const { $from, $to, from, to } = state.selection;
    if (
      schema &&
      schema.nodes.code_block &&
      $from.parent.type === schema.nodes.code_block &&
      $to.parent === $from.parent
    ) {
      const start = $from.start();
      const end = $from.end();
      if (start === end) return true;
      if (from !== start || to !== end) {
        if (dispatch) {
          dispatch(state.tr.setSelection(TextSelection.create(state.doc, start, end)));
        }
        return true;
      }
    }
    if (dispatch) {
      dispatch(state.tr.setSelection(new AllSelection(state.doc)));
    }
    return true;
  };
}

export function createCodeBlockShiftTabCommand(schema) {
  return (state, dispatch) => {
    const { $from, $to } = state.selection;
    if ($from.parent.type !== schema.nodes.code_block || $to.parent !== $from.parent) return false;

    const blockStart = $from.start();
    const text = $from.parent.textContent || "";
    const selStart = Math.max(0, state.selection.from - blockStart);
    const selEnd = Math.max(selStart, state.selection.to - blockStart);

    const lineStarts = [];
    let firstLineStart = text.lastIndexOf("\n", Math.max(0, selStart - 1));
    firstLineStart = firstLineStart === -1 ? 0 : firstLineStart + 1;
    let cursor = firstLineStart;
    while (cursor <= text.length) {
      lineStarts.push(cursor);
      const nextNl = text.indexOf("\n", cursor);
      if (nextNl === -1 || nextNl >= selEnd) break;
      cursor = nextNl + 1;
    }

    const deletions = [];
    for (let i = lineStarts.length - 1; i >= 0; i--) {
      const ls = lineStarts[i];
      if (text.startsWith("\t", ls)) deletions.push({ from: blockStart + ls, to: blockStart + ls + 1 });
      else if (text.startsWith("  ", ls)) deletions.push({ from: blockStart + ls, to: blockStart + ls + 2 });
      else if (text.startsWith(" ", ls)) deletions.push({ from: blockStart + ls, to: blockStart + ls + 1 });
    }

    if (deletions.length > 0 && dispatch) {
      const tr = state.tr;
      for (const del of deletions) {
        tr.delete(del.from, del.to);
      }
      dispatch(tr.scrollIntoView());
    }
    return true;
  };
}

function findActiveCodeBlock(state) {
  const { $from } = state.selection;
  for (let d = $from.depth; d >= 0; d--) {
    const node = $from.node(d);
    if (node.type.name === "code_block") {
      return { node, pos: $from.before(d) };
    }
  }
  return null;
}

function findTopLevelBlockPos(state) {
  const { $from } = state.selection;
  if ($from.depth >= 1) {
    return { pos: $from.before(1), node: $from.node(1), end: $from.after(1) };
  }
  if (state.doc.childCount > 0) {
    const lastIdx = state.doc.childCount - 1;
    const last = state.doc.child(lastIdx);
    const end = state.doc.content.size;
    return { pos: end - last.nodeSize, node: last, end };
  }
  return null;
}

function topLevelRangeAt(doc, index) {
  if (typeof index !== "number" || index < 0 || index >= doc.childCount) return null;
  let pos = 0;
  for (let i = 0; i < index; i++) {
    pos += doc.child(i).nodeSize;
  }
  const node = doc.child(index);
  return { pos, end: pos + node.nodeSize, node };
}

function topLevelBlockIndexOf(state) {
  const { $from } = state.selection;
  if ($from.depth >= 1) return $from.index(0);
  return Math.max(0, state.doc.childCount - 1);
}

function getBlockKindName(node) {
  if (!node) return "paragraph";
  if (node.type.name === "heading") return "h" + Math.max(1, Math.min(6, node.attrs.level || 1));
  if (node.type.name === "blockquote") return "quote";
  return node.type.name;
}

function getSelectedBlockKind(state) {
  const { $from } = state.selection;
  for (let d = $from.depth; d >= 1; d--) {
    const n = $from.node(d);
    if (
      n.type.name === "heading" ||
      n.type.name === "callout" ||
      n.type.name === "toggle_block" ||
      n.type.name === "blockquote" ||
      n.type.name === "task_list" ||
      n.type.name === "bullet_list" ||
      n.type.name === "ordered_list" ||
      n.type.name === "code_block"
    ) {
      return getBlockKindName(n);
    }
  }
  return "paragraph";
}

function joinInlineFragments(schema, fragments) {
  const nodes = [];
  fragments.forEach((frag, idx) => {
    if (idx > 0 && frag.size > 0) nodes.push(schema.nodes.hard_break.create());
    frag.forEach((n) => nodes.push(n));
  });
  return Fragment.from(nodes);
}

function extractLinesFromNode(schema, node) {
  const name = node.type.name;
  if (name === "paragraph" || name === "heading") {
    return [{ inline: node.content, blocks: null, checked: false }];
  }
  if (name === "bullet_list" || name === "ordered_list" || name === "task_list") {
    const items = [];
    node.forEach((item) => {
      const firstChild = item.firstChild;
      const inline = firstChild && firstChild.isTextblock ? firstChild.content : Fragment.empty;
      const blocks = [];
      item.forEach((c) => blocks.push(c));
      items.push({ inline, blocks, checked: name === "task_list" ? !!item.attrs.checked : false });
    });
    return items.length > 0 ? items : [{ inline: Fragment.empty, blocks: null, checked: false }];
  }
  if (name === "blockquote" || name === "callout") {
    const items = [];
    node.forEach((child) => {
      if (child.isTextblock) {
        items.push({ inline: child.content, blocks: [child], checked: false });
      } else {
        const sub = extractLinesFromNode(schema, child);
        if (sub) items.push(...sub);
      }
    });
    return items.length > 0 ? items : [{ inline: Fragment.empty, blocks: null, checked: false }];
  }
  if (name === "toggle_block") {
    const items = [];
    node.forEach((child) => {
      if (child.type.name === "toggle_summary") {
        items.push({ inline: child.content, blocks: null, checked: false });
      } else if (child.isTextblock) {
        items.push({ inline: child.content, blocks: [child], checked: false });
      } else {
        const sub = extractLinesFromNode(schema, child);
        if (sub) items.push(...sub);
      }
    });
    return items.length > 0 ? items : [{ inline: Fragment.empty, blocks: null, checked: false }];
  }
  if (name === "code_block" || name === "mermaid_block" || name === "math_block" || name === "html_comment") {
    const raw = name === "mermaid_block"
      ? (node.attrs.code || "")
      : (name === "math_block" ? (node.attrs.tex || "") : (name === "html_comment" ? (node.attrs.text || "") : (node.textContent || "")));
    const lines = raw.split(/\r?\n/);
    return lines.map((line) => ({
      inline: line ? Fragment.from(schema.text(line)) : Fragment.empty,
      blocks: null,
      checked: false
    }));
  }
  if (name === "table") {
    const lines = [];
    node.forEach((row) => {
      const cells = [];
      row.forEach((cell) => cells.push(cell.textContent.trim()));
      const line = cells.join(" | ");
      lines.push({
        inline: line ? Fragment.from(schema.text(line)) : Fragment.empty,
        blocks: null,
        checked: false
      });
    });
    return lines.length > 0 ? lines : [{ inline: Fragment.empty, blocks: null, checked: false }];
  }
  return null;
}

function selectionForBlock(doc, pos) {
  const clamped = Math.max(0, Math.min(doc.content.size, pos));
  const node = doc.nodeAt(clamped);
  if (node && (node.isAtom || node.isLeaf) && NodeSelection.isSelectable(node)) {
    return NodeSelection.create(doc, clamped);
  }
  const insidePos = Math.min(doc.content.size, clamped + 1);
  return TextSelection.near(doc.resolve(insidePos), 1);
}

/**
 * Pure ProseMirror transaction to convert a top-level block into another block type losslessly.
 */
export function turnBlockIntoTransaction(state, blockIndex, kind, arg, opts = {}) {
  const schema = state.schema;
  const info = topLevelRangeAt(state.doc, blockIndex);
  if (!info) return null;
  const { pos, end, node } = info;
  const items = extractLinesFromNode(schema, node);
  if (!items) return null;

  let replacement = null;
  if (kind === "paragraph") {
    replacement = items.map((it) => schema.nodes.paragraph.create(null, it.inline));
  } else if (/^h[1-6]$/.test(kind)) {
    const level = parseInt(kind.slice(1), 10);
    const inline = joinInlineFragments(schema, items.map((it) => it.inline));
    replacement = schema.nodes.heading.create({ level }, inline);
  } else if (kind === "quote" || kind === "blockquote") {
    const quoteBlocks = items.map((it) => schema.nodes.paragraph.create(null, it.inline));
    replacement = schema.nodes.blockquote.create(null, quoteBlocks);
  } else if (kind === "callout") {
    const variant = CALLOUT_VARIANT_IDS.includes(String(arg || "").toLowerCase())
      ? String(arg).toLowerCase()
      : "note";
    const cBlocks = items.map((it) => schema.nodes.paragraph.create(null, it.inline));
    replacement = schema.nodes.callout.create({ variant }, cBlocks);
  } else if (kind === "toggle_block") {
    const summaryInline = items[0] ? items[0].inline : Fragment.empty;
    const bodyItems = items.slice(1);
    const bodyBlocks = bodyItems.length > 0
      ? bodyItems.map((it) => schema.nodes.paragraph.create(null, it.inline))
      : [schema.nodes.paragraph.create()];
    replacement = schema.nodes.toggle_block.create(
      { open: true },
      [schema.nodes.toggle_summary.create(null, summaryInline), ...bodyBlocks]
    );
  } else if (kind === "bullet_list") {
    const listItems = items.map((it) => {
      const content = it.blocks && it.blocks.length > 0
        ? it.blocks
        : [schema.nodes.paragraph.create(null, it.inline)];
      return schema.nodes.list_item.create(null, content);
    });
    replacement = schema.nodes.bullet_list.create(null, listItems);
  } else if (kind === "ordered_list") {
    const listItems = items.map((it) => {
      const content = it.blocks && it.blocks.length > 0
        ? it.blocks
        : [schema.nodes.paragraph.create(null, it.inline)];
      return schema.nodes.list_item.create(null, content);
    });
    replacement = schema.nodes.ordered_list.create({ order: 1 }, listItems);
  } else if (kind === "task_list") {
    const taskItems = items.map((it) => {
      const content = it.blocks && it.blocks.length > 0
        ? it.blocks
        : [schema.nodes.paragraph.create(null, it.inline)];
      return schema.nodes.task_item.create({ checked: !!it.checked }, content);
    });
    replacement = schema.nodes.task_list.create(null, taskItems);
  } else if (kind === "code_block") {
    const plain = items.map((it) => {
      const tmp = schema.nodes.paragraph.create(null, it.inline);
      return tmp.textContent || "";
    }).join("\n");
    const lang = arg !== undefined ? String(arg || "") : (node.type.name === "code_block" ? (node.attrs.lang || "") : "");
    replacement = schema.nodes.code_block.create(
      { lang, wrap: false, folded: false },
      plain ? [schema.text(plain)] : []
    );
  } else {
    return null;
  }

  const tr = state.tr.replaceWith(pos, end, replacement);
  try {
    tr.setSelection(selectionForBlock(tr.doc, pos));
  } catch (_) {}
  return opts.scrollIntoView ? tr.scrollIntoView() : tr;
}

/**
 * Pure ProseMirror transaction to reorder a top-level block from `fromIndex` to gap `toIndex`.
 */
export function moveBlockTransaction(state, fromIndex, toIndex, opts = {}) {
  const { doc } = state;
  const count = doc.childCount;
  if (fromIndex < 0 || fromIndex >= count || toIndex < 0 || toIndex > count) return null;
  if (toIndex === fromIndex || toIndex === fromIndex + 1) return null;

  const fromInfo = topLevelRangeAt(doc, fromIndex);
  if (!fromInfo) return null;
  const insertPos = toIndex >= count ? doc.content.size : topLevelRangeAt(doc, toIndex).pos;

  const tr = state.tr.delete(fromInfo.pos, fromInfo.end);
  const mappedInsert = tr.mapping.map(insertPos);
  tr.insert(mappedInsert, fromInfo.node);
  try {
    tr.setSelection(selectionForBlock(tr.doc, mappedInsert));
  } catch (_) {}
  return opts.scrollIntoView ? tr.scrollIntoView() : tr;
}

/**
 * Pure ProseMirror transaction to duplicate a top-level block immediately below itself.
 */
export function duplicateBlockTransaction(state, blockIndex, opts = {}) {
  const info = topLevelRangeAt(state.doc, blockIndex);
  if (!info) return null;
  const tr = state.tr.insert(info.end, info.node);
  try {
    tr.setSelection(selectionForBlock(tr.doc, info.end));
  } catch (_) {}
  return opts.scrollIntoView ? tr.scrollIntoView() : tr;
}

/**
 * Pure ProseMirror transaction to delete a top-level block (keeping doc non-empty).
 */
export function deleteBlockTransaction(state, blockIndex, opts = {}) {
  const info = topLevelRangeAt(state.doc, blockIndex);
  if (!info) return null;
  const tr = state.doc.childCount === 1
    ? state.tr.replaceWith(info.pos, info.end, state.schema.nodes.paragraph.create())
    : state.tr.delete(info.pos, info.end);
  try {
    if (tr.doc.childCount > 0) {
      const targetPos = info.pos < tr.doc.content.size
        ? info.pos
        : tr.doc.content.size - tr.doc.lastChild.nodeSize;
      tr.setSelection(selectionForBlock(tr.doc, targetPos));
    }
  } catch (_) {}
  return opts.scrollIntoView ? tr.scrollIntoView() : tr;
}

/**
 * Pure ProseMirror transaction to insert an empty paragraph at top-level index `insertIndex`.
 */
export function insertEmptyBlockAtTransaction(state, insertIndex, opts = {}) {
  const { doc, schema } = state;
  const clamped = Math.max(0, Math.min(doc.childCount, insertIndex));
  let pos = 0;
  for (let i = 0; i < clamped; i++) pos += doc.child(i).nodeSize;
  const para = schema.nodes.paragraph.create();
  const tr = state.tr.insert(pos, para);
  const focusPos = Math.min(tr.doc.content.size, pos + 1);
  try {
    tr.setSelection(TextSelection.create(tr.doc, focusPos));
  } catch (_) {}
  return opts.scrollIntoView ? tr.scrollIntoView() : tr;
}

/**
 * Pure ProseMirror transaction to focus the trailing paragraph if one exists,
 * or append a new empty paragraph at the end of the document and focus it.
 */
export function focusOrAppendTrailingParagraphTransaction(state) {
  const { doc, schema } = state;
  const lastChild = doc.lastChild;
  if (!lastChild) {
    const para = schema.nodes.paragraph.create();
    const tr = state.tr.insert(0, para);
    tr.setSelection(TextSelection.create(tr.doc, 1));
    return tr;
  }
  if (lastChild.type === schema.nodes.paragraph) {
    return state.tr.setSelection(TextSelection.create(doc, doc.content.size - 1));
  }
  const para = schema.nodes.paragraph.create();
  const tr = state.tr.insert(doc.content.size, para);
  tr.setSelection(TextSelection.create(tr.doc, doc.content.size + 1));
  return tr;
}

function topLevelIndexFromPos(doc, pos) {
  if (typeof pos !== "number" || pos < 0) return -1;
  let acc = 0;
  for (let i = 0; i < doc.childCount; i++) {
    const child = doc.child(i);
    if (pos === acc) return i;
    acc += child.nodeSize;
  }
  return -1;
}

/**
 * Merge two distinct top-level image_block nodes into a side-by-side image_row.
 */
export function mergeImageBlocksTransaction(state, fromIndex, targetIndex, side = "right") {
  const { doc, schema } = state;
  if (fromIndex === targetIndex) return null;
  const fromInfo = topLevelRangeAt(doc, fromIndex);
  const targetInfo = topLevelRangeAt(doc, targetIndex);
  if (!fromInfo || !targetInfo) return null;
  if (fromInfo.node.type !== schema.nodes.image_block || targetInfo.node.type !== schema.nodes.image_block) {
    return null;
  }
  const fromItem = { src: fromInfo.node.attrs.src || "", alt: fromInfo.node.attrs.alt || "" };
  const targetItem = { src: targetInfo.node.attrs.src || "", alt: targetInfo.node.attrs.alt || "" };
  const items = side === "left" ? [fromItem, targetItem] : [targetItem, fromItem];
  const leftW = side === "left" ? Number(fromInfo.node.attrs.width) : Number(targetInfo.node.attrs.width);
  const rightW = side === "left" ? Number(targetInfo.node.attrs.width) : Number(fromInfo.node.attrs.width);
  const ratio = Number.isFinite(leftW) && leftW >= 60 && Number.isFinite(rightW) && rightW >= 60
    ? clampImageRowRatio((leftW / (leftW + rightW)) * 100)
    : 50;
  const rowNode = schema.nodes.image_row.create({ items, ratio });

  const tr = state.tr.delete(fromInfo.pos, fromInfo.end);
  const mappedStart = tr.mapping.map(targetInfo.pos);
  const mappedEnd = tr.mapping.map(targetInfo.end);
  tr.replaceWith(mappedStart, mappedEnd, rowNode);
  try {
    tr.setSelection(selectionForBlock(tr.doc, mappedStart));
  } catch (_) {}
  return tr;
}

/**
 * Split an image_row at document position `pos` into separate image_block nodes.
 */
export function splitImageRowAtPosTransaction(state, pos) {
  const { doc, schema } = state;
  if (typeof pos !== "number" || pos < 0 || pos >= doc.content.size) return null;
  const node = doc.nodeAt(pos);
  if (!node || node.type !== schema.nodes.image_row) return null;
  const items = Array.isArray(node.attrs.items) ? node.attrs.items : [];
  if (items.length === 0) return null;
  const nodes = items.map((it) =>
    schema.nodes.image_block.create({ src: it.src || "", alt: it.alt || "", width: null })
  );
  const tr = state.tr.replaceWith(pos, pos + node.nodeSize, nodes);
  try {
    tr.setSelection(selectionForBlock(tr.doc, pos));
  } catch (_) {}
  return tr;
}

/**
 * Split a top-level image_row into separate single-line image_block nodes.
 */
export function splitImageRowTransaction(state, blockIndex) {
  const info = topLevelRangeAt(state.doc, blockIndex);
  return info ? splitImageRowAtPosTransaction(state, info.pos) : null;
}

/**
 * Swap the left and right images inside an image_row at `pos` (inverting column ratio).
 */
export function swapImageRowAtPosTransaction(state, pos) {
  const { doc, schema } = state;
  if (typeof pos !== "number" || pos < 0 || pos >= doc.content.size) return null;
  const node = doc.nodeAt(pos);
  if (!node || node.type !== schema.nodes.image_row) return null;
  const items = Array.isArray(node.attrs.items) ? node.attrs.items : [];
  if (items.length < 2) return null;
  const swapped = [items[1], items[0], ...items.slice(2)];
  const nextRatio = clampImageRowRatio(100 - clampImageRowRatio(node.attrs.ratio));
  const tr = state.tr.setNodeMarkup(pos, null, { ...node.attrs, items: swapped, ratio: nextRatio });
  try {
    tr.setSelection(selectionForBlock(tr.doc, pos));
  } catch (_) {}
  return tr;
}

/**
 * Swap the left and right images inside a top-level image_row (inverting column ratio).
 */
export function swapImageRowTransaction(state, blockIndex) {
  const info = topLevelRangeAt(state.doc, blockIndex);
  return info ? swapImageRowAtPosTransaction(state, info.pos) : null;
}

/**
 * Update the left/right column width allocation ratio (20..80) of an image_row at `pos`.
 */
export function setImageRowRatioAtPosTransaction(state, pos, ratio) {
  const { doc, schema } = state;
  if (typeof pos !== "number" || pos < 0 || pos >= doc.content.size) return null;
  const node = doc.nodeAt(pos);
  if (!node || node.type !== schema.nodes.image_row) return null;
  const clamped = clampImageRowRatio(ratio);
  const tr = state.tr.setNodeMarkup(pos, null, { ...node.attrs, ratio: clamped });
  try {
    tr.setSelection(selectionForBlock(tr.doc, pos));
  } catch (_) {}
  return tr;
}

/**
 * Update the left/right column width allocation ratio (20..80) of a top-level image_row.
 */
export function setImageRowRatioTransaction(state, blockIndex, ratio) {
  const info = topLevelRangeAt(state.doc, blockIndex);
  return info ? setImageRowRatioAtPosTransaction(state, info.pos, ratio) : null;
}

/**
 * Remove one image from an image_row at `pos` (unwrapping the remaining image into image_block).
 */
export function removeImageFromRowAtPosTransaction(state, pos, itemIndex) {
  const { doc, schema } = state;
  if (typeof pos !== "number" || pos < 0 || pos >= doc.content.size) return null;
  const node = doc.nodeAt(pos);
  if (!node || node.type !== schema.nodes.image_row) return null;
  const items = Array.isArray(node.attrs.items) ? node.attrs.items : [];
  if (itemIndex < 0 || itemIndex >= items.length) return null;
  const remaining = items.filter((_, idx) => idx !== itemIndex);
  if (remaining.length === 0) {
    const bi = topLevelIndexFromPos(doc, pos);
    if (bi >= 0) return deleteBlockTransaction(state, bi);
    const $pos = doc.resolve(pos);
    const tr = $pos.parent.childCount === 1
      ? state.tr.replaceWith(pos, pos + node.nodeSize, schema.nodes.paragraph.create())
      : state.tr.delete(pos, pos + node.nodeSize);
    try {
      const clamped = Math.max(0, Math.min(tr.doc.content.size, pos));
      tr.setSelection(TextSelection.near(tr.doc.resolve(clamped), clamped < tr.doc.content.size ? 1 : -1));
    } catch (_) {}
    return tr;
  }
  if (remaining.length === 1) {
    const single = schema.nodes.image_block.create({
      src: remaining[0].src || "",
      alt: remaining[0].alt || "",
      width: null
    });
    const tr = state.tr.replaceWith(pos, pos + node.nodeSize, single);
    try {
      tr.setSelection(selectionForBlock(tr.doc, pos));
    } catch (_) {}
    return tr;
  }
  const tr = state.tr.setNodeMarkup(pos, null, { ...node.attrs, items: remaining });
  try {
    tr.setSelection(selectionForBlock(tr.doc, pos));
  } catch (_) {}
  return tr;
}

/**
 * Remove one image from a top-level image_row (unwrapping the remaining image into image_block).
 */
export function removeImageFromRowTransaction(state, blockIndex, itemIndex) {
  const info = topLevelRangeAt(state.doc, blockIndex);
  return info ? removeImageFromRowAtPosTransaction(state, info.pos, itemIndex) : null;
}

/**
 * Update the pixel width (or reset to auto via null) of an inline_image node at `pos`.
 */
export function setInlineImageWidthAtPosTransaction(state, pos, nextWidth) {
  const { doc, schema } = state;
  if (typeof pos !== "number" || pos < 0 || pos >= doc.content.size) return null;
  const node = doc.nodeAt(pos);
  if (!node || node.type !== schema.nodes.inline_image) return null;
  const val = nextWidth && Number.isFinite(Number(nextWidth))
    ? Math.max(60, Math.min(2000, Math.round(Number(nextWidth))))
    : null;
  const tr = node.attrs.width === val
    ? state.tr
    : state.tr.setNodeMarkup(pos, null, { ...node.attrs, width: val });
  try {
    tr.setSelection(NodeSelection.create(tr.doc, pos));
  } catch (_) {}
  return tr;
}

/**
 * Extract one image out of an image_row into a standalone image_block at top-level gap `toGapIndex`.
 */
export function extractImageFromRowTransaction(state, fromRowIndex, itemIndex, toGapIndex) {
  const { doc, schema } = state;
  const info = topLevelRangeAt(doc, fromRowIndex);
  if (!info || info.node.type !== schema.nodes.image_row) return null;
  const items = Array.isArray(info.node.attrs.items) ? info.node.attrs.items : [];
  if (itemIndex < 0 || itemIndex >= items.length || items.length < 2) return null;

  const extracted = items[itemIndex];
  const remaining = items.filter((_, idx) => idx !== itemIndex);
  const insertPos = toGapIndex >= doc.childCount
    ? doc.content.size
    : (topLevelRangeAt(doc, Math.max(0, toGapIndex))?.pos ?? 0);

  const remainNode = remaining.length === 1
    ? schema.nodes.image_block.create({ src: remaining[0].src || "", alt: remaining[0].alt || "", width: null })
    : schema.nodes.image_row.create({ items: remaining, ratio: 50 });
  const extractedNode = schema.nodes.image_block.create({
    src: extracted.src || "",
    alt: extracted.alt || "",
    width: null
  });

  const tr = state.tr.replaceWith(info.pos, info.end, remainNode);
  const mappedInsert = tr.mapping.map(insertPos, toGapIndex > fromRowIndex ? 1 : -1);
  tr.insert(mappedInsert, extractedNode);
  try {
    tr.setSelection(selectionForBlock(tr.doc, mappedInsert));
  } catch (_) {}
  return tr;
}

/**
 * Move one image out of an image_row and merge it with another single image_block.
 */
export function moveRowImageToBlockTransaction(state, fromRowIndex, itemIndex, targetBlockIndex, side = "right") {
  const { doc, schema } = state;
  if (fromRowIndex === targetBlockIndex) return null;
  const fromInfo = topLevelRangeAt(doc, fromRowIndex);
  const targetInfo = topLevelRangeAt(doc, targetBlockIndex);
  if (!fromInfo || !targetInfo) return null;
  if (fromInfo.node.type !== schema.nodes.image_row || targetInfo.node.type !== schema.nodes.image_block) {
    return null;
  }
  const items = Array.isArray(fromInfo.node.attrs.items) ? fromInfo.node.attrs.items : [];
  if (itemIndex < 0 || itemIndex >= items.length || items.length < 2) return null;

  const moved = { src: items[itemIndex].src || "", alt: items[itemIndex].alt || "" };
  const remaining = items.filter((_, idx) => idx !== itemIndex);
  const targetItem = { src: targetInfo.node.attrs.src || "", alt: targetInfo.node.attrs.alt || "" };
  const nextRow = schema.nodes.image_row.create({
    items: side === "left" ? [moved, targetItem] : [targetItem, moved],
    ratio: 50
  });
  const remainNode = remaining.length === 1
    ? schema.nodes.image_block.create({ src: remaining[0].src || "", alt: remaining[0].alt || "", width: null })
    : schema.nodes.image_row.create({ items: remaining, ratio: 50 });

  const tr = state.tr.replaceWith(fromInfo.pos, fromInfo.end, remainNode);
  const mappedStart = tr.mapping.map(targetInfo.pos);
  const mappedEnd = tr.mapping.map(targetInfo.end);
  tr.replaceWith(mappedStart, mappedEnd, nextRow);
  try {
    tr.setSelection(selectionForBlock(tr.doc, mappedStart));
  } catch (_) {}
  return tr;
}

function normalizeTableAlign(align) {
  const norm = String(align || "").trim().toLowerCase();
  return norm === "center" || norm === "right" ? norm : "left";
}

export function setTableColumnAlign(align) {
  const normAlign = normalizeTableAlign(align);
  return (state, dispatch) => {
    if (!isInTable(state)) return false;
    const rect = selectedRect(state);
    const tr = state.tr;
    const seen = new Set();
    for (let row = 0; row < rect.map.height; row++) {
      for (let col = rect.left; col < rect.right; col++) {
        const cellOffset = rect.map.map[row * rect.map.width + col];
        if (seen.has(cellOffset)) continue;
        seen.add(cellOffset);
        const cell = rect.table.nodeAt(cellOffset);
        if (cell && normalizeTableAlign(cell.attrs.align) !== normAlign) {
          tr.setNodeMarkup(rect.tableStart + cellOffset, null, { ...cell.attrs, align: normAlign });
        }
      }
    }
    if (tr.docChanged && dispatch) dispatch(tr);
    return tr.docChanged;
  };
}

export function addTableRowPreservingAlign(rowCommand) {
  return (state, dispatch) => {
    if (!isInTable(state)) return false;
    return rowCommand(state, dispatch ? (tr) => {
      const $from = tr.selection.$from;
      let tableDepth = -1;
      for (let d = $from.depth; d > 0; d--) {
        if ($from.node(d).type.name === "table") {
          tableDepth = d;
          break;
        }
      }
      if (tableDepth > 0) {
        const table = $from.node(tableDepth);
        const tableStart = $from.start(tableDepth);
        const map = TableMap.get(table);
        if (map.height > 0 && map.width > 0) {
          const colAligns = [];
          for (let col = 0; col < map.width; col++) {
            const headerOffset = map.map[col];
            const headerCell = table.nodeAt(headerOffset);
            colAligns.push(normalizeTableAlign(headerCell ? headerCell.attrs.align : "left"));
          }
          const seen = new Set();
          for (let row = 0; row < map.height; row++) {
            for (let col = 0; col < map.width; col++) {
              const cellOffset = map.map[row * map.width + col];
              if (seen.has(cellOffset)) continue;
              seen.add(cellOffset);
              const cell = table.nodeAt(cellOffset);
              const targetAlign = colAligns[col];
              if (cell && normalizeTableAlign(cell.attrs.align) !== targetAlign) {
                tr.setNodeMarkup(tableStart + cellOffset, null, { ...cell.attrs, align: targetAlign });
              }
            }
          }
        }
      }
      dispatch(tr);
    } : undefined);
  };
}

export function createTableAlignNormalizePlugin() {
  return new Plugin({
    appendTransaction(transactions, _oldState, newState) {
      if (!transactions.some((tr) => tr.docChanged)) return null;
      let tr = null;
      newState.doc.descendants((node, pos) => {
        if (node.type.name === "table") {
          const map = TableMap.get(node);
          if (map.height > 0 && map.width > 0) {
            const colAligns = [];
            for (let col = 0; col < map.width; col++) {
              const headerOffset = map.map[col];
              const headerCell = node.nodeAt(headerOffset);
              colAligns.push(normalizeTableAlign(headerCell ? headerCell.attrs.align : "left"));
            }
            const seen = new Set();
            for (let row = 0; row < map.height; row++) {
              for (let col = 0; col < map.width; col++) {
                const cellOffset = map.map[row * map.width + col];
                if (seen.has(cellOffset)) continue;
                seen.add(cellOffset);
                const cell = node.nodeAt(cellOffset);
                const targetAlign = colAligns[col];
                if (cell && normalizeTableAlign(cell.attrs.align) !== targetAlign) {
                  tr = tr || newState.tr;
                  tr.setNodeMarkup(pos + 1 + cellOffset, null, { ...cell.attrs, align: targetAlign });
                }
              }
            }
          }
          return false;
        }
        return true;
      });
      return tr && tr.docChanged ? tr : null;
    }
  });
}

export function getActiveTableColumnAlign(state) {
  if (!isInTable(state)) return null;
  const rect = selectedRect(state);
  if (rect.map.height <= 0 || rect.map.width <= 0 || rect.left >= rect.right) return null;
  let shared = null;
  for (let col = rect.left; col < rect.right; col++) {
    const headerOffset = rect.map.map[col];
    const headerCell = rect.table.nodeAt(headerOffset);
    const align = normalizeTableAlign(headerCell ? headerCell.attrs.align : "left");
    if (shared === null) shared = align;
    else if (shared !== align) return null;
  }
  return shared;
}

export function createRichEditor(mountEl, callbacks = {}) {
  const schema = notesSchema;
  let lineEnding = "\n";
  let trailingNewline = false;
  let isReadOnly = false;
  let view = null;
  let lastCodeKey = "";
  let codeHighlightTimer = null;
  let findRefreshTimer = null;
  let lastHistoryDepth = 120;
  const readOnlyListeners = new Set();
  let defaultCodeWrap = false;
  const codeBlockWrapSyncs = new Set();

  function cancelDeferredHighlight() {
    if (codeHighlightTimer) {
      clearTimeout(codeHighlightTimer);
      codeHighlightTimer = null;
    }
  }

  function cancelFindRefresh() {
    if (findRefreshTimer) {
      clearTimeout(findRefreshTimer);
      findRefreshTimer = null;
    }
  }

  function scheduleDeferredCodeHighlight() {
    cancelDeferredHighlight();
    if (!view) return;
    const st = codeHighlightKey.getState(view.state);
    if (!st || !st.pending || st.pending.length === 0) return;
    codeHighlightTimer = setTimeout(() => {
      codeHighlightTimer = null;
      if (!view) return;
      const curSt = codeHighlightKey.getState(view.state);
      if (!curSt || !curSt.pending || curSt.pending.length === 0) return;
      const remaining = [];
      const addDecos = [];
      const clearRanges = [];
      let budget = 0;
      for (let i = 0; i < curSt.pending.length; i++) {
        const entry = curSt.pending[i];
        if (budget >= CODE_HIGHLIGHT_SLICE_BUDGET) {
          remaining.push(entry);
          continue;
        }
        const node = view.state.doc.nodeAt(entry.pos);
        if (!node || node.type.name !== "code_block") continue;
        clearRanges.push({ from: entry.pos, to: entry.pos + node.nodeSize });
        addDecos.push(...createCodeBlockDecorations(node, entry.pos));
        budget += Math.max(1, node.textContent.length);
      }
      if (addDecos.length > 0 || remaining.length !== curSt.pending.length) {
        const tr = view.state.tr
          .setMeta("addToHistory", false)
          .setMeta(codeHighlightKey, { addDecos, clearRanges, pending: remaining });
        view.dispatch(tr);
      }
      if (remaining.length > 0) {
        scheduleDeferredCodeHighlight();
      }
    }, 16);
  }

  function scheduleDeferredFindRefresh() {
    cancelFindRefresh();
    findRefreshTimer = setTimeout(() => {
      findRefreshTimer = null;
      if (!view) return;
      const st = findKey.getState(view.state);
      if (!st || !st.query || !st.stale) return;
      view.dispatch(view.state.tr.setMeta("addToHistory", false).setMeta(findKey, { refresh: true }));
    }, 160);
  }

  function ensureSelectionVisible() {
    if (!view) return;
    const scroller = getScrollContainer();
    if (!scroller) return;
    const { from } = view.state.selection;
    let targetEl = null;
    try {
      const domAt = view.domAtPos(from);
      targetEl = domAt.node.nodeType === 1 ? domAt.node : domAt.node.parentElement;
    } catch (_) {}
    if (!targetEl || !targetEl.isConnected || !targetEl.getBoundingClientRect) return;
    const elRect = targetEl.getBoundingClientRect();
    const scRect = scroller.getBoundingClientRect();
    if (elRect.bottom < scRect.top + 20 || elRect.top > scRect.bottom - 20) {
      targetEl.scrollIntoView({ block: "center", inline: "nearest" });
    }
  }

  const getLibraryId = () => (callbacks.getLibraryId ? callbacks.getLibraryId() : "");
  const getScrollContainer = () =>
    (callbacks.getScrollContainer ? callbacks.getScrollContainer() : (mountEl && mountEl.closest ? mountEl.closest(".zw-scroll") : null));

  function getTopLevelDom(index) {
    if (!view || typeof index !== "number" || index < 0) return null;
    const children = view.dom && view.dom.children;
    if (!children || index >= children.length) return null;
    return children[index];
  }

  function focusPreservingScroll() {
    if (!view) return;
    const scroller = getScrollContainer();
    const prevTop = scroller ? scroller.scrollTop : 0;
    const prevLeft = scroller ? scroller.scrollLeft : 0;
    view.focus();
    if (scroller) {
      if (scroller.scrollTop !== prevTop) scroller.scrollTop = prevTop;
      if (scroller.scrollLeft !== prevLeft) scroller.scrollLeft = prevLeft;
    }
  }

  function selectionInsideNode(state, pos, node) {
    const { from, to } = state.selection;
    return from >= pos && to <= pos + node.nodeSize;
  }

  function dispatchAnchored(tr, opts = {}) {
    if (!view || !tr) return;
    const scroller = getScrollContainer();
    const prevTop = scroller ? scroller.scrollTop : 0;
    const prevLeft = scroller ? scroller.scrollLeft : 0;
    let anchorEl = opts.anchorEl || null;
    if (!anchorEl && typeof opts.anchorBlockIndex === "number") {
      anchorEl = getTopLevelDom(opts.anchorBlockIndex);
    } else if (!anchorEl && typeof opts.anchorPos === "number") {
      try {
        const d = view.nodeDOM(opts.anchorPos);
        if (d && d.nodeType === 1) anchorEl = d;
      } catch (_) {}
    }
    const beforeTop = anchorEl && anchorEl.getBoundingClientRect ? anchorEl.getBoundingClientRect().top : null;

    view.dispatch(tr);

    if (scroller) {
      let landedEl = opts.landedEl || null;
      if (!landedEl && typeof opts.landedBlockIndex === "number") {
        landedEl = getTopLevelDom(opts.landedBlockIndex);
      } else if (!landedEl && typeof opts.landedPos === "number") {
        try {
          const d = view.nodeDOM(opts.landedPos);
          if (d && d.nodeType === 1) landedEl = d;
        } catch (_) {}
      } else if (!landedEl && anchorEl && anchorEl.isConnected) {
        landedEl = anchorEl;
      }

      if (beforeTop !== null && landedEl && landedEl.isConnected && landedEl.getBoundingClientRect) {
        const afterTop = landedEl.getBoundingClientRect().top;
        const delta = afterTop - beforeTop;
        if (Number.isFinite(delta) && Math.abs(delta) > 0.5) {
          scroller.scrollTop = Math.max(0, scroller.scrollTop + delta);
        }
      } else {
        scroller.scrollTop = prevTop;
      }
      if (scroller.scrollLeft !== prevLeft) scroller.scrollLeft = prevLeft;

      if (opts.ensureVisible && landedEl && landedEl.isConnected && landedEl.getBoundingClientRect) {
        const elRect = landedEl.getBoundingClientRect();
        const scRect = scroller.getBoundingClientRect();
        const pad = 28;
        if (elRect.bottom < scRect.top + pad) {
          scroller.scrollTop = Math.max(0, scroller.scrollTop + (elRect.top - scRect.top - pad));
        } else if (elRect.top > scRect.bottom - pad) {
          scroller.scrollTop = Math.max(0, scroller.scrollTop + (elRect.bottom - scRect.bottom + pad));
        }
      }
    }

    if (opts.focus) {
      focusPreservingScroll();
    }
  }

  function emitActiveCode(state) {
    const active = findActiveCodeBlock(state);
    const next = active
      ? { active: true, wrap: !!active.node.attrs.wrap, folded: !!active.node.attrs.folded }
      : { active: false, wrap: false, folded: false };
    const key = `${next.active}:${next.wrap}:${next.folded}`;
    if (key !== lastCodeKey) {
      lastCodeKey = key;
      if (callbacks.onActiveCodeChanged) callbacks.onActiveCodeChanged(next);
    }
  }

  function buildNodeViews() {
    return {
      code_block(node, editorView, getPos) {
        const dom = document.createElement("div");
        dom.className = "zw-code-card";
        let manualWrap = null;
        const effectiveWrap = () => (manualWrap !== null ? manualWrap : defaultCodeWrap || !!node.attrs.wrap);
        dom.setAttribute("data-wrap", effectiveWrap() ? "true" : "false");
        dom.setAttribute("data-folded", node.attrs.folded ? "true" : "false");
        let showLines = true;

        const header = document.createElement("div");
        header.className = "zw-code-header";
        header.contentEditable = "false";

        // Language selector dropdown (filterable + custom input)
        const langWrap = document.createElement("div");
        langWrap.className = "zw-code-lang-wrap";

        const langBtn = document.createElement("button");
        langBtn.type = "button";
        langBtn.className = "zw-code-lang-btn";
        langBtn.disabled = isReadOnly;
        const langIcon = document.createElement("span");
        langIcon.className = "zw-code-term-icon";
        langIcon.innerHTML = iconSvg("terminal", 13);
        const langLabel = document.createElement("span");
        langLabel.textContent = node.attrs.lang || "plain text";
        const langCaret = document.createElement("span");
        langCaret.className = "zw-code-lang-caret";
        langCaret.innerHTML = iconSvg("chevronDown", 11);
        langBtn.appendChild(langIcon);
        langBtn.appendChild(langLabel);
        langBtn.appendChild(langCaret);

        const langMenu = document.createElement("div");
        langMenu.className = "zw-code-lang-menu";
        langMenu.hidden = true;

        const langFilter = document.createElement("input");
        langFilter.type = "text";
        langFilter.className = "zw-code-lang-filter";
        langFilter.placeholder = "搜索或输入语言…";
        const langList = document.createElement("div");
        langList.className = "zw-code-lang-list";

        const applyLang = (nextLang) => {
          const val = (nextLang === "plain text" ? "" : String(nextLang || "")).trim();
          closeLangMenu();
          langLabel.textContent = val || "plain text";
          const pos = getPos();
          if (typeof pos !== "number") return;
          const cur = editorView.state.doc.nodeAt(pos);
          if (!cur) return;
          const tr = editorView.state.tr.setNodeMarkup(pos, null, { ...cur.attrs, lang: val });
          if (!selectionInsideNode(editorView.state, pos, cur)) {
            try { tr.setSelection(selectionForBlock(tr.doc, pos)); } catch (_) {}
          }
          dispatchAnchored(tr, { anchorEl: dom, focus: true });
        };

        const renderLangList = (filterText) => {
          const q = String(filterText || "").trim().toLowerCase();
          langList.innerHTML = "";
          const filtered = CODE_LANGUAGES.filter((l) => !q || l.includes(q));
          filtered.forEach((l) => {
            const opt = document.createElement("button");
            opt.type = "button";
            opt.className = "zw-code-lang-opt";
            opt.setAttribute("data-active", (l === (node.attrs.lang || "plain text")) ? "true" : "false");
            opt.textContent = l;
            opt.addEventListener("mousedown", (e) => {
              e.preventDefault();
              e.stopPropagation();
              applyLang(l);
            });
            langList.appendChild(opt);
          });
          if (q && !CODE_LANGUAGES.includes(q)) {
            const custom = document.createElement("button");
            custom.type = "button";
            custom.className = "zw-code-lang-opt";
            custom.textContent = `使用 "${q}"`;
            custom.addEventListener("mousedown", (e) => {
              e.preventDefault();
              e.stopPropagation();
              applyLang(q);
            });
            langList.appendChild(custom);
          }
        };

        langMenu.appendChild(langFilter);
        langMenu.appendChild(langList);

        let openLangTimer = 0;
        const closeLangMenu = () => {
          if (openLangTimer) {
            clearTimeout(openLangTimer);
            openLangTimer = 0;
          }
          langMenu.hidden = true;
          langMenu.removeAttribute("data-placement");
          dom.classList.remove("zw-menu-open");
          document.removeEventListener("mousedown", onOutsideLang);
        };
        const onOutsideLang = (ev) => {
          if (!langWrap.contains(ev.target)) closeLangMenu();
        };

        langBtn.addEventListener("mousedown", (e) => {
          if (e.button !== 0) return;
          e.preventDefault();
          e.stopPropagation();
          if (isReadOnly) return;
          if (!langMenu.hidden) {
            closeLangMenu();
            return;
          }
          langFilter.value = "";
          renderLangList("");
          const scroller = getScrollContainer();
          const scrollerRect = scroller && scroller.getBoundingClientRect ? scroller.getBoundingClientRect() : null;
          const scrollTop = scrollerRect ? scrollerRect.top : 0;
          const scrollBottom = scrollerRect ? scrollerRect.bottom : (window.innerHeight || 0);
          const btnRect = langBtn.getBoundingClientRect();
          if (scrollBottom - btnRect.bottom < 220 && btnRect.top - scrollTop > 220) {
            langMenu.setAttribute("data-placement", "top");
          } else {
            langMenu.removeAttribute("data-placement");
          }
          dom.classList.add("zw-menu-open");
          langMenu.hidden = false;
          if (openLangTimer) clearTimeout(openLangTimer);
          openLangTimer = setTimeout(() => {
            openLangTimer = 0;
            if (langMenu.hidden) return;
            langFilter.focus();
            document.addEventListener("mousedown", onOutsideLang);
          }, 0);
        });
        langFilter.addEventListener("input", () => renderLangList(langFilter.value));
        langFilter.addEventListener("keydown", (e) => {
          e.stopPropagation();
          if (e.key === "Enter") {
            e.preventDefault();
            applyLang(langFilter.value);
          } else if (e.key === "Escape") {
            e.preventDefault();
            closeLangMenu();
            focusPreservingScroll();
          }
        });
        langFilter.addEventListener("mousedown", (e) => e.stopPropagation());

        langWrap.appendChild(langBtn);
        langWrap.appendChild(langMenu);
        header.appendChild(langWrap);

        const tools = document.createElement("div");
        tools.className = "zw-code-tools";

        const linesBtn = document.createElement("button");
        linesBtn.type = "button";
        linesBtn.className = "zw-mini-btn zw-mini-icon-btn";
        linesBtn.title = "显示/隐藏行号";
        linesBtn.innerHTML = iconSvg("hash", 13);
        linesBtn.setAttribute("data-active", "true");

        const wrapBtn = document.createElement("button");
        wrapBtn.type = "button";
        wrapBtn.className = "zw-mini-btn zw-mini-icon-btn";
        wrapBtn.title = "自动换行";
        wrapBtn.innerHTML = iconSvg("wrap", 13);
        wrapBtn.setAttribute("data-active", effectiveWrap() ? "true" : "false");
        wrapBtn.addEventListener("mousedown", (e) => e.preventDefault());
        wrapBtn.addEventListener("click", (e) => {
          e.stopPropagation();
          if (isReadOnly) return;
          const pos = getPos();
          if (typeof pos !== "number") return;
          const cur = editorView.state.doc.nodeAt(pos);
          if (!cur) return;
          const nextWrap = !effectiveWrap();
          manualWrap = nextWrap;
          const tr = editorView.state.tr.setNodeMarkup(pos, null, { ...cur.attrs, wrap: nextWrap });
          if (!selectionInsideNode(editorView.state, pos, cur)) {
            try { tr.setSelection(selectionForBlock(tr.doc, pos)); } catch (_) {}
          }
          dispatchAnchored(tr, { anchorEl: dom });
        });

        const foldBtn = document.createElement("button");
        foldBtn.type = "button";
        foldBtn.className = "zw-mini-btn zw-mini-icon-btn";
        foldBtn.title = node.attrs.folded ? "展开代码" : "折叠代码";
        foldBtn.setAttribute("aria-label", foldBtn.title);
        foldBtn.innerHTML = iconSvg(node.attrs.folded ? "unfold" : "fold", 13);
        foldBtn.setAttribute("data-active", node.attrs.folded ? "true" : "false");
        foldBtn.addEventListener("mousedown", (e) => e.preventDefault());
        foldBtn.addEventListener("click", (e) => {
          e.stopPropagation();
          if (isReadOnly) return;
          const pos = getPos();
          if (typeof pos !== "number") return;
          const cur = editorView.state.doc.nodeAt(pos);
          if (!cur) return;
          const tr = editorView.state.tr.setNodeMarkup(pos, null, { ...cur.attrs, folded: !cur.attrs.folded });
          if (!selectionInsideNode(editorView.state, pos, cur)) {
            try { tr.setSelection(selectionForBlock(tr.doc, pos)); } catch (_) {}
          }
          dispatchAnchored(tr, { anchorEl: dom });
        });

        const downloadBtn = document.createElement("button");
        downloadBtn.type = "button";
        downloadBtn.className = "zw-mini-btn zw-mini-icon-btn";
        downloadBtn.title = "下载为 .txt 文件";
        downloadBtn.setAttribute("aria-label", "下载为 .txt 文件");
        downloadBtn.innerHTML = iconSvg("download", 13);
        downloadBtn.addEventListener("mousedown", (e) => e.preventDefault());
        downloadBtn.addEventListener("click", (e) => {
          e.stopPropagation();
          const pos = getPos();
          const cur = typeof pos === "number" ? editorView.state.doc.nodeAt(pos) : node;
          if (callbacks.onDownloadCodeBlock) {
            callbacks.onDownloadCodeBlock(cur ? cur.textContent : "", cur ? (cur.attrs.lang || "") : "");
          }
        });

        const copyBtn = document.createElement("button");
        copyBtn.type = "button";
        copyBtn.className = "zw-mini-btn zw-mini-icon-btn";
        copyBtn.title = "复制代码";
        copyBtn.innerHTML = iconSvg("copy", 13);
        copyBtn.addEventListener("mousedown", (e) => e.preventDefault());
        copyBtn.addEventListener("click", (e) => {
          e.stopPropagation();
          const pos = getPos();
          const cur = typeof pos === "number" ? editorView.state.doc.nodeAt(pos) : node;
          copyTextFallback(cur ? cur.textContent : "");
          copyBtn.innerHTML = iconSvg("check", 13);
          copyBtn.setAttribute("data-active", "true");
          setTimeout(() => {
            copyBtn.innerHTML = iconSvg("copy", 13);
            copyBtn.setAttribute("data-active", "false");
          }, 1200);
        });

        tools.appendChild(linesBtn);
        tools.appendChild(wrapBtn);
        tools.appendChild(foldBtn);
        const appEl = document.getElementById("zw-app");
        if (appEl && appEl.getAttribute("data-doc-kind") === "scratchpad") {
          const sendBtn = document.createElement("button");
          sendBtn.type = "button";
          sendBtn.className = "zw-mini-btn zw-btn-send-term";
          sendBtn.title = "发送到当前活跃终端";
          sendBtn.textContent = "发送到终端";
          sendBtn.addEventListener("mousedown", (e) => e.preventDefault());
          sendBtn.addEventListener("click", (e) => {
            e.stopPropagation();
            const pos = getPos();
            const cur = typeof pos === "number" ? editorView.state.doc.nodeAt(pos) : node;
            const payload = { type: "send_code_to_terminal", code: cur ? cur.textContent : "" };
            try {
              window.webkit?.messageHandlers?.zwNotes?.postMessage(JSON.stringify(payload));
              window.__zwNotesTestSink?.(payload);
            } catch (_) {}
          });
          tools.appendChild(sendBtn);
        }
        tools.appendChild(downloadBtn);
        tools.appendChild(copyBtn);
        header.appendChild(tools);
        dom.appendChild(header);

        const editorWrap = document.createElement("div");
        editorWrap.className = "zw-code-editor-wrap";
        const lineGutter = document.createElement("div");
        lineGutter.className = "zw-code-lines";
        lineGutter.contentEditable = "false";

        let lastLineCount = -1;
        const syncLines = (text) => {
          const count = Math.max(1, String(text || "").split("\n").length);
          if (count === lastLineCount) return;
          lastLineCount = count;
          const arr = [];
          for (let i = 1; i <= count; i++) arr.push(String(i));
          lineGutter.textContent = arr.join("\n");
        };
        syncLines(node.textContent || "");

        linesBtn.addEventListener("mousedown", (e) => e.preventDefault());
        linesBtn.addEventListener("click", (e) => {
          e.stopPropagation();
          showLines = !showLines;
          lineGutter.hidden = !showLines;
          linesBtn.setAttribute("data-active", showLines ? "true" : "false");
          dom.setAttribute("data-lines", showLines ? "true" : "false");
        });

        const pre = document.createElement("pre");
        pre.className = "zw-code-pre";
        const code = document.createElement("code");
        pre.appendChild(code);
        editorWrap.appendChild(lineGutter);
        editorWrap.appendChild(pre);
        dom.appendChild(editorWrap);
        dom.setAttribute("data-lines", "true");

        const syncCodeRo = () => {
          langBtn.disabled = isReadOnly;
          if (isReadOnly) closeLangMenu();
        };
        const syncCodeWrap = () => {
          const active = effectiveWrap();
          dom.setAttribute("data-wrap", active ? "true" : "false");
          wrapBtn.setAttribute("data-active", active ? "true" : "false");
        };
        readOnlyListeners.add(syncCodeRo);
        codeBlockWrapSyncs.add(syncCodeWrap);

        return {
          dom,
          contentDOM: code,
          update(nextNode) {
            if (nextNode.type !== node.type) return false;
            node = nextNode;
            syncCodeWrap();
            dom.setAttribute("data-folded", node.attrs.folded ? "true" : "false");
            foldBtn.setAttribute("data-active", node.attrs.folded ? "true" : "false");
            foldBtn.title = node.attrs.folded ? "展开代码" : "折叠代码";
            foldBtn.setAttribute("aria-label", foldBtn.title);
            foldBtn.innerHTML = iconSvg(node.attrs.folded ? "unfold" : "fold", 13);
            langBtn.disabled = isReadOnly;
            langLabel.textContent = node.attrs.lang || "plain text";
            syncLines(node.textContent || "");
            return true;
          },
          destroy() {
            readOnlyListeners.delete(syncCodeRo);
            codeBlockWrapSyncs.delete(syncCodeWrap);
            if (openLangTimer) {
              clearTimeout(openLangTimer);
              openLangTimer = 0;
            }
            document.removeEventListener("mousedown", onOutsideLang);
          },
          stopEvent(event) {
            return header.contains(event.target) || lineGutter.contains(event.target);
          },
          ignoreMutation(mutation) {
            if (mutation.type === "selection") {
              return header.contains(mutation.target) || lineGutter.contains(mutation.target);
            }
            return !code.contains(mutation.target);
          }
        };
      },

      callout(node, editorView, getPos) {
        const dom = document.createElement("div");
        dom.className = "zw-callout";
        dom.setAttribute("data-variant", node.attrs.variant || "note");

        const iconWrap = document.createElement("div");
        iconWrap.className = "zw-callout-icon-wrap";
        iconWrap.contentEditable = "false";

        const iconBtn = document.createElement("button");
        iconBtn.type = "button";
        iconBtn.className = "zw-callout-icon-btn";
        iconBtn.title = "点击切换高亮块颜色";
        const variantIconName = (v) => {
          const found = CALLOUT_VARIANTS.find((it) => it.id === v);
          return found ? found.icon : "calloutNote";
        };
        iconBtn.innerHTML = iconSvg(variantIconName(node.attrs.variant || "note"), 16);

        const picker = document.createElement("div");
        picker.className = "zw-callout-picker";
        picker.hidden = true;

        const closePicker = () => {
          picker.hidden = true;
          dom.classList.remove("zw-menu-open");
          document.removeEventListener("mousedown", onOutsidePicker);
        };
        const onOutsidePicker = (ev) => {
          if (!iconWrap.contains(ev.target)) closePicker();
        };

        CALLOUT_VARIANTS.forEach((v) => {
          const dot = document.createElement("button");
          dot.type = "button";
          dot.className = "zw-callout-dot";
          dot.setAttribute("data-variant", v.id);
          dot.title = v.label;
          dot.innerHTML = iconSvg(v.icon, 13);
          dot.addEventListener("mousedown", (e) => {
            e.preventDefault();
            e.stopPropagation();
            closePicker();
            if (isReadOnly) return;
            const pos = getPos();
            if (typeof pos !== "number") return;
            const cur = editorView.state.doc.nodeAt(pos);
            if (!cur) return;
            const tr = editorView.state.tr.setNodeMarkup(pos, null, { ...cur.attrs, variant: v.id });
            if (!selectionInsideNode(editorView.state, pos, cur)) {
              try { tr.setSelection(selectionForBlock(tr.doc, pos)); } catch (_) {}
            }
            dispatchAnchored(tr, { anchorEl: dom });
          });
          picker.appendChild(dot);
        });

        iconBtn.addEventListener("mousedown", (e) => {
          e.preventDefault();
          e.stopPropagation();
          if (isReadOnly) return;
          if (!picker.hidden) {
            closePicker();
            return;
          }
          dom.classList.add("zw-menu-open");
          picker.hidden = false;
          setTimeout(() => document.addEventListener("mousedown", onOutsidePicker), 0);
        });

        iconWrap.appendChild(iconBtn);
        iconWrap.appendChild(picker);

        const body = document.createElement("div");
        body.className = "zw-callout-body";
        dom.appendChild(iconWrap);
        dom.appendChild(body);

        return {
          dom,
          contentDOM: body,
          update(nextNode) {
            if (nextNode.type !== node.type) return false;
            node = nextNode;
            const v = node.attrs.variant || "note";
            dom.setAttribute("data-variant", v);
            iconBtn.innerHTML = iconSvg(variantIconName(v), 16);
            return true;
          },
          destroy() {
            document.removeEventListener("mousedown", onOutsidePicker);
          },
          stopEvent(event) {
            return iconWrap.contains(event.target);
          },
          ignoreMutation(mutation) {
            if (mutation.type === "attributes" && mutation.target === dom) return true;
            return iconWrap.contains(mutation.target);
          }
        };
      },

      toggle_block(node, editorView, getPos) {
        const dom = document.createElement("div");
        dom.className = "zw-toggle-card";
        dom.setAttribute("data-open", node.attrs.open ? "true" : "false");

        const btn = document.createElement("button");
        btn.type = "button";
        btn.className = "zw-toggle-btn";
        btn.contentEditable = "false";
        btn.title = "展开/折叠";
        btn.innerHTML = iconSvg(node.attrs.open ? "chevronDown" : "chevronRight", 14);
        btn.addEventListener("mousedown", (e) => {
          e.preventDefault();
          e.stopPropagation();
          const curOpen = dom.getAttribute("data-open") !== "false";
          const nextOpen = !curOpen;
          if (isReadOnly) {
            dom.setAttribute("data-open", nextOpen ? "true" : "false");
            btn.innerHTML = iconSvg(nextOpen ? "chevronDown" : "chevronRight", 14);
            return;
          }
          const pos = getPos();
          if (typeof pos !== "number") return;
          const cur = editorView.state.doc.nodeAt(pos);
          if (!cur) return;
          const tr = editorView.state.tr.setNodeMarkup(pos, null, { ...cur.attrs, open: nextOpen });
          if (!nextOpen || !selectionInsideNode(editorView.state, pos, cur)) {
            try {
              tr.setSelection(TextSelection.near(tr.doc.resolve(Math.min(tr.doc.content.size, pos + 2)), 1));
            } catch (_) {}
          }
          dispatchAnchored(tr, { anchorEl: dom });
        });

        const inner = document.createElement("div");
        inner.className = "zw-toggle-inner";
        dom.appendChild(btn);
        dom.appendChild(inner);

        return {
          dom,
          contentDOM: inner,
          update(nextNode) {
            if (nextNode.type !== node.type) return false;
            node = nextNode;
            dom.setAttribute("data-open", node.attrs.open ? "true" : "false");
            btn.innerHTML = iconSvg(node.attrs.open ? "chevronDown" : "chevronRight", 14);
            return true;
          },
          stopEvent(event) {
            return event.target === btn || btn.contains(event.target);
          },
          ignoreMutation(mutation) {
            return mutation.target === btn || btn.contains(mutation.target);
          }
        };
      },

      table(node, editorView, getPos) {
        const card = document.createElement("div");
        card.className = "zw-table-card";

        const scrollWrap = document.createElement("div");
        scrollWrap.className = "zw-table-scroll";
        const tableEl = document.createElement("table");
        tableEl.className = "zw-table";
        const colgroup = document.createElement("colgroup");
        const tbody = document.createElement("tbody");
        tableEl.appendChild(colgroup);
        tableEl.appendChild(tbody);
        scrollWrap.appendChild(tableEl);
        card.appendChild(scrollWrap);

        const hasExplicitColWidths = (tblNode) => {
          let found = false;
          if (!tblNode || tblNode.childCount === 0) return false;
          const firstRow = tblNode.firstChild;
          if (!firstRow) return false;
          firstRow.forEach((cell) => {
            if (cell.attrs && Array.isArray(cell.attrs.colwidth) && cell.attrs.colwidth.some((w) => w > 0)) {
              found = true;
            }
          });
          return found;
        };

        const syncTableColumns = (tblNode) => {
          if (hasExplicitColWidths(tblNode)) {
            const layout = computeDefaultTableColumnLayout(tblNode);
            updateColumnsOnResize(tblNode, colgroup, tableEl, 110);
            if (!tableEl.style.width) {
              const curMin = parseFloat(tableEl.style.minWidth) || 0;
              if (layout.totalMinWidthPx > curMin) {
                tableEl.style.minWidth = layout.totalMinWidthPx + "px";
              }
            }
            return;
          }
          const layout = computeDefaultTableColumnLayout(tblNode);
          let nextCol = colgroup.firstChild;
          for (let c = 0; c < layout.percents.length; c++) {
            const cssW = layout.percents[c].toFixed(2) + "%";
            if (!nextCol) {
              const colEl = document.createElement("col");
              colEl.style.width = cssW;
              colgroup.appendChild(colEl);
            } else {
              if (nextCol.style.width !== cssW) nextCol.style.width = cssW;
              nextCol = nextCol.nextSibling;
            }
          }
          while (nextCol) {
            const after = nextCol.nextSibling;
            colgroup.removeChild(nextCol);
            nextCol = after;
          }
          tableEl.style.width = "100%";
          tableEl.style.minWidth = layout.totalMinWidthPx + "px";
        };

        syncTableColumns(node);

        const addColBtn = document.createElement("button");
        addColBtn.type = "button";
        addColBtn.className = "zw-table-add-col";
        addColBtn.contentEditable = "false";
        addColBtn.title = "在右侧添加一列";
        addColBtn.setAttribute("aria-label", "在右侧添加一列");
        addColBtn.innerHTML = iconSvg("plus", 12);
        addColBtn.hidden = isReadOnly;

        const addRowBtn = document.createElement("button");
        addRowBtn.type = "button";
        addRowBtn.className = "zw-table-add-row";
        addRowBtn.contentEditable = "false";
        addRowBtn.title = "在下方添加一行";
        addRowBtn.setAttribute("aria-label", "在下方添加一行");
        addRowBtn.innerHTML = iconSvg("plus", 12);
        addRowBtn.hidden = isReadOnly;

        const focusTableEdgeCell = (kind) => {
          const tablePos = getPos();
          if (typeof tablePos !== "number") return false;
          const tbl = editorView.state.doc.nodeAt(tablePos);
          if (!tbl || tbl.childCount === 0) return false;
          const targetRowIdx = kind === "col" ? 0 : tbl.childCount - 1;
          let rowOffset = 1;
          for (let r = 0; r < targetRowIdx; r++) rowOffset += tbl.child(r).nodeSize;
          const row = tbl.child(targetRowIdx);
          if (!row || row.childCount === 0) return false;
          let cellOffset = rowOffset + 1;
          for (let c = 0; c < row.childCount - 1; c++) cellOffset += row.child(c).nodeSize;
          const targetPos = tablePos + cellOffset + 1;
          const tr = editorView.state.tr.setSelection(TextSelection.near(editorView.state.doc.resolve(targetPos), 1));
          editorView.dispatch(tr);
          return true;
        };

        addColBtn.addEventListener("mousedown", (e) => {
          e.preventDefault();
          e.stopPropagation();
          if (isReadOnly) return;
          if (focusTableEdgeCell("col")) {
            addColumnAfter(editorView.state, editorView.dispatch);
            focusPreservingScroll();
          }
        });

        addRowBtn.addEventListener("mousedown", (e) => {
          e.preventDefault();
          e.stopPropagation();
          if (isReadOnly) return;
          if (focusTableEdgeCell("row")) {
            addTableRowPreservingAlign(addRowAfter)(editorView.state, editorView.dispatch);
            focusPreservingScroll();
          }
        });

        card.appendChild(addColBtn);
        card.appendChild(addRowBtn);

        const syncTableRo = () => {
          addColBtn.hidden = isReadOnly;
          addRowBtn.hidden = isReadOnly;
        };
        readOnlyListeners.add(syncTableRo);

        return {
          dom: card,
          contentDOM: tbody,
          update(nextNode) {
            if (nextNode.type !== node.type) return false;
            node = nextNode;
            syncTableColumns(node);
            syncTableRo();
            return true;
          },
          destroy() {
            readOnlyListeners.delete(syncTableRo);
          },
          stopEvent(event) {
            return addColBtn.contains(event.target) || addRowBtn.contains(event.target);
          },
          ignoreMutation(mutation) {
            if (addColBtn.contains(mutation.target) || addRowBtn.contains(mutation.target)) return true;
            if (mutation.target === colgroup || colgroup.contains(mutation.target)) return true;
            if (mutation.type === "attributes" && mutation.target === tableEl) return true;
            return false;
          }
        };
      },

      mermaid_block(node, editorView, getPos) {
        const dom = document.createElement("div");
        dom.className = "zw-mermaid-card";
        dom.contentEditable = "false";

        const header = document.createElement("div");
        header.className = "zw-code-header";
        const title = document.createElement("span");
        title.textContent = "Mermaid 图表";
        title.style.fontWeight = "600";
        header.appendChild(title);

        const tools = document.createElement("div");
        tools.className = "zw-code-tools";
        const modeBtn = document.createElement("button");
        modeBtn.type = "button";
        modeBtn.className = "zw-mini-btn";

        const stage = document.createElement("div");
        stage.className = "zw-mermaid-stage";
        let lastRenderedCode = node.attrs.code || "";
        let rendered = false;
        let observer = null;
        const paintMermaid = (code) => {
          rendered = true;
          lastRenderedCode = code;
          stage.innerHTML = renderMermaidSvg(code);
        };
        const shouldDeferMermaid =
          editorView.state.doc.childCount >= 180 &&
          typeof IntersectionObserver === "function";
        if (shouldDeferMermaid) {
          stage.textContent = "Mermaid 图表（滚动至此自动渲染）";
          observer = new IntersectionObserver((entries) => {
            if (entries.some((e) => e.isIntersecting)) {
              if (observer) {
                observer.disconnect();
                observer = null;
              }
              if (!rendered) paintMermaid(node.attrs.code || "");
            }
          }, { root: getScrollContainer(), rootMargin: "320px 0px" });
          observer.observe(dom);
        } else {
          paintMermaid(lastRenderedCode);
        }
        let renderTimer = null;

        const srcArea = document.createElement("textarea");
        srcArea.className = "zw-mermaid-source";
        srcArea.value = lastRenderedCode;
        srcArea.disabled = isReadOnly;

        const syncMode = () => {
          const vm = node.attrs.viewMode || "preview";
          const showSrc = !isReadOnly && vm !== "preview";
          modeBtn.hidden = isReadOnly;
          modeBtn.textContent = showSrc ? "隐藏源码" : "编辑源码";
          srcArea.hidden = !showSrc;
          srcArea.disabled = isReadOnly;
        };
        syncMode();

        modeBtn.addEventListener("click", (e) => {
          e.stopPropagation();
          if (isReadOnly) return;
          const pos = getPos();
          if (typeof pos !== "number") return;
          const cur = editorView.state.doc.nodeAt(pos);
          if (!cur) return;
          const nextMode = (cur.attrs.viewMode || "preview") === "preview" ? "split" : "preview";
          const tr = editorView.state.tr.setNodeMarkup(pos, null, { ...cur.attrs, viewMode: nextMode });
          try { tr.setSelection(selectionForBlock(tr.doc, pos)); } catch (_) {}
          dispatchAnchored(tr, { anchorEl: dom });
          if (nextMode !== "preview") setTimeout(() => srcArea.focus({ preventScroll: true }), 10);
        });

        srcArea.addEventListener("input", () => {
          const nextCode = srcArea.value;
          if (renderTimer) clearTimeout(renderTimer);
          renderTimer = setTimeout(() => {
            renderTimer = null;
            if (!rendered || lastRenderedCode !== nextCode) {
              paintMermaid(nextCode);
            }
          }, 120);
          const pos = getPos();
          if (typeof pos !== "number") return;
          const cur = editorView.state.doc.nodeAt(pos);
          if (!cur) return;
          editorView.dispatch(
            editorView.state.tr.setNodeMarkup(pos, null, { ...cur.attrs, code: nextCode })
          );
        });

        tools.appendChild(modeBtn);
        header.appendChild(tools);
        dom.appendChild(header);
        dom.appendChild(stage);
        dom.appendChild(srcArea);

        readOnlyListeners.add(syncMode);

        return {
          dom,
          update(nextNode) {
            if (nextNode.type !== node.type) return false;
            node = nextNode;
            const nextCode = node.attrs.code || "";
            if (document.activeElement !== srcArea) {
              if (srcArea.value !== nextCode) srcArea.value = nextCode;
              if (rendered && lastRenderedCode !== nextCode) {
                if (renderTimer) {
                  clearTimeout(renderTimer);
                  renderTimer = null;
                }
                paintMermaid(nextCode);
              } else if (!rendered) {
                lastRenderedCode = nextCode;
              }
            }
            syncMode();
            return true;
          },
          destroy() {
            readOnlyListeners.delete(syncMode);
            if (observer) {
              observer.disconnect();
              observer = null;
            }
            if (renderTimer) {
              clearTimeout(renderTimer);
              renderTimer = null;
            }
          },
          stopEvent(event) {
            return event.target === srcArea || tools.contains(event.target);
          },
          ignoreMutation() {
            return true;
          }
        };
      },

      math_block(node, _editorView, getPos) {
        const dom = document.createElement("div");
        dom.className = "zw-math-block";
        dom.contentEditable = "false";
        dom.setAttribute("data-tex", node.attrs.tex || "");
        try {
          dom.innerHTML = texToMathML(node.attrs.tex || "", true);
        } catch (_) {
          dom.textContent = node.attrs.tex || "";
        }
        dom.addEventListener("click", (e) => {
          if (isReadOnly) return;
          e.stopPropagation();
          const pos = getPos();
          if (typeof pos === "number" && callbacks.onEditMathBlock) {
            callbacks.onEditMathBlock(pos, node.attrs.tex || "", dom.getBoundingClientRect());
          }
        });
        return {
          dom,
          update(nextNode) {
            if (nextNode.type !== node.type) return false;
            const prevTex = node.attrs.tex || "";
            node = nextNode;
            const nextTex = node.attrs.tex || "";
            if (prevTex !== nextTex) {
              dom.setAttribute("data-tex", nextTex);
              try {
                dom.innerHTML = texToMathML(nextTex, true);
              } catch (_) {
                dom.textContent = nextTex;
              }
            }
            return true;
          },
          ignoreMutation() {
            return true;
          }
        };
      },

      inline_math(node, _editorView, getPos) {
        const dom = document.createElement("span");
        dom.className = "zw-math-inline";
        dom.contentEditable = "false";
        dom.setAttribute("data-tex", node.attrs.tex || "");
        try {
          dom.innerHTML = texToMathML(node.attrs.tex || "", false);
        } catch (_) {
          dom.textContent = node.attrs.tex || "";
        }
        dom.addEventListener("click", (e) => {
          if (isReadOnly) return;
          e.stopPropagation();
          const pos = getPos();
          if (typeof pos === "number" && callbacks.onEditInlineMath) {
            callbacks.onEditInlineMath(pos, node.attrs.tex || "", dom.getBoundingClientRect());
          }
        });
        return {
          dom,
          update(nextNode) {
            if (nextNode.type !== node.type) return false;
            const prevTex = node.attrs.tex || "";
            node = nextNode;
            const nextTex = node.attrs.tex || "";
            if (prevTex !== nextTex) {
              dom.setAttribute("data-tex", nextTex);
              try {
                dom.innerHTML = texToMathML(nextTex, false);
              } catch (_) {
                dom.textContent = nextTex;
              }
            }
            return true;
          },
          ignoreMutation() {
            return true;
          }
        };
      },

      image_block(node, editorView, getPos) {
        const dom = document.createElement("div");
        dom.className = "zw-image-card";
        dom.contentEditable = "false";

        const frame = document.createElement("div");
        frame.className = "zw-image-frame";

        const media = document.createElement("div");
        media.className = "zw-image-media";

        const img = document.createElement("img");
        img.loading = "lazy";
        img.decoding = "async";
        img.src = resolveImageUrl(node.attrs.src || "", getLibraryId());
        img.alt = node.attrs.alt || "";
        img.draggable = false;
        img.title = isReadOnly ? "双击放大预览" : "双击放大预览，拖动可与其他图片并排显示";
        img.addEventListener("click", (e) => {
          e.stopPropagation();
          const pos = getPos();
          if (typeof pos === "number") {
            try {
              const tr = editorView.state.tr.setSelection(NodeSelection.create(editorView.state.doc, pos));
              dispatchAnchored(tr, { anchorEl: dom, focus: !isReadOnly });
            } catch (_) {}
          }
        });
        img.addEventListener("dblclick", (e) => {
          e.preventDefault();
          e.stopPropagation();
          if (callbacks.onOpenLightbox) {
            callbacks.onOpenLightbox(img.src, node.attrs.alt || node.attrs.src || "");
          }
        });
        img.addEventListener("mousedown", (e) => {
          if (e.button === 0) e.preventDefault();
          if (e.button !== 0 || isReadOnly || !callbacks.onStartImageDrag) return;
          const pos = getPos();
          const blockIndex = topLevelIndexFromPos(editorView.state.doc, pos);
          if (blockIndex < 0) return;
          callbacks.onStartImageDrag({
            kind: "image_block",
            blockIndex,
            src: img.src,
            alt: node.attrs.alt || "",
            sourceEl: dom,
            startEvent: e
          });
        });
        media.appendChild(img);
        frame.appendChild(media);

        const applyWidthStyle = (w) => {
          if (w && Number.isFinite(Number(w)) && Number(w) >= 60) {
            frame.style.width = `${Math.round(Number(w))}px`;
            img.style.width = "100%";
          } else {
            frame.style.width = "";
            img.style.width = "";
          }
        };
        applyWidthStyle(node.attrs.width);

        const commitWidth = (nextWidth) => {
          if (isReadOnly) return;
          const pos = getPos();
          if (typeof pos !== "number") return;
          const cur = editorView.state.doc.nodeAt(pos);
          if (!cur) return;
          const val = nextWidth && Number.isFinite(Number(nextWidth))
            ? Math.max(80, Math.min(2000, Math.round(Number(nextWidth))))
            : null;
          const tr = cur.attrs.width === val
            ? editorView.state.tr
            : editorView.state.tr.setNodeMarkup(pos, null, { ...cur.attrs, width: val });
          try { tr.setSelection(NodeSelection.create(tr.doc, pos)); } catch (_) {}
          dispatchAnchored(tr, { anchorEl: dom, focus: true });
        };

        // Top-right hover preset bar (50% / 75% / 100% / Lightbox)
        const toolbar = document.createElement("div");
        toolbar.className = "zw-img-toolbar";
        const presets = [
          { label: "50%", ratio: 0.5 },
          { label: "75%", ratio: 0.75 },
          { label: "100%", ratio: 1.0 }
        ];
        const presetBtns = [];
        presets.forEach((p) => {
          const btn = document.createElement("button");
          btn.type = "button";
          btn.className = "zw-img-tool-btn";
          btn.textContent = p.label;
          btn.title = `缩放至 ${p.label}`;
          btn.hidden = isReadOnly;
          btn.addEventListener("mousedown", (e) => {
            e.preventDefault();
            e.stopPropagation();
            if (isReadOnly) return;
            if (p.ratio >= 1.0) {
              commitWidth(null);
            } else {
              const containerW = Math.max(240, dom.clientWidth || 720);
              commitWidth(Math.round(containerW * p.ratio));
            }
          });
          presetBtns.push(btn);
          toolbar.appendChild(btn);
        });

        const zoomBtn = document.createElement("button");
        zoomBtn.type = "button";
        zoomBtn.className = "zw-img-tool-btn zw-img-tool-icon";
        zoomBtn.title = "大图预览";
        zoomBtn.innerHTML = iconSvg("zoomIn", 13);
        zoomBtn.addEventListener("mousedown", (e) => {
          e.preventDefault();
          e.stopPropagation();
          if (callbacks.onOpenLightbox) {
            callbacks.onOpenLightbox(img.src, node.attrs.alt || node.attrs.src || "");
          }
        });
        toolbar.appendChild(zoomBtn);
        frame.appendChild(toolbar);

        // Live dimension badge shown during drag resize
        const badge = document.createElement("div");
        badge.className = "zw-img-size-badge";
        badge.hidden = true;
        frame.appendChild(badge);

        // Four-corner proportional drag-resize handles (nw / ne / sw / se)
        let activeBlockResizeCleanup = null;
        const cornerHandles = ["nw", "ne", "sw", "se"].map((corner) => {
          const h = document.createElement("div");
          h.className = `zw-img-corner zw-img-corner-${corner}`;
          h.setAttribute("data-corner", corner);
          h.title = "拖动四角等比缩放图片";
          h.hidden = isReadOnly;
          h.addEventListener("mousedown", (e) => {
            if (e.button !== 0 || isReadOnly) return;
            e.preventDefault();
            e.stopPropagation();
            if (activeBlockResizeCleanup) activeBlockResizeCleanup();
            const startX = e.clientX;
            const startY = e.clientY;
            const frameRect = frame.getBoundingClientRect();
            const startW = frameRect.width || img.naturalWidth || 360;
            const startH = frameRect.height || img.naturalHeight || 240;
            const aspect = startH > 0 ? startW / startH : 1;
            const dragAspect = Math.max(0.4, Math.min(3.0, aspect));
            const maxW = Math.max(200, dom.clientWidth || 820);
            const signX = corner === "ne" || corner === "se" ? 1 : -1;
            const signY = corner === "sw" || corner === "se" ? 1 : -1;
            const cursor = corner === "nw" || corner === "se" ? "nwse-resize" : "nesw-resize";
            let latestW = Math.round(startW);
            let moved = false;

            frame.classList.add("zw-img-resizing");
            document.body.style.cursor = cursor;
            badge.textContent = `${latestW} × ${Math.max(1, Math.round(latestW / aspect))}`;
            badge.hidden = false;

            const onMove = (ev) => {
              // Centered single image: horizontal edge moves at half width delta, vertical scales by aspect ratio
              const deltaX = (ev.clientX - startX) * signX * 2;
              const deltaY = (ev.clientY - startY) * signY * dragAspect;
              const delta = Math.abs(deltaX) >= Math.abs(deltaY) ? deltaX : deltaY;
              const nextW = Math.max(80, Math.min(maxW, Math.round(startW + delta)));
              if (nextW !== latestW) moved = true;
              latestW = nextW;
              applyWidthStyle(latestW);
              badge.textContent = `${latestW} × ${Math.max(1, Math.round(latestW / aspect))}`;
            };
            const cleanup = () => {
              window.removeEventListener("mousemove", onMove, true);
              window.removeEventListener("mouseup", onUp, true);
              document.body.style.cursor = "";
              frame.classList.remove("zw-img-resizing");
              badge.hidden = true;
              if (activeBlockResizeCleanup === cleanup) activeBlockResizeCleanup = null;
            };
            const onUp = () => {
              cleanup();
              if (!moved) {
                const pos = getPos();
                if (typeof pos === "number") {
                  try {
                    const tr = editorView.state.tr.setSelection(NodeSelection.create(editorView.state.doc, pos));
                    dispatchAnchored(tr, { anchorEl: dom, focus: true });
                  } catch (_) {}
                }
                return;
              }
              const naturalW = img.naturalWidth || 0;
              const resetToAuto = latestW >= maxW - 4 && (naturalW === 0 || naturalW >= maxW - 4);
              commitWidth(resetToAuto ? null : latestW);
            };
            activeBlockResizeCleanup = cleanup;
            window.addEventListener("mousemove", onMove, true);
            window.addEventListener("mouseup", onUp, true);
          });
          frame.appendChild(h);
          return h;
        });

        dom.appendChild(frame);

        const cap = document.createElement("div");
        cap.className = "zw-image-caption";
        cap.contentEditable = isReadOnly ? "false" : "true";
        cap.textContent = node.attrs.alt || "";
        let syncingCap = false;
        cap.addEventListener("keydown", (e) => {
          if (e.key === "Enter") {
            e.preventDefault();
            cap.blur();
          }
        });
        cap.addEventListener("input", () => {
          const nextAlt = (cap.textContent || "").replace(/\r?\n/g, " ").trim();
          img.alt = nextAlt;
          const pos = getPos();
          if (typeof pos !== "number") return;
          const cur = editorView.state.doc.nodeAt(pos);
          if (!cur) return;
          syncingCap = true;
          try {
            dispatchAnchored(
              editorView.state.tr.setNodeMarkup(pos, null, { ...cur.attrs, alt: nextAlt }),
              { anchorEl: dom }
            );
          } finally {
            syncingCap = false;
          }
        });
        dom.appendChild(cap);

        const syncImageRo = () => {
          img.title = isReadOnly ? "双击放大预览" : "双击放大预览，拖动可与其他图片并排显示";
          cap.contentEditable = isReadOnly ? "false" : "true";
          cornerHandles.forEach((h) => { h.hidden = isReadOnly; });
          presetBtns.forEach((b) => { b.hidden = isReadOnly; });
        };
        readOnlyListeners.add(syncImageRo);

        return {
          dom,
          update(nextNode) {
            if (nextNode.type !== node.type) return false;
            node = nextNode;
            const resolved = resolveImageUrl(node.attrs.src || "", getLibraryId());
            if (img.getAttribute("src") !== resolved) img.src = resolved;
            img.alt = node.attrs.alt || "";
            applyWidthStyle(node.attrs.width);
            syncImageRo();
            if (!syncingCap && cap.textContent !== (node.attrs.alt || "")) {
              cap.textContent = node.attrs.alt || "";
            }
            return true;
          },
          destroy() {
            if (activeBlockResizeCleanup) activeBlockResizeCleanup();
            readOnlyListeners.delete(syncImageRo);
          },
          stopEvent(event) {
            return (
              event.target === cap ||
              media.contains(event.target) ||
              toolbar.contains(event.target) ||
              cornerHandles.some((h) => h.contains(event.target))
            );
          },
          ignoreMutation() {
            return true;
          }
        };
      },

      image_row(node, editorView, getPos) {
        const dom = document.createElement("div");
        dom.className = "zw-image-row";
        dom.contentEditable = "false";

        const slots = [];
        let currentRatio = clampImageRowRatio(node.attrs.ratio);

        const divider = document.createElement("div");
        divider.className = "zw-image-row-divider";
        divider.title = "拖动调整左右列宽比例，双击恢复 50% / 50%";
        divider.hidden = isReadOnly;

        const applyRowRatio = (ratio) => {
          currentRatio = clampImageRowRatio(ratio);
          const rightPct = 100 - currentRatio;
          dom.style.gridTemplateColumns = `minmax(0, ${currentRatio}fr) minmax(0, ${rightPct}fr)`;
          dom.setAttribute("data-ratio", String(currentRatio));
          divider.style.left = `calc((100% - 12px) * ${currentRatio / 100} + 6px)`;
          slots.forEach((slot) => {
            if (slot.resetBtn) slot.resetBtn.hidden = isReadOnly || currentRatio === 50;
          });
        };

        const showRatioBadges = (ratio) => {
          const leftPct = clampImageRowRatio(ratio);
          const rightPct = 100 - leftPct;
          if (slots[0]) {
            slots[0].badge.textContent = `${leftPct}%`;
            slots[0].badge.hidden = false;
          }
          if (slots[1]) {
            slots[1].badge.textContent = `${rightPct}%`;
            slots[1].badge.hidden = false;
          }
        };

        const hideRatioBadges = () => {
          slots.forEach((slot) => {
            slot.badge.hidden = true;
            slot.frame.classList.remove("zw-img-resizing");
          });
          dom.classList.remove("zw-row-resizing");
        };

        const commitRowRatio = (nextRatio) => {
          if (isReadOnly) return;
          const pos = getPos();
          if (typeof pos !== "number") return;
          const tr = setImageRowRatioAtPosTransaction(editorView.state, pos, nextRatio);
          if (tr) dispatchAnchored(tr, { anchorEl: dom, landedPos: pos, focus: true });
        };

        let activeRowResizeCleanup = null;
        const startRatioDrag = (e, opts) => {
          if (e.button !== 0 || isReadOnly) return;
          e.preventDefault();
          e.stopPropagation();
          if (activeRowResizeCleanup) activeRowResizeCleanup();
          const startX = e.clientX;
          const startY = e.clientY;
          const startRatio = currentRatio;
          const rowRect = dom.getBoundingClientRect();
          const usableW = Math.max(200, rowRect.width - 12);
          let latestRatio = startRatio;

          dom.classList.add("zw-row-resizing");
          if (opts.frame) opts.frame.classList.add("zw-img-resizing");
          document.body.style.cursor = opts.cursor;
          showRatioBadges(latestRatio);

          const onMove = (ev) => {
            let deltaPct = 0;
            if (opts.mode === "divider") {
              deltaPct = ((ev.clientX - startX) / usableW) * 100;
            } else {
              const deltaX = (ev.clientX - startX) * opts.signX;
              const deltaY = (ev.clientY - startY) * opts.signY * opts.aspect;
              const deltaW = Math.abs(deltaX) >= Math.abs(deltaY) ? deltaX : deltaY;
              const signed = opts.itemIndex === 0 ? deltaW : -deltaW;
              deltaPct = (signed / usableW) * 100;
            }
            const raw = startRatio + deltaPct;
            const snapped = Math.abs(raw - 50) <= 1.2 ? 50 : Math.round(raw);
            latestRatio = clampImageRowRatio(snapped);
            applyRowRatio(latestRatio);
            showRatioBadges(latestRatio);
          };

          const cleanup = () => {
            window.removeEventListener("mousemove", onMove, true);
            window.removeEventListener("mouseup", onUp, true);
            document.body.style.cursor = "";
            hideRatioBadges();
            if (activeRowResizeCleanup === cleanup) activeRowResizeCleanup = null;
          };

          const onUp = () => {
            cleanup();
            if (latestRatio === startRatio) {
              const pos = getPos();
              if (typeof pos === "number") {
                try {
                  const tr = editorView.state.tr.setSelection(NodeSelection.create(editorView.state.doc, pos));
                  dispatchAnchored(tr, { anchorEl: dom, focus: true });
                } catch (_) {}
              }
              return;
            }
            commitRowRatio(latestRatio);
          };

          activeRowResizeCleanup = cleanup;
          window.addEventListener("mousemove", onMove, true);
          window.addEventListener("mouseup", onUp, true);
        };

        divider.addEventListener("mousedown", (e) => {
          startRatioDrag(e, { mode: "divider", cursor: "col-resize" });
        });
        divider.addEventListener("dblclick", (e) => {
          e.preventDefault();
          e.stopPropagation();
          if (!isReadOnly && currentRatio !== 50) commitRowRatio(50);
        });

        const createSlot = (idx) => {
          const cell = document.createElement("div");
          cell.className = "zw-image-row-item";
          cell.setAttribute("data-item-idx", String(idx));

          const frame = document.createElement("div");
          frame.className = "zw-image-frame zw-image-row-frame";

          const media = document.createElement("div");
          media.className = "zw-image-media";

          const img = document.createElement("img");
          img.loading = "lazy";
          img.decoding = "async";
          img.draggable = false;
          img.addEventListener("click", (e) => {
            e.stopPropagation();
            const pos = getPos();
            if (typeof pos === "number") {
              try {
                const tr = editorView.state.tr.setSelection(NodeSelection.create(editorView.state.doc, pos));
                dispatchAnchored(tr, { anchorEl: dom, focus: !isReadOnly });
              } catch (_) {}
            }
          });
          img.addEventListener("dblclick", (e) => {
            e.preventDefault();
            e.stopPropagation();
            const curItem = (node.attrs.items || [])[idx] || {};
            if (callbacks.onOpenLightbox) {
              callbacks.onOpenLightbox(img.src, curItem.alt || curItem.src || "");
            }
          });
          img.addEventListener("mousedown", (e) => {
            if (e.button === 0) e.preventDefault();
            if (e.button !== 0 || isReadOnly || !callbacks.onStartImageDrag) return;
            const pos = getPos();
            const blockIndex = topLevelIndexFromPos(editorView.state.doc, pos);
            if (blockIndex < 0) return;
            const curItem = (node.attrs.items || [])[idx] || {};
            callbacks.onStartImageDrag({
              kind: "image_row_item",
              blockIndex,
              itemIndex: idx,
              src: img.src,
              alt: curItem.alt || "",
              sourceEl: cell,
              startEvent: e
            });
          });
          media.appendChild(img);
          frame.appendChild(media);

          const toolbar = document.createElement("div");
          toolbar.className = "zw-img-toolbar";

          const resetBtn = document.createElement("button");
          resetBtn.type = "button";
          resetBtn.className = "zw-img-tool-btn";
          resetBtn.textContent = "1:1";
          resetBtn.title = "恢复 50% / 50% 等宽";
          resetBtn.hidden = isReadOnly || currentRatio === 50;
          resetBtn.addEventListener("mousedown", (e) => {
            e.preventDefault();
            e.stopPropagation();
            commitRowRatio(50);
          });
          toolbar.appendChild(resetBtn);

          const swapBtn = document.createElement("button");
          swapBtn.type = "button";
          swapBtn.className = "zw-img-tool-btn zw-img-tool-icon";
          swapBtn.title = "交换左右位置";
          swapBtn.innerHTML = iconSvg("swap", 13);
          swapBtn.hidden = isReadOnly;
          swapBtn.addEventListener("mousedown", (e) => {
            e.preventDefault();
            e.stopPropagation();
            const pos = getPos();
            if (typeof pos !== "number") return;
            const tr = swapImageRowAtPosTransaction(editorView.state, pos);
            if (tr) dispatchAnchored(tr, { anchorEl: dom, landedPos: pos, focus: true });
          });
          toolbar.appendChild(swapBtn);

          const splitBtn = document.createElement("button");
          splitBtn.type = "button";
          splitBtn.className = "zw-img-tool-btn zw-img-tool-icon";
          splitBtn.title = "拆分为单行图片";
          splitBtn.innerHTML = iconSvg("splitRows", 13);
          splitBtn.hidden = isReadOnly;
          splitBtn.addEventListener("mousedown", (e) => {
            e.preventDefault();
            e.stopPropagation();
            const pos = getPos();
            if (typeof pos !== "number") return;
            const tr = splitImageRowAtPosTransaction(editorView.state, pos);
            if (tr) dispatchAnchored(tr, { anchorEl: dom, landedPos: pos, focus: true });
          });
          toolbar.appendChild(splitBtn);

          const zoomBtn = document.createElement("button");
          zoomBtn.type = "button";
          zoomBtn.className = "zw-img-tool-btn zw-img-tool-icon";
          zoomBtn.title = "大图预览";
          zoomBtn.innerHTML = iconSvg("zoomIn", 13);
          zoomBtn.addEventListener("mousedown", (e) => {
            e.preventDefault();
            e.stopPropagation();
            const curItem = (node.attrs.items || [])[idx] || {};
            if (callbacks.onOpenLightbox) {
              callbacks.onOpenLightbox(img.src, curItem.alt || curItem.src || "");
            }
          });
          toolbar.appendChild(zoomBtn);

          const delBtn = document.createElement("button");
          delBtn.type = "button";
          delBtn.className = "zw-img-tool-btn zw-img-tool-icon";
          delBtn.title = "移除此图片";
          delBtn.innerHTML = iconSvg("trash", 13);
          delBtn.hidden = isReadOnly;
          delBtn.addEventListener("mousedown", (e) => {
            e.preventDefault();
            e.stopPropagation();
            const pos = getPos();
            if (typeof pos !== "number") return;
            const tr = removeImageFromRowAtPosTransaction(editorView.state, pos, idx);
            if (tr) dispatchAnchored(tr, { anchorEl: dom, landedPos: pos, focus: true });
          });
          toolbar.appendChild(delBtn);

          frame.appendChild(toolbar);

          const badge = document.createElement("div");
          badge.className = "zw-img-size-badge";
          badge.hidden = true;
          frame.appendChild(badge);

          const corners = ["nw", "ne", "sw", "se"].map((corner) => {
            const h = document.createElement("div");
            h.className = `zw-img-corner zw-img-corner-${corner}`;
            h.setAttribute("data-corner", corner);
            h.title = "拖动四角调整左右列宽比例";
            h.hidden = isReadOnly;
            h.addEventListener("mousedown", (e) => {
              const r = frame.getBoundingClientRect();
              const rawAspect = r.height > 0 ? r.width / r.height : 1;
              const aspect = Math.max(0.4, Math.min(3.0, rawAspect));
              startRatioDrag(e, {
                mode: "corner",
                itemIndex: idx,
                frame,
                aspect,
                signX: corner === "ne" || corner === "se" ? 1 : -1,
                signY: corner === "sw" || corner === "se" ? 1 : -1,
                cursor: corner === "nw" || corner === "se" ? "nwse-resize" : "nesw-resize"
              });
            });
            frame.appendChild(h);
            return h;
          });

          cell.appendChild(frame);

          const cap = document.createElement("div");
          cap.className = "zw-image-caption";
          cap.contentEditable = isReadOnly ? "false" : "true";
          const slotState = { syncingCap: false };
          cap.addEventListener("keydown", (e) => {
            if (e.key === "Enter") {
              e.preventDefault();
              cap.blur();
            }
          });
          cap.addEventListener("input", () => {
            const nextAlt = (cap.textContent || "").replace(/\r?\n/g, " ").trim();
            img.alt = nextAlt;
            const pos = getPos();
            if (typeof pos !== "number") return;
            const cur = editorView.state.doc.nodeAt(pos);
            if (!cur) return;
            const nextItems = (cur.attrs.items || []).map((it, i) =>
              i === idx ? { ...it, alt: nextAlt } : it
            );
            slotState.syncingCap = true;
            try {
              dispatchAnchored(
                editorView.state.tr.setNodeMarkup(pos, null, { ...cur.attrs, items: nextItems }),
                { anchorEl: dom }
              );
            } finally {
              slotState.syncingCap = false;
            }
          });
          cell.appendChild(cap);

          return { cell, frame, media, img, toolbar, resetBtn, swapBtn, splitBtn, delBtn, badge, corners, cap, slotState };
        };

        const syncRowSlots = (curNode) => {
          const items = Array.isArray(curNode.attrs.items) ? curNode.attrs.items : [];
          while (slots.length < items.length) {
            const slot = createSlot(slots.length);
            slots.push(slot);
            if (divider.parentNode === dom) dom.insertBefore(slot.cell, divider);
            else dom.appendChild(slot.cell);
          }
          while (slots.length > items.length) {
            const removed = slots.pop();
            if (removed && removed.cell.parentNode === dom) dom.removeChild(removed.cell);
          }
          if (items.length >= 2 && divider.parentNode !== dom) {
            dom.appendChild(divider);
          } else if (items.length < 2 && divider.parentNode === dom) {
            dom.removeChild(divider);
          }
          items.forEach((item, idx) => {
            const slot = slots[idx];
            const resolved = resolveImageUrl(item.src || "", getLibraryId());
            if (slot.img.getAttribute("src") !== resolved) slot.img.src = resolved;
            slot.img.alt = item.alt || "";
            slot.img.title = isReadOnly ? "双击放大预览" : "双击放大预览，拖动可交换顺序或拆分为单行";
            slot.cap.contentEditable = isReadOnly ? "false" : "true";
            if (!slot.slotState.syncingCap && slot.cap.textContent !== (item.alt || "")) {
              slot.cap.textContent = item.alt || "";
            }
            slot.swapBtn.hidden = isReadOnly;
            slot.splitBtn.hidden = isReadOnly;
            slot.delBtn.hidden = isReadOnly;
            slot.corners.forEach((h) => { h.hidden = isReadOnly; });
          });
          divider.hidden = isReadOnly || items.length < 2;
          applyRowRatio(curNode.attrs.ratio);
        };

        syncRowSlots(node);
        const syncRowRo = () => syncRowSlots(node);
        readOnlyListeners.add(syncRowRo);

        return {
          dom,
          update(nextNode) {
            if (nextNode.type !== node.type) return false;
            node = nextNode;
            syncRowSlots(node);
            return true;
          },
          destroy() {
            if (activeRowResizeCleanup) activeRowResizeCleanup();
            readOnlyListeners.delete(syncRowRo);
          },
          stopEvent() {
            return true;
          },
          ignoreMutation() {
            return true;
          }
        };
      },

      inline_image(node, editorView, getPos) {
        const dom = document.createElement("span");
        dom.className = "zw-inline-img-wrap";
        dom.contentEditable = "false";

        const frame = document.createElement("span");
        frame.className = "zw-image-frame zw-inline-img-frame";

        const media = document.createElement("span");
        media.className = "zw-image-media";

        const img = document.createElement("img");
        img.className = "zw-inline-img";
        img.loading = "lazy";
        img.decoding = "async";
        img.draggable = false;
        img.src = resolveImageUrl(node.attrs.src || "", getLibraryId());
        img.alt = node.attrs.alt || "";
        img.title = "双击放大预览";
        img.setAttribute("data-rel", node.attrs.src || "");
        img.addEventListener("click", (e) => {
          e.stopPropagation();
          const pos = getPos();
          if (typeof pos === "number") {
            try {
              const tr = editorView.state.tr.setSelection(NodeSelection.create(editorView.state.doc, pos));
              dispatchAnchored(tr, { anchorEl: dom, focus: !isReadOnly });
            } catch (_) {}
          }
        });
        img.addEventListener("dblclick", (e) => {
          e.preventDefault();
          e.stopPropagation();
          if (callbacks.onOpenLightbox) {
            callbacks.onOpenLightbox(img.src, node.attrs.alt || node.attrs.src || "");
          }
        });
        media.appendChild(img);
        frame.appendChild(media);

        const applyWidthStyle = (w) => {
          if (w && Number.isFinite(Number(w)) && Number(w) >= 60) {
            frame.style.width = `${Math.round(Number(w))}px`;
            img.style.width = "100%";
          } else {
            frame.style.width = "";
            img.style.width = "";
          }
        };
        applyWidthStyle(node.attrs.width);

        const containerMaxWidth = () => {
          const parentW = dom.parentElement ? dom.parentElement.clientWidth : 0;
          return Math.max(120, parentW || 720);
        };

        const commitWidth = (nextWidth) => {
          if (isReadOnly) return;
          const pos = getPos();
          if (typeof pos !== "number") return;
          const tr = setInlineImageWidthAtPosTransaction(editorView.state, pos, nextWidth);
          if (tr) dispatchAnchored(tr, { anchorEl: dom, landedPos: pos, focus: true });
        };

        const toolbar = document.createElement("span");
        toolbar.className = "zw-img-toolbar";
        const presets = [
          { label: "50%", ratio: 0.5 },
          { label: "75%", ratio: 0.75 },
          { label: "100%", ratio: 1.0 }
        ];
        const presetBtns = [];
        presets.forEach((p) => {
          const btn = document.createElement("button");
          btn.type = "button";
          btn.className = "zw-img-tool-btn";
          btn.textContent = p.label;
          btn.title = `缩放至 ${p.label}`;
          btn.hidden = isReadOnly;
          btn.addEventListener("mousedown", (e) => {
            e.preventDefault();
            e.stopPropagation();
            if (isReadOnly) return;
            if (p.ratio >= 1.0) {
              commitWidth(null);
            } else {
              commitWidth(Math.round(containerMaxWidth() * p.ratio));
            }
          });
          presetBtns.push(btn);
          toolbar.appendChild(btn);
        });

        const zoomBtn = document.createElement("button");
        zoomBtn.type = "button";
        zoomBtn.className = "zw-img-tool-btn zw-img-tool-icon";
        zoomBtn.title = "大图预览";
        zoomBtn.innerHTML = iconSvg("zoomIn", 13);
        zoomBtn.addEventListener("mousedown", (e) => {
          e.preventDefault();
          e.stopPropagation();
          if (callbacks.onOpenLightbox) {
            callbacks.onOpenLightbox(img.src, node.attrs.alt || node.attrs.src || "");
          }
        });
        toolbar.appendChild(zoomBtn);
        frame.appendChild(toolbar);

        const badge = document.createElement("span");
        badge.className = "zw-img-size-badge";
        badge.hidden = true;
        frame.appendChild(badge);

        let activeInlineResizeCleanup = null;
        const cornerHandles = ["nw", "ne", "sw", "se"].map((corner) => {
          const h = document.createElement("span");
          h.className = `zw-img-corner zw-img-corner-${corner}`;
          h.setAttribute("data-corner", corner);
          h.title = "拖动四角等比缩放图片";
          h.hidden = isReadOnly;
          h.addEventListener("mousedown", (e) => {
            if (e.button !== 0 || isReadOnly) return;
            e.preventDefault();
            e.stopPropagation();
            if (activeInlineResizeCleanup) activeInlineResizeCleanup();
            const startX = e.clientX;
            const startY = e.clientY;
            const frameRect = frame.getBoundingClientRect();
            const startW = frameRect.width || img.naturalWidth || 320;
            const startH = frameRect.height || img.naturalHeight || 200;
            const aspect = startH > 0 ? startW / startH : 1;
            const dragAspect = Math.max(0.4, Math.min(3.0, aspect));
            const maxW = containerMaxWidth();
            const signX = corner === "ne" || corner === "se" ? 1 : -1;
            const signY = corner === "sw" || corner === "se" ? 1 : -1;
            const cursor = corner === "nw" || corner === "se" ? "nwse-resize" : "nesw-resize";
            let latestW = Math.round(startW);
            let moved = false;

            frame.classList.add("zw-img-resizing");
            document.body.style.cursor = cursor;
            badge.textContent = `${latestW} × ${Math.max(1, Math.round(latestW / aspect))}`;
            badge.hidden = false;

            const onMove = (ev) => {
              const deltaX = (ev.clientX - startX) * signX;
              const deltaY = (ev.clientY - startY) * signY * dragAspect;
              const delta = Math.abs(deltaX) >= Math.abs(deltaY) ? deltaX : deltaY;
              const nextW = Math.max(60, Math.min(maxW, Math.round(startW + delta)));
              if (nextW !== latestW) moved = true;
              latestW = nextW;
              applyWidthStyle(latestW);
              badge.textContent = `${latestW} × ${Math.max(1, Math.round(latestW / aspect))}`;
            };
            const cleanup = () => {
              window.removeEventListener("mousemove", onMove, true);
              window.removeEventListener("mouseup", onUp, true);
              document.body.style.cursor = "";
              frame.classList.remove("zw-img-resizing");
              badge.hidden = true;
              if (activeInlineResizeCleanup === cleanup) activeInlineResizeCleanup = null;
            };
            const onUp = () => {
              cleanup();
              if (!moved) {
                const pos = getPos();
                if (typeof pos === "number") {
                  try {
                    const tr = editorView.state.tr.setSelection(NodeSelection.create(editorView.state.doc, pos));
                    dispatchAnchored(tr, { anchorEl: dom, focus: true });
                  } catch (_) {}
                }
                return;
              }
              const naturalW = img.naturalWidth || 0;
              const resetToAuto = latestW >= maxW - 4 && (naturalW === 0 || naturalW >= maxW - 4);
              commitWidth(resetToAuto ? null : latestW);
            };
            activeInlineResizeCleanup = cleanup;
            window.addEventListener("mousemove", onMove, true);
            window.addEventListener("mouseup", onUp, true);
          });
          frame.appendChild(h);
          return h;
        });

        dom.appendChild(frame);

        const syncInlineImgRo = () => {
          cornerHandles.forEach((h) => { h.hidden = isReadOnly; });
          presetBtns.forEach((b) => { b.hidden = isReadOnly; });
        };
        readOnlyListeners.add(syncInlineImgRo);

        return {
          dom,
          update(nextNode) {
            if (nextNode.type !== node.type) return false;
            node = nextNode;
            const resolved = resolveImageUrl(node.attrs.src || "", getLibraryId());
            if (img.getAttribute("src") !== resolved) img.src = resolved;
            img.alt = node.attrs.alt || "";
            img.setAttribute("data-rel", node.attrs.src || "");
            applyWidthStyle(node.attrs.width);
            syncInlineImgRo();
            return true;
          },
          destroy() {
            if (activeInlineResizeCleanup) activeInlineResizeCleanup();
            readOnlyListeners.delete(syncInlineImgRo);
          },
          stopEvent(event) {
            return (
              media.contains(event.target) ||
              toolbar.contains(event.target) ||
              cornerHandles.some((h) => h.contains(event.target))
            );
          },
          ignoreMutation() {
            return true;
          }
        };
      },

      task_item(node, editorView, getPos) {
        const li = document.createElement("li");
        li.className = "zw-task-item";
        li.setAttribute("data-checked", node.attrs.checked ? "true" : "false");

        const cb = document.createElement("input");
        cb.type = "checkbox";
        cb.className = "zw-task-check";
        cb.checked = !!node.attrs.checked;
        cb.disabled = isReadOnly;
        cb.contentEditable = "false";
        cb.addEventListener("change", () => {
          if (isReadOnly) {
            cb.checked = !!node.attrs.checked;
            return;
          }
          const pos = getPos();
          if (typeof pos !== "number") return;
          const cur = editorView.state.doc.nodeAt(pos);
          if (!cur) return;
          const tr = editorView.state.tr.setNodeMarkup(pos, null, { ...cur.attrs, checked: cb.checked });
          if (!selectionInsideNode(editorView.state, pos, cur)) {
            try {
              tr.setSelection(TextSelection.near(tr.doc.resolve(Math.min(tr.doc.content.size, pos + 2)), 1));
            } catch (_) {}
          }
          dispatchAnchored(tr, { anchorEl: li });
        });

        const content = document.createElement("div");
        content.className = "zw-task-content";

        li.appendChild(cb);
        li.appendChild(content);

        const syncTaskRo = () => {
          cb.disabled = isReadOnly;
        };
        readOnlyListeners.add(syncTaskRo);

        return {
          dom: li,
          contentDOM: content,
          update(nextNode) {
            if (nextNode.type !== node.type) return false;
            node = nextNode;
            li.setAttribute("data-checked", node.attrs.checked ? "true" : "false");
            cb.checked = !!node.attrs.checked;
            cb.disabled = isReadOnly;
            return true;
          },
          destroy() {
            readOnlyListeners.delete(syncTaskRo);
          },
          stopEvent(event) {
            return event.target === cb;
          }
        };
      }
    };
  }

  const openMathBlockEditor = (pos, tex, rect) => {
    if (callbacks.onEditMathBlock) {
      let targetRect = rect;
      if (!targetRect && view) {
        const cur = view.state.doc.nodeAt(pos);
        if (cur && cur.type === schema.nodes.math_block) {
          try { targetRect = view.coordsAtPos(pos); } catch (_) { targetRect = null; }
        }
      }
      callbacks.onEditMathBlock(pos, tex, targetRect);
    }
  };
  const richEnterCommand = createRichEnterCommand(schema, { onEditMathBlock: openMathBlockEditor });
  const richBackspaceCommand = createRichBackspaceCommand(schema);
  const codeBlockShiftTabCommand = createCodeBlockShiftTabCommand(schema);
  const richSelectAllCommand = createRichSelectAllCommand(schema);

  const editorKeymap = keymap({
    "Mod-a": (state, dispatch) => richSelectAllCommand(state, dispatch),
    "Mod-z": (state, dispatch) => {
      if (isReadOnly) return true;
      const ok = undo(state, dispatch);
      if (ok && dispatch) requestAnimationFrame(ensureSelectionVisible);
      return ok;
    },
    "Mod-Shift-z": (state, dispatch) => {
      if (isReadOnly) return true;
      const ok = redo(state, dispatch);
      if (ok && dispatch) requestAnimationFrame(ensureSelectionVisible);
      return ok;
    },
    "Mod-y": (state, dispatch) => {
      if (isReadOnly) return true;
      const ok = redo(state, dispatch);
      if (ok && dispatch) requestAnimationFrame(ensureSelectionVisible);
      return ok;
    },
    "Mod-f": () => {
      if (callbacks.onOpenFind) callbacks.onOpenFind();
      return true;
    },
    "Mod-s": () => {
      if (callbacks.onSaveNow) callbacks.onSaveNow();
      return true;
    },
    "Mod-b": toggleMark(schema.marks.strong),
    "Mod-i": toggleMark(schema.marks.em),
    "Mod-e": toggleMark(schema.marks.code),
    "Mod-Shift-s": toggleMark(schema.marks.strike),
    "Mod-Shift-h": toggleMark(schema.marks.highlight),
    "Alt-Shift-ArrowUp": (state, dispatch) => {
      if (isReadOnly) return false;
      const idx = topLevelBlockIndexOf(state);
      if (idx <= 0) return true;
      const tr = moveBlockTransaction(state, idx, idx - 1, { scrollIntoView: true });
      if (tr && dispatch) dispatch(tr);
      return true;
    },
    "Alt-Shift-ArrowDown": (state, dispatch) => {
      if (isReadOnly) return false;
      const idx = topLevelBlockIndexOf(state);
      if (idx >= state.doc.childCount - 1) return true;
      const tr = moveBlockTransaction(state, idx, idx + 2, { scrollIntoView: true });
      if (tr && dispatch) dispatch(tr);
      return true;
    },
    "Mod-k": () => {
      if (!isReadOnly && callbacks.onOpenLink) callbacks.onOpenLink();
      return true;
    },
    "Mod-Alt-0": setBlockType(schema.nodes.paragraph),
    "Mod-Alt-1": setBlockType(schema.nodes.heading, { level: 1 }),
    "Mod-Alt-2": setBlockType(schema.nodes.heading, { level: 2 }),
    "Mod-Alt-3": setBlockType(schema.nodes.heading, { level: 3 }),
    "Mod-Alt-4": setBlockType(schema.nodes.heading, { level: 4 }),
    "Mod-Alt-5": setBlockType(schema.nodes.heading, { level: 5 }),
    "Mod-Alt-6": setBlockType(schema.nodes.heading, { level: 6 }),
    "Shift-Enter": (state, dispatch) => {
      if (state.selection.$from.parent.type === schema.nodes.code_block) {
        return newlineInCode(state, dispatch);
      }
      if (dispatch) {
        dispatch(state.tr.replaceSelectionWith(schema.nodes.hard_break.create()).scrollIntoView());
      }
      return true;
    },
    "Mod-Enter": chainCommands(exitCode, (state, dispatch) => {
      if (isReadOnly) return false;
      const top = findTopLevelBlockPos(state);
      if (!top) return false;
      if (dispatch) {
        const para = schema.nodes.paragraph.create();
        const tr = state.tr.insert(top.end, para);
        tr.setSelection(TextSelection.create(tr.doc, top.end + 1)).scrollIntoView();
        dispatch(tr);
      }
      return true;
    }),
    Enter: (state, dispatch, editorView) => {
      if (isReadOnly) return false;
      return richEnterCommand(state, dispatch, editorView);
    },
    Backspace: (state, dispatch, editorView) => {
      if (isReadOnly) return false;
      return richBackspaceCommand(state, dispatch, editorView);
    },
    Tab: (state, dispatch) => {
      if (isInTable(state)) {
        return goToNextCell(1)(state, dispatch);
      }
      if (isReadOnly) return false;
      if (state.selection.$from.parent.type === schema.nodes.code_block) {
        if (dispatch) dispatch(state.tr.insertText("  ").scrollIntoView());
        return true;
      }
      return chainCommands(
        sinkListItem(schema.nodes.task_item),
        sinkListItem(schema.nodes.list_item)
      )(state, dispatch);
    },
    "Shift-Tab": (state, dispatch, editorView) => {
      if (isInTable(state)) {
        return goToNextCell(-1)(state, dispatch);
      }
      if (isReadOnly) return false;
      return chainCommands(
        codeBlockShiftTabCommand,
        liftListItem(schema.nodes.task_item),
        liftListItem(schema.nodes.list_item)
      )(state, dispatch, editorView);
    }
  });

  function buildPlugins(historyDepth = 120) {
    lastHistoryDepth = historyDepth;
    return [
      buildInputRules(schema, { onEditMathBlock: openMathBlockEditor }),
      editorKeymap,
      keymap(baseKeymap),
      history({ depth: historyDepth, newGroupDelay: 400 }),
      columnResizing({ View: null, handleWidth: 6, cellMinWidth: 72, defaultCellMinWidth: 110, lastColumnResizable: true }),
      tableEditing(),
      createTableAlignNormalizePlugin(),
      dropCursor({ color: "var(--zw-accent)", width: 2 }),
      gapCursor(),
      createCodeHighlightPlugin(),
      createHeadingNumberPlugin(),
      createPlaceholderPlugin(),
      createFindPlugin()
    ];
  }

  function createStateFromMarkdown(markdown) {
    const parsed = parseMarkdownToDoc(markdown, schema);
    lineEnding = parsed.lineEnding;
    trailingNewline = parsed.trailingNewline;
    const depth = String(markdown || "").length > 262144 ? 80 : 120;
    return EditorState.create({
      doc: parsed.doc,
      plugins: buildPlugins(depth)
    });
  }

  function scrollFindMatchIntoView(state) {
    const st = findKey.getState(state);
    if (!st || st.activeIndex < 0 || !st.matches[st.activeIndex] || !view) return;
    const match = st.matches[st.activeIndex];
    const center = () => {
      try {
        const domAt = view.domAtPos(match.from);
        const el = domAt.node.nodeType === 1 ? domAt.node : domAt.node.parentElement;
        if (el && el.scrollIntoView) {
          el.scrollIntoView({ block: "center", inline: "nearest" });
        }
      } catch (_) {}
    };
    center();
    if (view.state.doc.childCount >= 180) {
      requestAnimationFrame(() => requestAnimationFrame(center));
    }
  }

  view = new EditorView(mountEl, {
    state: createStateFromMarkdown(""),
    nodeViews: buildNodeViews(),
    editable: () => !isReadOnly,
    attributes: {
      class: "zw-pm-content",
      spellcheck: "false",
      "aria-multiline": "true"
    },
    dispatchTransaction(tr) {
      const prevState = view.state;
      const nextState = prevState.apply(tr);
      view.updateState(nextState);
      emitActiveCode(nextState);
      const isColWidthOnly =
        tr.docChanged &&
        tr.steps.length > 0 &&
        tr.steps.every((step) => step instanceof AttrStep && step.attr === "colwidth");
      if (tr.docChanged && !isColWidthOnly && callbacks.onDocChanged) {
        const headingsMaybeChanged =
          prevState.doc.childCount !== nextState.doc.childCount ||
          transactionTouchesHeading(tr, prevState.doc);
        callbacks.onDocChanged({ headingsMaybeChanged });
      }
      if (callbacks.onSelectionChanged) {
        callbacks.onSelectionChanged(nextState);
      }
      const findMeta = tr.getMeta(findKey);
      if (findMeta || tr.docChanged) {
        const st = findKey.getState(nextState);
        if (st) {
          if (findMeta && callbacks.onFindStatus) {
            callbacks.onFindStatus({ count: st.matches.length, active: st.activeIndex >= 0 ? st.activeIndex + 1 : 0, capped: false });
            if (!findMeta.refresh) scrollFindMatchIntoView(nextState);
          } else if (st.stale && tr.docChanged) {
            scheduleDeferredFindRefresh();
          }
        }
      }
    },
    handleDOMEvents: {
      compositionstart() {
        if (callbacks.onImeState) callbacks.onImeState(true);
      },
      compositionend() {
        if (callbacks.onImeState) callbacks.onImeState(false);
      },
      blur() {
        if (callbacks.onImeState) callbacks.onImeState(false);
      },
      click(_view, event) {
        const target = event.target;
        if (!target || !target.closest) return false;
        const link = target.closest("a.zw-link");
        if (link) {
          event.preventDefault();
          const href = link.getAttribute("data-href") || link.getAttribute("href") || "";
          if ((isReadOnly || event.metaKey || event.ctrlKey) && /^(?:https?:|mailto:)/i.test(href)) {
            if (callbacks.onOpenExternalUrl) callbacks.onOpenExternalUrl(href);
          }
          return true;
        }
        return false;
      }
    },
    handlePaste(editorView, event) {
      if (isReadOnly) return true;
      const cd = event.clipboardData;
      if (!cd) return false;

      const items = Array.from(cd.items || []);
      if (items.some((it) => it.kind === "file" && /^image\//i.test(it.type || ""))) {
        event.preventDefault();
        if (callbacks.onPasteImage) callbacks.onPasteImage();
        return true;
      }

      // Inside code block, paste plain text only.
      if (editorView.state.selection.$from.parent.type === schema.nodes.code_block) {
        const plain = cd.getData("text/plain") || "";
        if (plain) {
          event.preventDefault();
          editorView.dispatch(editorView.state.tr.insertText(plain).scrollIntoView());
          return true;
        }
        return false;
      }

      // Smart URL paste: pasting a URL over selected text turns it into a link
      const plain = cd.getData("text/plain") || "";
      const trimmedUrl = plain.trim();
      if (
        !editorView.state.selection.empty &&
        /^https?:\/\/\S+$/i.test(trimmedUrl) &&
        sanitizeLinkUrl(trimmedUrl)
      ) {
        event.preventDefault();
        const { from, to } = editorView.state.selection;
        const tr = editorView.state.tr.addMark(from, to, schema.marks.link.create({ href: trimmedUrl }));
        editorView.dispatch(tr.scrollIntoView());
        return true;
      }

      // Multi-block Markdown plain text paste
      const html = cd.getData("text/html") || "";
      if (!html && plain && /\n\n|^ {0,3}(?:#{1,6}\s|```|~~~|\|.+\||[-*+]\s|\d+\.\s|>\s)/m.test(plain)) {
        event.preventDefault();
        const parsed = parseMarkdownToDoc(plain, schema);
        const slice = new Slice(parsed.doc.content, 0, 0);
        editorView.dispatch(editorView.state.tr.replaceSelection(slice).scrollIntoView());
        return true;
      }
      return false;
    }
  });

  function insertOrReplaceEmptyTopBlock(nodeOrFrag, focusInside = false) {
    const { state } = view;
    const top = findTopLevelBlockPos(state);
    const tr = state.tr;
    let insertedPos = 0;
    let insertedEnd = 0;
    if (top && top.node.type.name === "paragraph" && top.node.content.size === 0) {
      tr.replaceWith(top.pos, top.end, nodeOrFrag);
      insertedPos = top.pos;
      insertedEnd = top.pos + (nodeOrFrag.size !== undefined ? nodeOrFrag.size : nodeOrFrag.nodeSize);
    } else if (top) {
      tr.insert(top.end, nodeOrFrag);
      insertedPos = top.end;
      insertedEnd = top.end + (nodeOrFrag.size !== undefined ? nodeOrFrag.size : nodeOrFrag.nodeSize);
    } else {
      tr.insert(0, nodeOrFrag);
      insertedPos = 0;
      insertedEnd = nodeOrFrag.size !== undefined ? nodeOrFrag.size : nodeOrFrag.nodeSize;
    }
    const isFrag = nodeOrFrag instanceof Fragment;
    try {
      if (isFrag && nodeOrFrag.lastChild && nodeOrFrag.lastChild.isTextblock) {
        const pos = Math.min(tr.doc.content.size, Math.max(0, insertedEnd - 1));
        tr.setSelection(TextSelection.near(tr.doc.resolve(pos), -1));
      } else if (focusInside) {
        const pos = Math.min(tr.doc.content.size, insertedPos + 1);
        tr.setSelection(TextSelection.near(tr.doc.resolve(pos), 1));
      } else {
        tr.setSelection(selectionForBlock(tr.doc, insertedPos));
      }
    } catch (_) {}
    view.dispatch(tr.scrollIntoView());
    focusPreservingScroll();
  }

  function applyTableCommand(tcmd) {
    if (isReadOnly || !isInTable(view.state)) return false;
    switch (tcmd) {
      case "row_above": return addTableRowPreservingAlign(addRowBefore)(view.state, view.dispatch);
      case "row_below": return addTableRowPreservingAlign(addRowAfter)(view.state, view.dispatch);
      case "row_del": return deleteRow(view.state, view.dispatch);
      case "col_left": return addColumnBefore(view.state, view.dispatch);
      case "col_right": return addColumnAfter(view.state, view.dispatch);
      case "col_del": return deleteColumn(view.state, view.dispatch);
      case "align_left": return setTableColumnAlign("left")(view.state, view.dispatch);
      case "align_center": return setTableColumnAlign("center")(view.state, view.dispatch);
      case "align_right": return setTableColumnAlign("right")(view.state, view.dispatch);
      default: return false;
    }
  }

  return {
    view,
    schema,
    setDocument(markdown, opts = {}) {
      cancelDeferredHighlight();
      cancelFindRefresh();
      isReadOnly = !!opts.readOnly;
      const nextState = createStateFromMarkdown(markdown);
      view.updateState(nextState);
      view.setProps({ editable: () => !isReadOnly });
      emitActiveCode(nextState);
      scheduleDeferredCodeHighlight();
    },
    getMarkdown() {
      return serializeDocToMarkdown(view.state.doc, { lineEnding, trailingNewline });
    },
    getOutline(opts = {}) {
      return extractOutlineFromDoc(view.state.doc, lineEnding, opts);
    },
    getBlockCount() {
      return view.state.doc.childCount;
    },
    selectAll() {
      return richSelectAllCommand(view.state, view.dispatch);
    },
    getInsertByteOffset() {
      return computeDocInsertByteOffset(view.state.doc, view.state.selection.from, lineEnding);
    },
    setReadOnly(ro) {
      const nextRo = !!ro;
      if (isReadOnly === nextRo) return;
      isReadOnly = nextRo;
      const scroller = getScrollContainer();
      const prevTop = scroller ? scroller.scrollTop : 0;
      view.setProps({ editable: () => !isReadOnly });
      readOnlyListeners.forEach((fn) => {
        try { fn(); } catch (_) {}
      });
      if (scroller && scroller.scrollTop !== prevTop) {
        scroller.scrollTop = prevTop;
      }
    },
    isInTable() {
      return isInTable(view.state);
    },
    execTableCommand: applyTableCommand,
    execCommand(cmd, arg) {
      if (cmd === "undo") {
        if (!isReadOnly && undo(view.state, view.dispatch)) {
          requestAnimationFrame(ensureSelectionVisible);
        }
        return true;
      }
      if (cmd === "redo") {
        if (!isReadOnly && redo(view.state, view.dispatch)) {
          requestAnimationFrame(ensureSelectionVisible);
        }
        return true;
      }
      if (cmd === "select_all") {
        return richSelectAllCommand(view.state, view.dispatch);
      }
      if (cmd === "copy_code") {
        const active = findActiveCodeBlock(view.state);
        if (active) copyTextFallback(active.node.textContent || "");
        return !!active;
      }
      if (cmd === "toggle_code_wrap" || cmd === "toggle_code_fold") {
        const active = findActiveCodeBlock(view.state);
        if (!active) return false;
        const nextAttrs = cmd === "toggle_code_wrap"
          ? { ...active.node.attrs, wrap: !active.node.attrs.wrap }
          : { ...active.node.attrs, folded: !active.node.attrs.folded };
        view.dispatch(view.state.tr.setNodeMarkup(active.pos, null, nextAttrs));
        return true;
      }
      if (isReadOnly) return false;

      if (cmd === "apply_heading_numbers") {
        const entries = computeHeadingNumbers(view.state.doc);
        const tr = view.state.tr;
        let idx = 0;
        let pos = 0;
        for (let i = 0; i < view.state.doc.childCount; i++) {
          const child = view.state.doc.child(i);
          if (child.type.name === "heading" && idx < entries.length && entries[idx].blockIndex === i) {
            const entry = entries[idx++];
            const desired = `${formatHeadingNumber(entry.level, entry.number)} `;
            const text = child.textContent;
            const prefixLen = leadingHeadingNumberLength(text);
            if (!(text.startsWith(desired) && prefixLen === desired.length)) {
              const range = findHeadingPrefixRange(child, pos, prefixLen);
              if (range) {
                const mappedFrom = tr.mapping.map(range.from);
                const mappedTo = tr.mapping.map(range.to);
                if (prefixLen > 0) tr.delete(mappedFrom, mappedTo);
                tr.insertText(desired, mappedFrom);
              }
            }
          }
          pos += child.nodeSize;
        }
        if (tr.docChanged) {
          view.dispatch(tr);
          return true;
        }
        return false;
      }

      if (cmd === "remove_heading_numbers") {
        const tr = view.state.tr;
        let pos = 0;
        for (let i = 0; i < view.state.doc.childCount; i++) {
          const child = view.state.doc.child(i);
          if (child.type.name === "heading") {
            const prefixLen = leadingHeadingNumberLength(child.textContent);
            if (prefixLen > 0) {
              const range = findHeadingPrefixRange(child, pos, prefixLen);
              if (range) {
                tr.delete(tr.mapping.map(range.from), tr.mapping.map(range.to));
              }
            }
          }
          pos += child.nodeSize;
        }
        if (tr.docChanged) {
          view.dispatch(tr);
          return true;
        }
        return false;
      }

      switch (cmd) {
        case "bold": return toggleMark(schema.marks.strong)(view.state, view.dispatch);
        case "italic": return toggleMark(schema.marks.em)(view.state, view.dispatch);
        case "strike": return toggleMark(schema.marks.strike)(view.state, view.dispatch);
        case "inline_code": return toggleMark(schema.marks.code)(view.state, view.dispatch);
        case "highlight": return toggleMark(schema.marks.highlight)(view.state, view.dispatch);
        case "link":
          if (callbacks.onOpenLink) callbacks.onOpenLink();
          return true;
        case "inline_math":
          if (callbacks.onInsertInlineMath) callbacks.onInsertInlineMath();
          return true;
        case "paragraph":
          return this.turnBlockInto("paragraph");
        case "h1": case "h2": case "h3": case "h4": case "h5": case "h6": {
          const idx = topLevelBlockIndexOf(view.state);
          const cur = view.state.doc.child(idx);
          const level = parseInt(cmd.slice(1), 10);
          if (cur && cur.type === schema.nodes.heading && cur.attrs.level === level) {
            return this.turnBlockInto("paragraph", idx);
          }
          return this.turnBlockInto(cmd, idx);
        }
        case "quote": {
          const idx = topLevelBlockIndexOf(view.state);
          const cur = view.state.doc.child(idx);
          if (cur && cur.type === schema.nodes.blockquote) {
            return this.turnBlockInto("paragraph", idx);
          }
          return this.turnBlockInto("quote", idx);
        }
        case "callout": {
          const idx = topLevelBlockIndexOf(view.state);
          const cur = view.state.doc.child(idx);
          if (cur && cur.type === schema.nodes.callout && !arg) {
            return this.turnBlockInto("paragraph", idx);
          }
          return this.turnBlockInto("callout", idx, arg || "note");
        }
        case "toggle_block": {
          const idx = topLevelBlockIndexOf(view.state);
          const cur = view.state.doc.child(idx);
          if (cur && cur.type === schema.nodes.toggle_block) {
            return this.turnBlockInto("paragraph", idx);
          }
          return this.turnBlockInto("toggle_block", idx);
        }
        case "bullet_list":
          return this.turnBlockInto("bullet_list");
        case "ordered_list":
          return this.turnBlockInto("ordered_list");
        case "task_list":
          return this.turnBlockInto("task_list");
        case "code_block":
          return this.turnBlockInto("code_block", undefined, arg);
        case "hr": {
          const hr = schema.nodes.horizontal_rule.create();
          const para = schema.nodes.paragraph.create();
          insertOrReplaceEmptyTopBlock(Fragment.from([hr, para]), false);
          return true;
        }
        case "math_block": {
          const top = findTopLevelBlockPos(view.state);
          const node = schema.nodes.math_block.create({
            tex: "\\sum_{i=1}^{n} x_i = \\frac{n(n+1)}{2}"
          });
          insertOrReplaceEmptyTopBlock(node, false);
          const targetPos = top ? (top.node.type.name === "paragraph" && top.node.content.size === 0 ? top.pos : top.end) : 0;
          if (callbacks.onEditMathBlock) {
            setTimeout(() => callbacks.onEditMathBlock(targetPos, node.attrs.tex), 10);
          }
          return true;
        }
        case "mermaid":
          insertOrReplaceEmptyTopBlock(
            schema.nodes.mermaid_block.create({
              code: "flowchart LR\n  A[需求分析] --> B{方案评审}\n  B -->|通过| C[开发落地]\n  B -->|调整| A",
              viewMode: "split"
            }),
            false
          );
          return true;
        case "table": {
          const headerRow = schema.nodes.table_row.create(null, [
            schema.nodes.table_header.create({ align: "left" }, [schema.text("列 1")]),
            schema.nodes.table_header.create({ align: "left" }, [schema.text("列 2")]),
            schema.nodes.table_header.create({ align: "left" }, [schema.text("列 3")])
          ]);
          const emptyRow = () => schema.nodes.table_row.create(null, [
            schema.nodes.table_cell.create({ align: "left" }),
            schema.nodes.table_cell.create({ align: "left" }),
            schema.nodes.table_cell.create({ align: "left" })
          ]);
          const tableNode = schema.nodes.table.create(null, [headerRow, emptyRow(), emptyRow()]);
          insertOrReplaceEmptyTopBlock(tableNode, false);
          return true;
        }
        default:
          return false;
      }
    },
    insertImageAsset(alt, relativePath) {
      if (!relativePath || isReadOnly) return;
      const label = alt || "图片";
      const imgNode = schema.nodes.image_block.create({ src: relativePath, alt: label });
      const para = schema.nodes.paragraph.create();
      insertOrReplaceEmptyTopBlock(Fragment.from([imgNode, para]), false);
    },
    setNodeAttrAt(pos, attrs) {
      const cur = view.state.doc.nodeAt(pos);
      if (!cur) return;
      const tr = view.state.tr.setNodeMarkup(pos, null, { ...cur.attrs, ...attrs });
      try { tr.setSelection(selectionForBlock(tr.doc, pos)); } catch (_) {}
      dispatchAnchored(tr, { anchorPos: pos, landedPos: pos, focus: true });
    },
    deleteNodeAt(pos) {
      const cur = view.state.doc.nodeAt(pos);
      if (!cur) return;
      const tr = view.state.tr.delete(pos, pos + cur.nodeSize);
      try {
        const clamped = Math.max(0, Math.min(tr.doc.content.size, pos));
        tr.setSelection(TextSelection.near(tr.doc.resolve(clamped), clamped < tr.doc.content.size ? 1 : -1));
      } catch (_) {}
      dispatchAnchored(tr, { anchorPos: pos, focus: true });
    },
    getSelectionLinkContext() {
      const { state } = view;
      const { from, to, $from } = state.selection;
      const mark = schema.marks.link.isInSet(state.storedMarks || $from.marks());
      let text = state.doc.textBetween(from, to, " ");
      let href = mark ? (mark.attrs.href || "") : "https://";
      let rect = null;
      try {
        const coords = view.coordsAtPos(from);
        rect = { left: coords.left, top: coords.top, bottom: coords.bottom, width: 1, height: coords.bottom - coords.top };
      } catch (_) {}
      return { text, href, from, to, hasLink: !!mark, rect };
    },
    applyLink(from, to, label, url) {
      const safe = sanitizeLinkUrl(url);
      if (!safe) return;
      const docSize = view.state.doc.content.size;
      const safeFrom = Math.max(0, Math.min(docSize, from));
      const safeTo = Math.max(safeFrom, Math.min(docSize, to));
      const linkMark = schema.marks.link.create({ href: safe });
      const textNode = schema.text(label || safe, [linkMark]);
      view.dispatch(view.state.tr.replaceWith(safeFrom, safeTo, textNode));
      view.focus();
    },
    insertInlineMath(tex) {
      if (!tex) return;
      const node = schema.nodes.inline_math.create({ tex });
      const tr = view.state.tr.replaceSelectionWith(node);
      tr.insertText(" ");
      view.dispatch(tr.scrollIntoView());
      view.focus();
    },
    replaceSlashTrigger(item) {
      const { state } = view;
      const { $from } = state.selection;
      if ($from.parent.type === schema.nodes.paragraph) {
        const text = $from.parent.textContent || "";
        if (text.startsWith("/")) {
          const tr = state.tr.delete($from.start(), $from.end());
          view.dispatch(tr);
        }
      }
      if (item.cmd === "pick_image") {
        if (callbacks.onRequestInsertImage) callbacks.onRequestInsertImage();
        return;
      }
      this.execCommand(item.cmd);
    },
    getSlashContext() {
      const { state } = view;
      if (!state.selection.empty || isReadOnly) return null;
      const { $from } = state.selection;
      if ($from.parent.type !== schema.nodes.paragraph) return null;
      const text = $from.parent.textContent || "";
      const m = text.match(/^\/([A-Za-z0-9_-]*)$/);
      if (!m) return null;
      try {
        const coords = view.coordsAtPos($from.pos);
        return { filter: m[1].toLowerCase(), rect: { left: coords.left, bottom: coords.bottom, top: coords.top } };
      } catch (_) {
        return { filter: m[1].toLowerCase(), rect: null };
      }
    },
    getSelectionBubbleRect() {
      const { state } = view;
      if (state.selection.empty || isReadOnly || state.selection instanceof NodeSelection) return null;
      if (state.selection.$from.parent.type === schema.nodes.code_block) return null;
      const { from, to } = state.selection;
      try {
        const a = view.coordsAtPos(from);
        const b = view.coordsAtPos(to);
        return {
          left: Math.min(a.left, b.left),
          right: Math.max(a.right, b.right),
          top: Math.min(a.top, b.top),
          bottom: Math.max(a.bottom, b.bottom)
        };
      } catch (_) {
        return null;
      }
    },
    getTableAnchorRect() {
      if (isReadOnly || !isInTable(view.state)) return null;
      const { $from } = view.state.selection;
      for (let d = $from.depth; d >= 0; d--) {
        if ($from.node(d).type.name === "table") {
          const dom = view.nodeDOM($from.before(d));
          if (dom && dom.getBoundingClientRect) return dom.getBoundingClientRect();
        }
      }
      return null;
    },
    getTableColumnAlign() {
      if (isReadOnly) return null;
      return getActiveTableColumnAlign(view.state);
    },
    runFind(query, caseSensitive, action) {
      if (action === "clear" || !query) {
        view.dispatch(view.state.tr.setMeta(findKey, { query: "", caseSensitive: false, activeIndex: -1 }));
        return;
      }
      const prev = findKey.getState(view.state);
      const same = prev && prev.query === query && prev.caseSensitive === !!caseSensitive;
      let activeIndex = 0;
      if (same && prev.matches.length > 0) {
        if (action === "next") activeIndex = (prev.activeIndex + 1) % prev.matches.length;
        else if (action === "prev") activeIndex = (prev.activeIndex - 1 + prev.matches.length) % prev.matches.length;
        else activeIndex = Math.max(0, Math.min(prev.activeIndex, prev.matches.length - 1));
      }
      view.dispatch(view.state.tr.setMeta(findKey, { query, caseSensitive: !!caseSensitive, activeIndex }));
    },
    jumpToHeading(blockIndex, byteOffset) {
      const { doc } = view.state;
      let targetPos = -1;
      if (typeof blockIndex === "number" && blockIndex >= 0 && blockIndex < doc.childCount) {
        let pos = 0;
        for (let i = 0; i < blockIndex; i++) pos += doc.child(i).nodeSize;
        targetPos = pos;
      } else if (typeof byteOffset === "number") {
        const nlBytes = utf8Len(lineEnding);
        let acc = 0;
        let pos = 0;
        for (let i = 0; i < doc.childCount; i++) {
          const child = doc.child(i);
          const blockBytes = utf8Len(serializeBlockNode(child, lineEnding));
          if (byteOffset <= acc + blockBytes + nlBytes) {
            targetPos = pos;
            break;
          }
          acc += blockBytes + nlBytes * 2;
          pos += child.nodeSize;
        }
        if (targetPos < 0 && doc.childCount > 0) {
          targetPos = doc.content.size - doc.lastChild.nodeSize;
        }
      }
      if (targetPos >= 0) {
        const scrollAndHighlight = () => {
          const dom = view.nodeDOM(targetPos);
          if (dom && dom.scrollIntoView) {
            dom.scrollIntoView({ block: "start" });
            dom.classList.remove("zw-block-flash");
            void dom.offsetWidth;
            dom.classList.add("zw-block-flash");
            setTimeout(() => dom.classList.remove("zw-block-flash"), 900);
          }
        };
        scrollAndHighlight();
        if (doc.childCount >= 180) {
          requestAnimationFrame(() => requestAnimationFrame(scrollAndHighlight));
        }
        try {
          const tr = view.state.tr.setSelection(selectionForBlock(doc, targetPos));
          dispatchAnchored(tr, { anchorPos: targetPos, landedPos: targetPos });
        } catch (_) {}
      }
    },
    revealByteRange(startByte, _endByte, query) {
      this.jumpToHeading(-1, startByte || 0);
      if (query) this.runFind(query, false, "update");
    },
    findFirstVisibleBlockIndex(offsetPx = 12) {
      const scroller = getScrollContainer();
      if (!scroller || !view || !view.dom) return 0;
      const children = view.dom.children;
      if (!children || children.length === 0) return 0;
      const topLine = scroller.getBoundingClientRect().top + offsetPx;
      let lo = 0;
      let hi = children.length - 1;
      let ans = 0;
      while (lo <= hi) {
        const mid = (lo + hi) >> 1;
        const r = children[mid].getBoundingClientRect();
        if (r.bottom >= topLine) {
          ans = mid;
          hi = mid - 1;
        } else {
          lo = mid + 1;
        }
      }
      return ans;
    },
    syncSelectionToVisibleTop() {
      const scroller = getScrollContainer();
      if (!scroller || !view || !view.dom || !view.dom.children.length) return;
      const visIdx = this.findFirstVisibleBlockIndex(12);
      const info = topLevelRangeAt(view.state.doc, visIdx);
      if (!info) return;
      try {
        const tr = view.state.tr.setSelection(selectionForBlock(view.state.doc, info.pos));
        dispatchAnchored(tr, { anchorBlockIndex: visIdx, landedBlockIndex: visIdx });
      } catch (_) {}
    },
    getVisibleAnchorByteOffset() {
      const scroller = getScrollContainer();
      if (!scroller || !view || !view.dom || !view.dom.children.length) return 0;
      const visIdx = this.findFirstVisibleBlockIndex(24);
      const nlBytes = utf8Len(lineEnding);
      let acc = 0;
      const limit = Math.min(visIdx, view.state.doc.childCount - 1);
      for (let i = 0; i < limit; i++) {
        acc += utf8Len(serializeBlockNode(view.state.doc.child(i), lineEnding)) + nlBytes * 2;
      }
      return acc;
    },
    scrollToByteOffset(byteOffset) {
      const { doc } = view.state;
      if (!doc.childCount) return;
      const nlBytes = utf8Len(lineEnding);
      let acc = 0;
      let targetIdx = doc.childCount - 1;
      for (let i = 0; i < doc.childCount; i++) {
        const blockBytes = utf8Len(serializeBlockNode(doc.child(i), lineEnding));
        if (byteOffset <= acc + blockBytes + nlBytes) {
          targetIdx = i;
          break;
        }
        acc += blockBytes + nlBytes * 2;
      }
      const info = topLevelRangeAt(doc, targetIdx);
      const domEl = getTopLevelDom(targetIdx);
      if (domEl && domEl.scrollIntoView) {
        domEl.scrollIntoView({ block: "start" });
      }
      if (info) {
        try {
          const tr = view.state.tr.setSelection(selectionForBlock(doc, info.pos));
          dispatchAnchored(tr, { anchorBlockIndex: targetIdx, landedBlockIndex: targetIdx });
        } catch (_) {}
      }
    },
    turnBlockInto(kind, blockIndex, arg) {
      if (isReadOnly) return false;
      const idx = typeof blockIndex === "number" ? blockIndex : topLevelBlockIndexOf(view.state);
      const tr = turnBlockIntoTransaction(view.state, idx, kind, arg);
      if (!tr) return false;
      dispatchAnchored(tr, { anchorBlockIndex: idx, landedBlockIndex: idx, focus: true });
      return true;
    },
    moveBlock(fromIndex, toIndex) {
      if (isReadOnly) return false;
      const count = view.state.doc.childCount;
      const tr = moveBlockTransaction(view.state, fromIndex, toIndex);
      if (!tr) return false;
      let refOld = fromIndex;
      let refNew = toIndex > fromIndex ? toIndex - 1 : toIndex;
      if (toIndex < count && toIndex !== fromIndex) {
        refOld = toIndex;
        refNew = fromIndex < toIndex ? toIndex : toIndex + 1;
      } else if (count > 1) {
        refOld = fromIndex === count - 1 ? count - 2 : count - 1;
        refNew = fromIndex < refOld ? refOld - 1 : refOld;
      }
      dispatchAnchored(tr, {
        anchorBlockIndex: refOld,
        landedBlockIndex: refNew,
        ensureVisible: false,
        focus: true
      });
      return true;
    },
    duplicateBlock(blockIndex) {
      if (isReadOnly) return false;
      const tr = duplicateBlockTransaction(view.state, blockIndex);
      if (!tr) return false;
      dispatchAnchored(tr, {
        anchorBlockIndex: blockIndex,
        landedBlockIndex: blockIndex,
        focus: true
      });
      return true;
    },
    deleteBlock(blockIndex) {
      if (isReadOnly) return false;
      const count = view.state.doc.childCount;
      const tr = deleteBlockTransaction(view.state, blockIndex);
      if (!tr) return false;
      const landed = blockIndex < count - 1 ? blockIndex : Math.max(0, blockIndex - 1);
      dispatchAnchored(tr, {
        anchorBlockIndex: blockIndex,
        landedBlockIndex: landed,
        focus: true
      });
      return true;
    },
    mergeImageBlocks(fromIndex, targetIndex, side = "right") {
      if (isReadOnly) return false;
      const tr = mergeImageBlocksTransaction(view.state, fromIndex, targetIndex, side);
      if (!tr) return false;
      const landed = targetIndex > fromIndex ? targetIndex - 1 : targetIndex;
      dispatchAnchored(tr, {
        anchorBlockIndex: targetIndex,
        landedBlockIndex: landed,
        ensureVisible: true,
        focus: true
      });
      return true;
    },
    splitImageRow(blockIndex) {
      if (isReadOnly) return false;
      const tr = splitImageRowTransaction(view.state, blockIndex);
      if (!tr) return false;
      dispatchAnchored(tr, {
        anchorBlockIndex: blockIndex,
        landedBlockIndex: blockIndex,
        focus: true
      });
      return true;
    },
    swapImageRow(blockIndex) {
      if (isReadOnly) return false;
      const tr = swapImageRowTransaction(view.state, blockIndex);
      if (!tr) return false;
      dispatchAnchored(tr, {
        anchorBlockIndex: blockIndex,
        landedBlockIndex: blockIndex,
        focus: true
      });
      return true;
    },
    setImageRowRatio(blockIndex, ratio) {
      if (isReadOnly) return false;
      const tr = setImageRowRatioTransaction(view.state, blockIndex, ratio);
      if (!tr) return false;
      dispatchAnchored(tr, {
        anchorBlockIndex: blockIndex,
        landedBlockIndex: blockIndex,
        focus: true
      });
      return true;
    },
    extractImageFromRow(fromRowIndex, itemIndex, toGapIndex) {
      if (isReadOnly) return false;
      const count = view.state.doc.childCount;
      const tr = extractImageFromRowTransaction(view.state, fromRowIndex, itemIndex, toGapIndex);
      if (!tr) return false;
      const anchorIdx = toGapIndex < count ? toGapIndex : Math.max(0, count - 1);
      const landedAnchorIdx = toGapIndex < count ? toGapIndex + 1 : Math.max(0, count - 1);
      dispatchAnchored(tr, {
        anchorBlockIndex: anchorIdx,
        landedBlockIndex: landedAnchorIdx,
        focus: true
      });
      return true;
    },
    moveRowImageToBlock(fromRowIndex, itemIndex, targetBlockIndex, side = "right") {
      if (isReadOnly) return false;
      const tr = moveRowImageToBlockTransaction(view.state, fromRowIndex, itemIndex, targetBlockIndex, side);
      if (!tr) return false;
      dispatchAnchored(tr, {
        anchorBlockIndex: targetBlockIndex,
        landedBlockIndex: targetBlockIndex,
        ensureVisible: true,
        focus: true
      });
      return true;
    },
    getTopLevelBlockType(blockIndex) {
      const info = topLevelRangeAt(view.state.doc, blockIndex);
      return info ? getBlockKindName(info.node) : "paragraph";
    },
    getTopLevelBlockCount() {
      return view.state.doc.childCount;
    },
    insertEmptyBlockNear(blockIndex, above = false) {
      if (isReadOnly) return null;
      const targetIdx = above ? blockIndex : blockIndex + 1;
      const tr = insertEmptyBlockAtTransaction(view.state, targetIdx);
      dispatchAnchored(tr, {
        anchorBlockIndex: blockIndex,
        landedBlockIndex: above ? blockIndex + 1 : blockIndex,
        focus: true
      });
      try {
        const coords = view.coordsAtPos(view.state.selection.from);
        return { left: coords.left, top: coords.top, bottom: coords.bottom };
      } catch (_) {
        return null;
      }
    },
    setCalloutVariant(blockIndex, variant) {
      if (isReadOnly) return false;
      const info = topLevelRangeAt(view.state.doc, blockIndex);
      if (!info || info.node.type.name !== "callout") return false;
      const v = CALLOUT_VARIANT_IDS.includes(variant) ? variant : "note";
      const tr = view.state.tr.setNodeMarkup(info.pos, null, { ...info.node.attrs, variant: v });
      if (!selectionInsideNode(view.state, info.pos, info.node)) {
        try { tr.setSelection(selectionForBlock(tr.doc, info.pos)); } catch (_) {}
      }
      dispatchAnchored(tr, { anchorBlockIndex: blockIndex, landedBlockIndex: blockIndex, focus: true });
      return true;
    },
    getTopLevelBlockMarkdown(blockIndex) {
      const info = topLevelRangeAt(view.state.doc, blockIndex);
      return info ? serializeBlockNode(info.node, lineEnding) : "";
    },
    getCurrentBlockKind() {
      return getSelectedBlockKind(view.state);
    },
    getTextStats() {
      const acc = createTextStatsAccumulator();
      view.state.doc.descendants((node) => {
        if (node.isText) {
          addTextToStats(acc, node.text || "");
        } else if (node.isBlock) {
          acc.inLatin = false;
        }
        return true;
      });
      return finalizeTextStats(acc);
    },
    isMarkActive(name) {
      const mt = schema.marks[name];
      return mt ? isMarkActive(view.state, mt) : false;
    },
    focus() {
      focusPreservingScroll();
    },
    focusOrAppendTrailingParagraph() {
      if (isReadOnly) return false;
      const tr = focusOrAppendTrailingParagraphTransaction(view.state);
      if (!tr) return false;
      dispatchAnchored(tr, {
        landedBlockIndex: tr.doc.childCount - 1,
        ensureVisible: true,
        focus: true
      });
      return true;
    },
    setDefaultCodeWrap(enabled) {
      defaultCodeWrap = !!enabled;
      for (const fn of codeBlockWrapSyncs) fn();
    },
    destroy() {
      cancelDeferredHighlight();
      cancelFindRefresh();
      readOnlyListeners.clear();
      codeBlockWrapSyncs.clear();
      view.destroy();
    }
  };
}
