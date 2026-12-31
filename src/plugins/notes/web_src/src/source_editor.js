import { EditorState, Compartment } from "@codemirror/state";
import { EditorView, keymap, drawSelection, highlightSpecialChars } from "@codemirror/view";
import { defaultKeymap, history, historyKeymap, indentWithTab, undo, redo, selectAll } from "@codemirror/commands";
import { syntaxHighlighting, HighlightStyle, indentOnInput, Language, defineLanguageFacet, languageDataProp } from "@codemirror/language";
import { search, SearchQuery, setSearchQuery, findNext, findPrevious } from "@codemirror/search";
import { parser as mdLezerParser, GFM } from "@lezer/markdown";
import { tags } from "@lezer/highlight";
import { byteOffsetToCharIndex, utf8Len } from "./utils.js";
import { applyHeadingNumbersToMarkdown, removeHeadingNumbersFromMarkdown } from "./markdown.js";

const mdFacet = defineLanguageFacet({ commentTokens: { block: { open: "<!--", close: "-->" } } });
export const zwMarkdownLanguage = new Language(
  mdFacet,
  mdLezerParser.configure([
    GFM,
    { props: [languageDataProp.add({ Document: mdFacet })] }
  ]),
  [],
  "markdown"
);

const zwHighlightStyle = HighlightStyle.define([
  { tag: tags.heading, color: "var(--zw-fg)", fontWeight: "700" },
  { tag: tags.strong, fontWeight: "700" },
  { tag: tags.emphasis, fontStyle: "italic" },
  { tag: tags.strikethrough, textDecoration: "line-through", color: "var(--zw-fg-muted)" },
  { tag: [tags.link, tags.url], color: "var(--zw-accent)" },
  { tag: [tags.monospace, tags.processingInstruction], color: "var(--zw-tok-fn)" },
  { tag: [tags.keyword, tags.meta], color: "var(--zw-tok-kw)" },
  { tag: [tags.string, tags.attributeValue], color: "var(--zw-tok-str)" },
  { tag: tags.number, color: "var(--zw-tok-num)" },
  { tag: [tags.comment, tags.quote], color: "var(--zw-tok-cmt)" }
]);

const zwSourceTheme = EditorView.theme({
  "&": {
    height: "100%",
    backgroundColor: "transparent",
    color: "var(--zw-fg)",
    fontFamily: "var(--zw-font-mono)",
    fontSize: "var(--zw-code-font-size, 13px)",
    lineHeight: "var(--zw-line-height, 1.75)"
  },
  "&.cm-focused": {
    outline: "none"
  },
  ".cm-scroller": {
    fontFamily: "var(--zw-font-mono)",
    overflow: "auto",
    padding: "var(--zw-pad-top) var(--zw-pad-x) var(--zw-pad-bottom)"
  },
  ".cm-content": {
    maxWidth: "min(var(--zw-max-width, 1240px), 100%)",
    margin: "0 auto",
    padding: "6px 0 48px",
    caretColor: "var(--zw-accent)"
  },
  ".cm-line": {
    padding: "0"
  },
  ".cm-selectionBackground, &.cm-focused .cm-selectionBackground, ::selection": {
    backgroundColor: "var(--zw-accent-soft) !important"
  },
  ".cm-cursor, .cm-dropCursor": {
    borderLeftColor: "var(--zw-accent)",
    borderLeftWidth: "1.6px"
  },
  ".cm-searchMatch": {
    backgroundColor: "var(--zw-find-bg)",
    borderRadius: "2px"
  },
  ".cm-searchMatch.cm-searchMatch-selected": {
    backgroundColor: "var(--zw-find-active-bg)"
  },
  ".cm-panels": {
    display: "none"
  }
});

/**
 * Count matches for a CodeMirror SearchQuery and return 1-based active index.
 */
const MAX_SOURCE_SEARCH_MATCHES = 5000;

export function computeSearchStats(state, query) {
  if (!query || !query.valid || !query.search) {
    return { count: 0, active: 0, capped: false };
  }
  const cursor = query.getCursor(state.doc);
  const selFrom = state.selection.main.from;
  const selTo = state.selection.main.to;
  let count = 0;
  let active = 0;
  let capped = false;
  let step = cursor.next();
  while (!step.done) {
    count += 1;
    if (active === 0 && step.value.from === selFrom && step.value.to === selTo) {
      active = count;
    }
    if (count >= MAX_SOURCE_SEARCH_MATCHES) {
      capped = true;
      break;
    }
    step = cursor.next();
  }
  if (count > 0 && active === 0) active = 1;
  return { count, active, capped };
}

const SOURCE_FENCE_OPEN_RE = /^( {0,3})(`{3,}|~{3,})([A-Za-z0-9_+#.-]*)$/;
const SOURCE_FENCE_START_RE = /^ {0,3}(`{3,}|~{3,})(.*)$/;

function computeFenceState(doc, upToLine, skipLine) {
  let open = null;
  const maxLine = Math.min(doc.lines, Math.max(0, upToLine));
  for (let ln = 1; ln <= maxLine; ln++) {
    if (ln === skipLine) continue;
    const text = doc.line(ln).text;
    if (open === null) {
      const m = SOURCE_FENCE_START_RE.exec(text);
      if (m) {
        const marker = m[1];
        const rest = m[2] || "";
        if (marker[0] !== "`" || rest.indexOf("`") === -1) {
          open = { char: marker[0], len: marker.length };
        }
      }
    } else {
      const trimmed = text.replace(/^ {0,3}/, "");
      let count = 0;
      while (count < trimmed.length && trimmed[count] === open.char) count += 1;
      if (count >= open.len && trimmed.slice(count).trim() === "") {
        open = null;
      }
    }
  }
  return open;
}

export function createSourceEnterTransaction(state) {
  if (state.readOnly || state.selection.ranges.length !== 1 || !state.selection.main.empty) {
    return null;
  }
  const head = state.selection.main.head;
  const line = state.doc.lineAt(head);
  if (head !== line.to) return null;
  const match = SOURCE_FENCE_OPEN_RE.exec(line.text);
  if (!match) return null;
  if (computeFenceState(state.doc, line.number - 1, -1) !== null) return null;
  if (computeFenceState(state.doc, state.doc.lines, line.number) !== null) return null;

  const indent = match[1];
  const fence = match[2];
  const insert = "\n" + indent + "\n" + indent + fence;
  return {
    changes: { from: head, to: head, insert },
    selection: { anchor: head + 1 + indent.length },
    scrollIntoView: true
  };
}

export function createSourceEditor(mountEl, callbacks = {}) {
  const readOnlyCompartment = new Compartment();
  const editableCompartment = new Compartment();
  let isReadOnly = false;
  let suppressChange = false;
  let currentQuery = null;

  function wrapSelection(view, prefix, suffix, placeholder) {
    if (isReadOnly) return false;
    const { from, to } = view.state.selection.main;
    const selected = view.state.sliceDoc(from, to) || placeholder;
    const insert = prefix + selected + suffix;
    view.dispatch({
      changes: { from, to, insert },
      selection: {
        anchor: from + prefix.length,
        head: from + prefix.length + selected.length
      },
      scrollIntoView: true
    });
    view.focus();
    return true;
  }

  function insertSnippet(view, snippet) {
    if (isReadOnly) return false;
    const { from, to } = view.state.selection.main;
    const before = from > 0 ? view.state.sliceDoc(Math.max(0, from - 2), from) : "\n\n";
    const lead = before.endsWith("\n\n") ? "" : (before.endsWith("\n") ? "\n" : "\n\n");
    const insert = lead + snippet + "\n\n";
    const caret = from + insert.length;
    view.dispatch({
      changes: { from, to, insert },
      selection: { anchor: caret },
      scrollIntoView: true
    });
    view.focus();
    return true;
  }

  const hostKeymap = keymap.of([
    {
      key: "Mod-f",
      run: () => {
        if (callbacks.onOpenFind) callbacks.onOpenFind();
        return true;
      }
    },
    {
      key: "Mod-s",
      run: () => {
        if (callbacks.onSaveNow) callbacks.onSaveNow();
        return true;
      }
    },
    {
      key: "Mod-b",
      run: (v) => wrapSelection(v, "**", "**", "粗体文本")
    },
    {
      key: "Mod-i",
      run: (v) => wrapSelection(v, "*", "*", "斜体文本")
    },
    {
      key: "Mod-e",
      run: (v) => wrapSelection(v, "`", "`", "code")
    },
    {
      key: "Enter",
      run: (v) => {
        if (isReadOnly) return false;
        const spec = createSourceEnterTransaction(v.state);
        if (!spec) return false;
        v.dispatch(spec);
        return true;
      }
    },
    {
      key: "Mod-k",
      run: (v) => wrapSelection(v, "[", "](https://)", "链接文本")
    }
  ]);

  const extensions = [
    highlightSpecialChars(),
    history(),
    drawSelection(),
    indentOnInput(),
    zwMarkdownLanguage,
    syntaxHighlighting(zwHighlightStyle),
    search({ top: false }),
    zwSourceTheme,
    EditorView.lineWrapping,
    readOnlyCompartment.of(EditorState.readOnly.of(false)),
    editableCompartment.of(EditorView.editable.of(true)),
    hostKeymap,
    keymap.of([indentWithTab, ...defaultKeymap, ...historyKeymap]),
    EditorView.domEventHandlers({
      compositionstart() {
        if (callbacks.onImeState) callbacks.onImeState(true);
      },
      compositionend() {
        if (callbacks.onImeState) callbacks.onImeState(false);
      },
      blur() {
        if (callbacks.onImeState) callbacks.onImeState(false);
      },
      paste(event) {
        if (isReadOnly) return false;
        const cd = event.clipboardData;
        if (!cd) return false;
        const items = Array.from(cd.items || []);
        if (items.some((it) => it.kind === "file" && /^image\//i.test(it.type || ""))) {
          event.preventDefault();
          if (callbacks.onPasteImage) callbacks.onPasteImage();
          return true;
        }
        return false;
      }
    }),
    EditorView.updateListener.of((update) => {
      if (update.docChanged && !suppressChange) {
        if (callbacks.onDocChanged) callbacks.onDocChanged();
      }
    })
  ];

  const view = new EditorView({
    state: EditorState.create({ doc: "", extensions }),
    parent: mountEl
  });

  const onSourceScroll = () => {
    if (callbacks.onSourceScroll) callbacks.onSourceScroll();
  };
  const onSourceScrollEnd = () => {
    if (callbacks.onSourceScrollEnd) callbacks.onSourceScrollEnd();
  };
  if (view.scrollDOM) {
    view.scrollDOM.addEventListener("scroll", onSourceScroll, { passive: true });
    view.scrollDOM.addEventListener("scrollend", onSourceScrollEnd, { passive: true });
  }

  function reportFindStats() {
    if (!callbacks.onFindStatus) return;
    if (!currentQuery || !currentQuery.search) {
      callbacks.onFindStatus({ count: 0, active: 0, capped: false });
      return;
    }
    callbacks.onFindStatus(computeSearchStats(view.state, currentQuery));
  }

  return {
    view,
    setDocument(text, readOnly = false) {
      isReadOnly = !!readOnly;
      currentQuery = null;
      suppressChange = true;
      try {
        view.setState(
          EditorState.create({
            doc: String(text || "").replace(/\r\n/g, "\n"),
            extensions: [
              ...extensions.slice(0, -1),
              EditorView.updateListener.of((update) => {
                if (update.docChanged && !suppressChange) {
                  if (callbacks.onDocChanged) callbacks.onDocChanged();
                }
              })
            ]
          })
        );
        view.dispatch({
          effects: [
            readOnlyCompartment.reconfigure(EditorState.readOnly.of(isReadOnly)),
            editableCompartment.reconfigure(EditorView.editable.of(!isReadOnly))
          ]
        });
      } finally {
        suppressChange = false;
      }
    },
    getMarkdown() {
      return view.state.doc.toString();
    },
    getDocLength() {
      return view.state.doc.length;
    },
    setReadOnly(ro) {
      isReadOnly = !!ro;
      view.dispatch({
        effects: [
          readOnlyCompartment.reconfigure(EditorState.readOnly.of(isReadOnly)),
          editableCompartment.reconfigure(EditorView.editable.of(!isReadOnly))
        ]
      });
    },
    execCommand(cmd, arg) {
      if (cmd === "undo") {
        if (!isReadOnly) undo(view);
        return true;
      }
      if (cmd === "redo") {
        if (!isReadOnly) redo(view);
        return true;
      }
      if (cmd === "select_all") {
        selectAll(view);
        return true;
      }
      if (isReadOnly) return false;
      if (cmd === "apply_heading_numbers") {
        const cur = view.state.doc.toString();
        const next = applyHeadingNumbersToMarkdown(cur);
        if (next === cur) return false;
        view.dispatch({ changes: { from: 0, to: cur.length, insert: next } });
        return true;
      }
      if (cmd === "remove_heading_numbers") {
        const cur = view.state.doc.toString();
        const next = removeHeadingNumbersFromMarkdown(cur);
        if (next === cur) return false;
        view.dispatch({ changes: { from: 0, to: cur.length, insert: next } });
        return true;
      }
      switch (cmd) {
        case "bold": return wrapSelection(view, "**", "**", "粗体文本");
        case "italic": return wrapSelection(view, "*", "*", "斜体文本");
        case "strike": return wrapSelection(view, "~~", "~~", "删除线");
        case "inline_code": return wrapSelection(view, "`", "`", "code");
        case "inline_math": return wrapSelection(view, "$", "$", "E=mc^2");
        case "link": return wrapSelection(view, "[", "](https://)", "链接文本");
        case "h1": case "h2": case "h3": case "h4": case "h5": case "h6": {
          const lvl = parseInt(cmd.slice(1), 10);
          return insertSnippet(view, "#".repeat(lvl) + " 标题");
        }
        case "bullet_list": return insertSnippet(view, "- 列表项");
        case "ordered_list": return insertSnippet(view, "1. 列表项");
        case "task_list": return insertSnippet(view, "- [ ] 待办事项");
        case "quote": return insertSnippet(view, "> 引用内容");
        case "hr": return insertSnippet(view, "---");
        case "code_block": return insertSnippet(view, "```" + (arg || "") + "\n\n```");
        case "math_block": return insertSnippet(view, "$$\n\\sum_{i=1}^{n} x_i\n$$");
        case "mermaid": return insertSnippet(view, "```mermaid\nflowchart LR\n  A[开始] --> B{判断}\n  B -->|通过| C[完成]\n```");
        case "table": return insertSnippet(view, "| 列 1 | 列 2 | 列 3 |\n| :--- | :--- | :--- |\n| 内容 | 内容 | 内容 |");
        default: return false;
      }
    },
    insertImageAsset(alt, relativePath) {
      if (!relativePath || isReadOnly) return;
      const label = alt || "图片";
      insertSnippet(view, "![" + label + "](" + relativePath + ")");
    },
    runFind(queryStr, caseSensitive, action) {
      if (action === "clear" || !queryStr) {
        currentQuery = null;
        view.dispatch({ effects: setSearchQuery.of(new SearchQuery({ search: "" })) });
        reportFindStats();
        return;
      }
      const needsReset =
        !currentQuery ||
        currentQuery.search !== queryStr ||
        currentQuery.caseSensitive !== !!caseSensitive;
      if (needsReset || action === "update") {
        currentQuery = new SearchQuery({
          search: queryStr,
          caseSensitive: !!caseSensitive
        });
        view.dispatch({ effects: setSearchQuery.of(currentQuery) });
        const stats = computeSearchStats(view.state, currentQuery);
        if (stats.count > 0 && needsReset) {
          findNext(view);
        }
      } else if (action === "next") {
        findNext(view);
      } else if (action === "prev") {
        findPrevious(view);
      }
      reportFindStats();
    },
    jumpToByteOffset(byteOffset) {
      const full = view.state.doc.toString();
      const pos = Math.min(full.length, byteOffsetToCharIndex(full, byteOffset || 0));
      view.dispatch({ selection: { anchor: pos }, scrollIntoView: true });
      view.focus();
    },
    revealByteRange(startByte, endByte, query) {
      const full = view.state.doc.toString();
      const s = Math.min(full.length, byteOffsetToCharIndex(full, startByte || 0));
      const e = Math.min(full.length, Math.max(s, byteOffsetToCharIndex(full, endByte || startByte || 0)));
      view.dispatch({ selection: { anchor: s, head: e }, scrollIntoView: true });
      if (query) this.runFind(query, false, "update");
    },
    getInsertByteOffset() {
      const pos = view.state.selection.main.from;
      return utf8Len(view.state.sliceDoc(0, pos));
    },
    getVisibleAnchorByteOffset() {
      if (!view.scrollDOM) return 0;
      try {
        const block = view.lineBlockAtHeight(view.scrollDOM.scrollTop + 8);
        return utf8Len(view.state.sliceDoc(0, block.from));
      } catch (_) {
        return 0;
      }
    },
    scrollToByteOffset(byteOffset) {
      const full = view.state.doc.toString();
      const pos = Math.min(full.length, byteOffsetToCharIndex(full, byteOffset || 0));
      view.dispatch({
        selection: { anchor: pos },
        effects: EditorView.scrollIntoView(pos, { y: "start", yMargin: 24 })
      });
    },
    focus() {
      const scroller = view.scrollDOM;
      const top = scroller ? scroller.scrollTop : 0;
      const left = scroller ? scroller.scrollLeft : 0;
      view.focus();
      if (scroller) {
        if (scroller.scrollTop !== top) scroller.scrollTop = top;
        if (scroller.scrollLeft !== left) scroller.scrollLeft = left;
      }
    },
    getScrollTop() {
      return view.scrollDOM ? view.scrollDOM.scrollTop : 0;
    },
    setScrollTop(y) {
      if (view.scrollDOM) view.scrollDOM.scrollTop = y || 0;
    },
    getTopVisibleLine() {
      if (!view.scrollDOM) return 0;
      try {
        const block = view.lineBlockAtHeight(view.scrollDOM.scrollTop + 24);
        return Math.max(0, view.state.doc.lineAt(block.from).number - 1);
      } catch (_) {
        return 0;
      }
    },
    getScrollMetrics() {
      if (!view.scrollDOM) return { scrollTop: 0, scrollHeight: 0, clientHeight: 0 };
      return {
        scrollTop: view.scrollDOM.scrollTop || 0,
        scrollHeight: view.scrollDOM.scrollHeight || 0,
        clientHeight: view.scrollDOM.clientHeight || 0
      };
    },
    scrollToTop() {
      if (view.scrollDOM) view.scrollDOM.scrollTo({ top: 0, behavior: "smooth" });
    },
    scrollToBottom() {
      if (view.scrollDOM) {
        view.scrollDOM.scrollTo({ top: Math.max(0, view.scrollDOM.scrollHeight - view.scrollDOM.clientHeight), behavior: "smooth" });
      }
    },
    selectAll() {
      return selectAll(view);
    },
    destroy() {
      if (view.scrollDOM) {
        view.scrollDOM.removeEventListener("scroll", onSourceScroll);
        view.scrollDOM.removeEventListener("scrollend", onSourceScrollEnd);
      }
      view.destroy();
    }
  };
}
