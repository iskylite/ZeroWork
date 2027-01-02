import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { resolve, dirname } from "node:path";
import { fileURLToPath } from "node:url";

import { EditorState } from "@codemirror/state";
import { SearchQuery } from "@codemirror/search";
import { EditorState as PmEditorState, NodeSelection, TextSelection } from "prosemirror-state";
import { history, undo as pmUndo, redo as pmRedo } from "prosemirror-history";
import { baseKeymap, chainCommands, deleteSelection } from "prosemirror-commands";
import { addRowAfter } from "prosemirror-tables";

import { notesSchema } from "../src/schema.js";
import {
  buildInputRules,
  createRichEnterCommand,
  createRichBackspaceCommand,
  createRichSelectAllCommand,
  createCodeBlockShiftTabCommand,
  computeDirtyRanges,
  turnBlockIntoTransaction,
  moveBlockTransaction,
  duplicateBlockTransaction,
  deleteBlockTransaction,
  insertEmptyBlockAtTransaction,
  focusOrAppendTrailingParagraphTransaction,
  mergeImageBlocksTransaction,
  splitImageRowTransaction,
  splitImageRowAtPosTransaction,
  swapImageRowTransaction,
  swapImageRowAtPosTransaction,
  setImageRowRatioTransaction,
  setImageRowRatioAtPosTransaction,
  removeImageFromRowTransaction,
  removeImageFromRowAtPosTransaction,
  setInlineImageWidthAtPosTransaction,
  extractImageFromRowTransaction,
  moveRowImageToBlockTransaction,
  setTableColumnAlign,
  addTableRowPreservingAlign,
  createTableAlignNormalizePlugin,
  getActiveTableColumnAlign
} from "../src/rich_editor.js";
import {
  parseMarkdownToDoc,
  serializeDocToMarkdown,
  computeDefaultTableColumnLayout,
  hasLeadingHeadingNumber,
  formatHeadingNumber,
  leadingHeadingNumberLength,
  stripLeadingHeadingNumber,
  applyHeadingNumbersToMarkdown,
  removeHeadingNumbersFromMarkdown,
  extractOutlineFromDoc,
  extractOutlineFromMarkdown,
  computeOutlineSignature,
  computeDocInsertByteOffset
} from "../src/markdown.js";
import {
  sanitizeLinkUrl,
  isAssetRelativePath,
  isSafeRelativeImagePath,
  resolveImageUrl,
  unresolveImageUrl,
  utf8Len,
  countTextStats,
  findActiveHeadingIndex,
  buildCodeDownloadFilename
} from "../src/utils.js";
import { texToMathML } from "../src/mathml.js";
import { renderMermaidSvg } from "../src/mermaid.js";
import { tokenizeCode } from "../src/code_highlight.js";
import { computeSearchStats, createSourceEnterTransaction, zwMarkdownLanguage } from "../src/source_editor.js";
import { computeTreeStructureKey, createSidebar } from "../src/sidebar.js";
import {
  findVisibleBlockRange,
  sanitizeGhostSubtree,
  createNoteTransition
} from "../src/note_transition.js";

const here = dirname(fileURLToPath(import.meta.url));
const bundlePath = resolve(here, "../../web_assets/editor.js");

test("Markdown <-> ProseMirror round-trip preserves core GFM, math, mermaid, assets, comments", () => {
  const digest = "a".repeat(64);
  const sample = [
    "# 一级标题",
    "",
    "普通段落包含 **加粗**、*斜体*、~~删除线~~、`行内代码`、[链接](https://example.com) 与 $x^2 + y^2 = z^2$。",
    "",
    "价格 $100 和 $200 不会被误识别为公式。",
    "",
    "## 二级标题",
    "",
    "- 列表项 A",
    "- 列表项 B",
    "  - 嵌套子项",
    "",
    "- [ ] 待办 1",
    "- [x] 已完成 2",
    "",
    "1. 第一步",
    "2. 第二步",
    "",
    "> 引用段落",
    "",
    "| 名称 | 数量 | 备注 |",
    "| :--- | :---: | ---: |",
    "| foo | 10 | a\\|b |",
    "",
    "```zig",
    "pub fn main() void {}",
    "```",
    "",
    "```mermaid",
    "flowchart LR",
    "  A[开始] --> B[结束]",
    "```",
    "",
    "$$",
    "\\sum_{i=1}^{n} x_i",
    "$$",
    "",
    `![架构图](assets/${digest}.png)`,
    "",
    "<!-- 保留注释 -->",
    "",
    "---"
  ].join("\n") + "\n";

  const { doc, lineEnding, trailingNewline } = parseMarkdownToDoc(sample, notesSchema);
  assert.equal(lineEnding, "\n");
  assert.equal(trailingNewline, true);

  const output = serializeDocToMarkdown(doc, { lineEnding, trailingNewline });
  const reparsed = parseMarkdownToDoc(output, notesSchema);
  const output2 = serializeDocToMarkdown(reparsed.doc, { lineEnding, trailingNewline });

  // Idempotent round-trip
  assert.equal(output2, output);

  // Structural assertions
  assert.ok(output.includes("# 一级标题"));
  assert.ok(output.includes("**加粗**"));
  assert.ok(output.includes("*斜体*"));
  assert.ok(output.includes("~~删除线~~"));
  assert.ok(output.includes("`行内代码`"));
  assert.ok(output.includes("[链接](https://example.com)"));
  assert.ok(output.includes("$x^2 + y^2 = z^2$"));
  assert.ok(output.includes("价格 $100 和 $200"));
  assert.ok(output.includes("- [ ] 待办 1"));
  assert.ok(output.includes("- [x] 已完成 2"));
  assert.ok(output.includes("| foo | 10 | a\\|b |"));
  assert.ok(output.includes("```zig\npub fn main() void {}\n```"));
  assert.ok(output.includes("```mermaid\nflowchart LR\n  A[开始] --> B[结束]\n```"));
  assert.ok(output.includes("$$\n\\sum_{i=1}^{n} x_i\n$$"));
  assert.ok(output.includes(`![架构图](assets/${digest}.png)`));
  assert.ok(output.includes("<!-- 保留注释 -->"));
  assert.ok(output.endsWith("---\n"));
});

test("Markdown CRLF and code blocks containing triple backticks", () => {
  const md = "~~~~markdown\r\n```js\r\nconsole.log(1)\r\n```\r\n~~~~\r\n";
  const parsed = parseMarkdownToDoc(md, notesSchema);
  assert.equal(parsed.lineEnding, "\r\n");
  assert.equal(parsed.trailingNewline, true);
  const out = serializeDocToMarkdown(parsed.doc, parsed);
  assert.ok(out.startsWith("~~~~markdown\r\n"));
  assert.ok(out.includes("```js\r\nconsole.log(1)\r\n```"));
  assert.ok(out.endsWith("\r\n~~~~\r\n"));
});

test("sanitizeLinkUrl and asset resolution security guards", () => {
  assert.equal(sanitizeLinkUrl("https://example.com/a?b=1"), "https://example.com/a?b=1");
  assert.equal(sanitizeLinkUrl("http://localhost:8080"), "http://localhost:8080");
  assert.equal(sanitizeLinkUrl("mailto:test@example.com"), "mailto:test@example.com");
  assert.equal(sanitizeLinkUrl("#section"), "#section");
  assert.equal(sanitizeLinkUrl("./doc.md"), "./doc.md");
  assert.equal(sanitizeLinkUrl("javascript:alert(1)"), "");
  assert.equal(sanitizeLinkUrl("JAVASCRIPT:void(0)"), "");
  assert.equal(sanitizeLinkUrl("data:text/html,<script>alert(1)</script>"), "");
  assert.equal(sanitizeLinkUrl("vbscript:msgbox(1)"), "");

  const rel = "assets/" + "0123456789abcdef".repeat(4) + ".png";
  assert.equal(isAssetRelativePath(rel), true);
  assert.equal(isAssetRelativePath("../secret.png"), false);
  assert.equal(resolveImageUrl(rel, "lib1"), `zw-note-asset://lib1/${rel}`);
});

test("texToMathML produces native MathML Core output", () => {
  const ml = texToMathML("\\frac{a+b}{c^2}", true);
  assert.ok(ml.startsWith('<math xmlns="http://www.w3.org/1998/Math/MathML" display="block">'));
  assert.ok(ml.includes("<mfrac>"));
  assert.ok(ml.includes("<msup>"));
  assert.ok(ml.endsWith("</math>"));
});

test("renderMermaidSvg supports flowchart, sequenceDiagram, escapes HTML, and falls back for unsupported types", () => {
  const fc = renderMermaidSvg("flowchart LR\n  A[<script>] --> B[Done]");
  assert.ok(fc.includes("<svg"));
  assert.ok(fc.includes("&lt;script&gt;"));
  assert.ok(!fc.includes("<script>"));

  const seq = renderMermaidSvg("sequenceDiagram\n  Alice->>Bob: hi");
  assert.ok(seq.includes("<svg"));
  assert.ok(seq.includes("Alice"));
  assert.ok(seq.includes("Bob"));

  const cls = renderMermaidSvg("classDiagram\n  class Animal");
  assert.ok(cls.includes("zw-mermaid-fallback"));
  assert.ok(cls.includes("classDiagram"));
});

test("tokenizeCode highlights tokens and skips >32KB inputs", () => {
  const tokens = tokenizeCode('pub fn main() { // hi\n  const x = 42; return "ok"; }');
  const classes = new Set(tokens.map((t) => t.cls));
  assert.ok(classes.has("zw-tok-kw"));
  assert.ok(classes.has("zw-tok-fn"));
  assert.ok(classes.has("zw-tok-cmt"));
  assert.ok(classes.has("zw-tok-num"));
  assert.ok(classes.has("zw-tok-str"));

  const huge = "const a = 1;\n".repeat(3000);
  assert.ok(huge.length > 32000);
  assert.equal(tokenizeCode(huge).length, 0);
});

test("outline extraction and UTF-8 insert byte offset calculation", () => {
  const md = "# 第一章\n\n中文正文\n\n## 小节\n\n内容";
  const { doc, lineEnding } = parseMarkdownToDoc(md, notesSchema);
  const richOutline = extractOutlineFromDoc(doc, lineEnding);
  assert.equal(richOutline.length, 2);
  assert.equal(richOutline[0].number, "1");
  assert.equal(richOutline[0].text, "第一章");
  assert.equal(richOutline[0].byte_offset, 0);
  assert.equal(richOutline[1].number, "1.1");
  assert.equal(richOutline[1].text, "小节");
  assert.equal(richOutline[1].byte_offset, utf8Len("# 第一章\n\n中文正文\n\n"));

  const srcOutline = extractOutlineFromMarkdown(md);
  assert.equal(srcOutline.length, 2);
  assert.equal(srcOutline[1].number, "1.1");

  const insertAtFirst = computeDocInsertByteOffset(doc, 1, lineEnding);
  assert.equal(insertAtFirst, utf8Len("# 第一章"));
});

test("CodeMirror 6 state, markdown extension, and search stats", () => {
  const docText = "# Title\n\nhello world hello\n";
  const state = EditorState.create({
    doc: docText,
    selection: { anchor: 9, head: 14 },
    extensions: [zwMarkdownLanguage]
  });
  const q = new SearchQuery({ search: "hello", caseSensitive: true });
  const stats = computeSearchStats(state, q);
  assert.equal(stats.count, 2);
  assert.equal(stats.active, 1);
});

test("turnBlockIntoTransaction converts losslessly across block types", () => {
  const { doc } = parseMarkdownToDoc("Hello **world**", notesSchema);
  let st = PmEditorState.create({ doc, schema: notesSchema });

  const steps = [
    ["h2", "## Hello **world**"],
    ["task_list", "- [ ] Hello **world**"],
    ["bullet_list", "- Hello **world**"],
    ["ordered_list", "1. Hello **world**"],
    ["quote", "> Hello **world**"],
    ["code_block", "```\nHello world\n```"],
    ["paragraph", "Hello world"]
  ];
  for (const [kind, expected] of steps) {
    const tr = turnBlockIntoTransaction(st, 0, kind);
    assert.ok(tr, `expected transaction for ${kind}`);
    st = st.apply(tr);
    assert.equal(serializeDocToMarkdown(st.doc), expected, `mismatch after converting to ${kind}`);
  }

  // Multi-item list conversion preserves all items and checked states
  const multi = parseMarkdownToDoc("- [x] Done\n- [ ] Todo", notesSchema);
  let st2 = PmEditorState.create({ doc: multi.doc, schema: notesSchema });
  st2 = st2.apply(turnBlockIntoTransaction(st2, 0, "ordered_list"));
  assert.equal(serializeDocToMarkdown(st2.doc), "1. Done\n2. Todo");
  st2 = st2.apply(turnBlockIntoTransaction(st2, 0, "paragraph"));
  assert.equal(serializeDocToMarkdown(st2.doc), "Done\n\nTodo");
});

test("moveBlockTransaction, duplicateBlockTransaction, deleteBlockTransaction", () => {
  const { doc } = parseMarkdownToDoc("One\n\nTwo\n\nThree", notesSchema);
  let st = PmEditorState.create({ doc, schema: notesSchema });

  // No-op moves return null
  assert.equal(moveBlockTransaction(st, 0, 0), null);
  assert.equal(moveBlockTransaction(st, 0, 1), null);

  // Move "One" to the end
  st = st.apply(moveBlockTransaction(st, 0, 3));
  assert.equal(serializeDocToMarkdown(st.doc), "Two\n\nThree\n\nOne");

  // Move "One" back to top
  st = st.apply(moveBlockTransaction(st, 2, 0));
  assert.equal(serializeDocToMarkdown(st.doc), "One\n\nTwo\n\nThree");

  // Duplicate middle block
  st = st.apply(duplicateBlockTransaction(st, 1));
  assert.equal(serializeDocToMarkdown(st.doc), "One\n\nTwo\n\nTwo\n\nThree");

  // Delete down to a single block keeps document valid
  st = st.apply(deleteBlockTransaction(st, 1));
  st = st.apply(deleteBlockTransaction(st, 1));
  st = st.apply(deleteBlockTransaction(st, 1));
  assert.equal(serializeDocToMarkdown(st.doc), "One");
  st = st.apply(deleteBlockTransaction(st, 0));
  assert.equal(st.doc.childCount, 1);
  assert.equal(serializeDocToMarkdown(st.doc), "");
});

test("Markdown <-> ProseMirror round-trip for Lark Docs Callout, Toggle, and Highlight", () => {
  const sample = [
    "普通段落包含 ==重点高亮文字== 以及 ==**加粗高亮**==。",
    "",
    "> [!NOTE]",
    "> 这是一条信息提示。",
    ">",
    "> 第二段内容。",
    "",
    "> [!TIP]",
    "> 实用技巧。",
    "",
    "> [!WARNING]",
    "> 注意风险。",
    "",
    "> [!CAUTION]",
    "> 危险操作。",
    "",
    "<details open>",
    "<summary>展开详情</summary>",
    "",
    "折叠内容第一段。",
    "",
    "- 列表 A",
    "- 列表 B",
    "",
    "</details>",
    "",
    "<details>",
    "<summary>默认收起</summary>",
    "",
    "隐藏的排查日志。",
    "",
    "</details>"
  ].join("\n") + "\n";

  const parsed = parseMarkdownToDoc(sample, notesSchema);
  const out = serializeDocToMarkdown(parsed.doc, parsed);
  const reparsed = parseMarkdownToDoc(out, notesSchema);
  const out2 = serializeDocToMarkdown(reparsed.doc, parsed);

  assert.equal(out2, out);
  assert.ok(out.includes("==重点高亮文字=="));
  assert.ok(out.includes("==**加粗高亮**=="));
  assert.ok(out.includes("> [!NOTE]\n> 这是一条信息提示。"));
  assert.ok(out.includes("> [!TIP]\n> 实用技巧。"));
  assert.ok(out.includes("> [!WARNING]\n> 注意风险。"));
  assert.ok(out.includes("> [!CAUTION]\n> 危险操作。"));
  assert.ok(out.includes("<details open>\n<summary>展开详情</summary>"));
  assert.ok(out.includes("<details>\n<summary>默认收起</summary>"));
});

test("turnBlockIntoTransaction converts callout/toggle and insertEmptyBlockAtTransaction inserts paragraph", () => {
  const { doc } = parseMarkdownToDoc("重点说明", notesSchema);
  let st = PmEditorState.create({ doc, schema: notesSchema });

  st = st.apply(turnBlockIntoTransaction(st, 0, "callout", "tip"));
  assert.equal(serializeDocToMarkdown(st.doc), "> [!TIP]\n> 重点说明");

  st = st.apply(turnBlockIntoTransaction(st, 0, "toggle_block"));
  assert.equal(serializeDocToMarkdown(st.doc), "<details open>\n<summary>重点说明</summary>\n</details>");

  st = st.apply(turnBlockIntoTransaction(st, 0, "paragraph"));
  assert.equal(st.doc.firstChild.type.name, "paragraph");
  assert.equal(st.doc.firstChild.textContent, "重点说明");

  // Insert empty paragraph at top and bottom
  st = st.apply(insertEmptyBlockAtTransaction(st, 0));
  assert.equal(st.doc.firstChild.type.name, "paragraph");
  assert.equal(st.doc.firstChild.content.size, 0);
});

test("image_block round-trips both standard Markdown and resized HTML width", () => {
  const digest = "b".repeat(64);
  const sample = [
    `![普通图片](assets/${digest}.png)`,
    "",
    `<img src="assets/${digest}.png" alt="缩放截图" width="480">`
  ].join("\n") + "\n";

  const parsed = parseMarkdownToDoc(sample, notesSchema);
  assert.equal(parsed.doc.childCount, 2);
  assert.equal(parsed.doc.child(0).type.name, "image_block");
  assert.equal(parsed.doc.child(0).attrs.width, null);
  assert.equal(parsed.doc.child(1).type.name, "image_block");
  assert.equal(parsed.doc.child(1).attrs.width, 480);
  assert.equal(parsed.doc.child(1).attrs.alt, "缩放截图");

  const out = serializeDocToMarkdown(parsed.doc, parsed);
  assert.equal(out, sample);
});

test("image_row round-trips side-by-side Markdown and drag-merge/swap/split/extract transactions", () => {
  const d1 = "1".repeat(64);
  const d2 = "2".repeat(64);
  const d3 = "3".repeat(64);
  const sample = [
    `![左图](assets/${d1}.png) ![右图](assets/${d2}.png)`,
    "",
    `![第三张](assets/${d3}.png)`
  ].join("\n") + "\n";

  const parsed = parseMarkdownToDoc(sample, notesSchema);
  assert.equal(parsed.doc.childCount, 2);
  assert.equal(parsed.doc.child(0).type.name, "image_row");
  assert.equal(parsed.doc.child(0).attrs.items.length, 2);
  assert.equal(parsed.doc.child(0).attrs.items[0].alt, "左图");
  assert.equal(parsed.doc.child(0).attrs.items[1].alt, "右图");
  assert.equal(serializeDocToMarkdown(parsed.doc, parsed), sample);

  // Swap left/right inside image_row
  let st = PmEditorState.create({ doc: parsed.doc, schema: notesSchema });
  st = st.apply(swapImageRowTransaction(st, 0));
  assert.equal(
    serializeDocToMarkdown(st.doc),
    `![右图](assets/${d2}.png) ![左图](assets/${d1}.png)\n\n![第三张](assets/${d3}.png)`
  );

  // Split image_row back into two single-row image_blocks
  st = st.apply(splitImageRowTransaction(st, 0));
  assert.equal(st.doc.childCount, 3);
  assert.equal(st.doc.child(0).type.name, "image_block");
  assert.equal(st.doc.child(1).type.name, "image_block");

  // Drag-merge block 2 onto left of block 0
  st = st.apply(mergeImageBlocksTransaction(st, 2, 0, "left"));
  assert.equal(st.doc.childCount, 2);
  assert.equal(st.doc.child(0).type.name, "image_row");
  assert.equal(st.doc.child(0).attrs.items[0].alt, "第三张");
  assert.equal(st.doc.child(0).attrs.items[1].alt, "右图");

  // Move item 0 from row 0 onto right of single image at index 1
  st = st.apply(moveRowImageToBlockTransaction(st, 0, 0, 1, "right"));
  assert.equal(st.doc.childCount, 2);
  assert.equal(st.doc.child(0).type.name, "image_block");
  assert.equal(st.doc.child(0).attrs.alt, "右图");
  assert.equal(st.doc.child(1).type.name, "image_row");
  assert.equal(st.doc.child(1).attrs.items[0].alt, "左图");
  assert.equal(st.doc.child(1).attrs.items[1].alt, "第三张");

  // Extract item 1 from row 1 to top gap 0
  st = st.apply(extractImageFromRowTransaction(st, 1, 1, 0));
  assert.equal(st.doc.childCount, 3);
  assert.equal(st.doc.child(0).attrs.alt, "第三张");
  assert.equal(st.doc.child(1).attrs.alt, "右图");
  assert.equal(st.doc.child(2).attrs.alt, "左图");

  // Re-merge and remove one item unwraps remaining to image_block
  st = st.apply(mergeImageBlocksTransaction(st, 0, 1, "right"));
  st = st.apply(removeImageFromRowTransaction(st, 0, 0));
  assert.equal(st.doc.child(0).type.name, "image_block");
  assert.equal(st.doc.child(0).attrs.alt, "第三张");
});

test("image_row ratio allocation round-trips as percentage widths and swaps proportionally", () => {
  const d1 = "4".repeat(64);
  const d2 = "5".repeat(64);
  const sample = `<img src="assets/${d1}.png" alt="宽表" width="65%"> <img src="assets/${d2}.png" alt="终端" width="35%">\n`;

  const parsed = parseMarkdownToDoc(sample, notesSchema);
  assert.equal(parsed.doc.childCount, 1);
  assert.equal(parsed.doc.child(0).type.name, "image_row");
  assert.equal(parsed.doc.child(0).attrs.ratio, 65);
  assert.equal(serializeDocToMarkdown(parsed.doc, parsed), sample);

  // Swap left/right inverts 65/35 -> 35/65 and selects the row without scrollIntoView
  let st = PmEditorState.create({ doc: parsed.doc, schema: notesSchema });
  const swapTr = swapImageRowTransaction(st, 0);
  assert.equal(swapTr.scrolledIntoView, false);
  assert.ok(swapTr.selection instanceof NodeSelection);
  assert.equal(swapTr.selection.from, 0);
  st = st.apply(swapTr);
  assert.equal(st.doc.child(0).attrs.ratio, 35);
  assert.equal(
    serializeDocToMarkdown(st.doc),
    `<img src="assets/${d2}.png" alt="终端" width="35%"> <img src="assets/${d1}.png" alt="宽表" width="65%">`
  );

  // Explicit ratio update clamps to [20, 80] and 50 returns to clean Markdown syntax
  const clampHigh = setImageRowRatioTransaction(st, 0, 95);
  assert.equal(clampHigh.scrolledIntoView, false);
  assert.ok(clampHigh.selection instanceof NodeSelection);
  st = st.apply(clampHigh);
  assert.equal(st.doc.child(0).attrs.ratio, 80);

  const clampLow = setImageRowRatioTransaction(st, 0, 5);
  st = st.apply(clampLow);
  assert.equal(st.doc.child(0).attrs.ratio, 20);

  const resetTr = setImageRowRatioTransaction(st, 0, 50);
  st = st.apply(resetTr);
  assert.equal(st.doc.child(0).attrs.ratio, 50);
  assert.equal(
    serializeDocToMarkdown(st.doc),
    `![终端](assets/${d2}.png) ![宽表](assets/${d1}.png)`
  );
});

test("image_row and atom block transactions select the target block without scroll-jumping to old cursor", () => {
  const d1 = "6".repeat(64);
  const d2 = "7".repeat(64);
  const d3 = "8".repeat(64);
  const sample = [
    "# 顶部标题",
    "",
    "旧光标所在段落。",
    "",
    `![图一](assets/${d1}.png)`,
    "",
    `![图二](assets/${d2}.png)`,
    "",
    `![图三](assets/${d3}.png)`,
    "",
    "尾部段落。"
  ].join("\n");

  const { doc } = parseMarkdownToDoc(sample, notesSchema);
  // Selection starts at the very top of the document (far away from images at indices 2, 3, 4)
  let st = PmEditorState.create({ doc, schema: notesSchema });
  assert.equal(st.selection.from, 1);

  // Merge image at index 2 onto image at index 3 -> must NOT scrollIntoView, MUST NodeSelect the new image_row
  const mergeTr = mergeImageBlocksTransaction(st, 2, 3, "right");
  assert.equal(mergeTr.scrolledIntoView, false);
  assert.ok(mergeTr.selection instanceof NodeSelection);
  assert.equal(mergeTr.selection.node.type.name, "image_row");
  st = st.apply(mergeTr);

  // Extract item 0 from row at index 2 to gap 4 -> NodeSelects extracted image_block without scrollIntoView
  const extractTr = extractImageFromRowTransaction(st, 2, 0, 4);
  assert.equal(extractTr.scrolledIntoView, false);
  assert.ok(extractTr.selection instanceof NodeSelection);
  assert.equal(extractTr.selection.node.type.name, "image_block");
  assert.equal(extractTr.selection.node.attrs.alt, "图二");
  st = st.apply(extractTr);

  // Move atom image_block at index 2 past another image_block to gap 4 -> NodeSelects moved atom, never skips to textblock
  const moveTr = moveBlockTransaction(st, 2, 4);
  assert.equal(moveTr.scrolledIntoView, false);
  assert.ok(moveTr.selection instanceof NodeSelection);
  assert.equal(moveTr.selection.node.type.name, "image_block");
  st = st.apply(moveTr);

  // Keyboard move explicitly opts into scrollIntoView while still NodeSelecting the atom block
  const kbMoveTr = moveBlockTransaction(st, 3, 2, { scrollIntoView: true });
  assert.equal(kbMoveTr.scrolledIntoView, true);
  assert.ok(kbMoveTr.selection instanceof NodeSelection);
  st = st.apply(kbMoveTr);

  // Duplicate atom image_block -> NodeSelects duplicated atom without scrollIntoView
  const dupTr = duplicateBlockTransaction(st, 2);
  assert.equal(dupTr.scrolledIntoView, false);
  assert.ok(dupTr.selection instanceof NodeSelection);
  assert.equal(dupTr.selection.node.type.name, "image_block");
  st = st.apply(dupTr);

  // Delete atom image_block surrounded by images -> selects adjacent image_block instead of jumping to distant paragraph
  const delTr = deleteBlockTransaction(st, 2);
  assert.equal(delTr.scrolledIntoView, false);
  assert.ok(delTr.selection instanceof NodeSelection);
  assert.equal(delTr.selection.node.type.name, "image_block");
});

test("hasLeadingHeadingNumber detects manual numbering without flagging dates or plain headings", () => {
  assert.equal(hasLeadingHeadingNumber("1. 测试记录"), true);
  assert.equal(hasLeadingHeadingNumber("1.1 2026-12-19"), true);
  assert.equal(hasLeadingHeadingNumber("1.1.1. 故障"), true);
  assert.equal(hasLeadingHeadingNumber("1.1.1.1 四级标题"), true);
  assert.equal(hasLeadingHeadingNumber("1.2.3.4.5.6. 六级标题"), true);
  assert.equal(hasLeadingHeadingNumber("2、部署步骤"), true);
  assert.equal(hasLeadingHeadingNumber("3) 验证结果"), true);
  assert.equal(hasLeadingHeadingNumber("4）回滚方案"), true);
  assert.equal(hasLeadingHeadingNumber("12.34"), true);
  assert.equal(hasLeadingHeadingNumber("1.0 概览"), true);

  assert.equal(hasLeadingHeadingNumber("测试记录"), false);
  assert.equal(hasLeadingHeadingNumber("2026-12-19"), false);
  assert.equal(hasLeadingHeadingNumber("2026.12.19 发布记录"), false);
  assert.equal(hasLeadingHeadingNumber("1.2Gbps"), false);
  assert.equal(hasLeadingHeadingNumber("3.14159"), false);
  assert.equal(hasLeadingHeadingNumber("0.5ms 延迟"), false);
  assert.equal(hasLeadingHeadingNumber("0.9.1 发布"), false);
  assert.equal(hasLeadingHeadingNumber("10.0.0.1 节点"), false);
  assert.equal(hasLeadingHeadingNumber("192.168.1.1 节点"), false);
  assert.equal(hasLeadingHeadingNumber("1.0.0-rc1"), false);
  assert.equal(hasLeadingHeadingNumber("ScaleX40 排查"), false);
  assert.equal(hasLeadingHeadingNumber(""), false);
});

test("applyHeadingNumbersToMarkdown and removeHeadingNumbersFromMarkdown update real headings safely", () => {
  assert.equal(formatHeadingNumber(1, "1"), "1.");
  assert.equal(formatHeadingNumber(2, "1"), "1.");
  assert.equal(formatHeadingNumber(2, "1.2"), "1.2");
  assert.equal(leadingHeadingNumberLength("1.1.1.1 标题"), 8);
  assert.equal(stripLeadingHeadingNumber("1.1.1.1 标题"), "标题");
  assert.equal(stripLeadingHeadingNumber("10.0.0.1 节点"), "10.0.0.1 节点");

  // Documents starting directly at ## (no parent #) must emit trailing dots for single-segment numbers
  const h2RootRaw = "## 更新记录\n### 细节\n## 老化工具安装说明\n";
  const h2RootNumbered = applyHeadingNumbersToMarkdown(h2RootRaw);
  assert.equal(h2RootNumbered, "## 1. 更新记录\n### 1.1 细节\n## 2. 老化工具安装说明\n");
  assert.equal(hasLeadingHeadingNumber("1. 更新记录"), true);
  assert.equal(applyHeadingNumbersToMarkdown(h2RootNumbered), h2RootNumbered);
  assert.equal(removeHeadingNumbersFromMarkdown(h2RootNumbered), h2RootRaw);

  const raw = [
    "# 手册",
    "## 更新记录",
    "## 1.5 旧差异",
    "### 子项",
    "#### 四级项",
    "```md",
    "## 代码块内标题",
    "```",
    "## 附录 ##",
    "### 10.0.0.1 节点",
    "### 2026.12.19 发布记录"
  ].join("\n");

  const numbered = applyHeadingNumbersToMarkdown(raw);
  assert.equal(numbered, [
    "# 1. 手册",
    "## 1.1 更新记录",
    "## 1.2 旧差异",
    "### 1.2.1 子项",
    "#### 1.2.1.1 四级项",
    "```md",
    "## 代码块内标题",
    "```",
    "## 1.3 附录 ##",
    "### 1.3.1 10.0.0.1 节点",
    "### 1.3.2 2026.12.19 发布记录"
  ].join("\n"));

  // Idempotent on re-run
  assert.equal(applyHeadingNumbersToMarkdown(numbered), numbered);

  // Removing numbers preserves non-number prefixes and fenced code blocks
  const stripped = removeHeadingNumbersFromMarkdown(numbered);
  assert.equal(stripped, [
    "# 手册",
    "## 更新记录",
    "## 旧差异",
    "### 子项",
    "#### 四级项",
    "```md",
    "## 代码块内标题",
    "```",
    "## 附录 ##",
    "### 10.0.0.1 节点",
    "### 2026.12.19 发布记录"
  ].join("\n"));

  // Renumber after section removal
  const removedSection = numbered.replace("## 1.1 更新记录\n", "");
  const renumbered = applyHeadingNumbersToMarkdown(removedSection);
  assert.match(renumbered, /^## 1\.1 旧差异$/m);
  assert.match(renumbered, /^### 1\.1\.1 子项$/m);
  assert.match(renumbered, /^#### 1\.1\.1\.1 四级项$/m);
  assert.match(renumbered, /^## 1\.2 附录 ##$/m);

  // Preserves CRLF line endings
  const crlf = "# 标题\r\n## 小节\r\n";
  assert.equal(applyHeadingNumbersToMarkdown(crlf), "# 1. 标题\r\n## 1.1 小节\r\n");
  assert.equal(removeHeadingNumbersFromMarkdown("# 1. 标题\r\n## 1.1 小节\r\n"), crlf);

  // preserveExisting keeps manual prefixes verbatim while advancing counters for subsequent headings
  const mixed = [
    "## 1、自定义",
    "### 子项",
    "## 更新记录",
    "## 2. 已有",
    "```md",
    "## 代码块内标题",
    "```",
    "### 2026.12.19 发布记录",
    "### 10.0.0.1 节点"
  ].join("\n");
  assert.equal(applyHeadingNumbersToMarkdown(mixed, { preserveExisting: true }), [
    "## 1、自定义",
    "### 1.1 子项",
    "## 2. 更新记录",
    "## 2. 已有",
    "```md",
    "## 代码块内标题",
    "```",
    "### 3.1 2026.12.19 发布记录",
    "### 3.2 10.0.0.1 节点"
  ].join("\n"));
});

test("computeTreeStructureKey ignores active_note_key so note clicks avoid sidebar DOM rebuilds", () => {
  const base = {
    active_note_key: "lib1:n1",
    floating: false,
    libraries: [
      {
        id: "lib1",
        name: "工作",
        folders: [{ id: "f1", parent_id: null, name: "记录", depth: 1 }],
        notes: [
          { id: "n1", folder_id: null, title: "第一篇", read_only: false, updated_at: 100 },
          { id: "n2", folder_id: "f1", title: "第二篇", read_only: true, updated_at: 200 }
        ]
      }
    ]
  };
  const switched = {
    ...base,
    active_note_key: "lib1:n2",
    floating: true
  };
  assert.equal(computeTreeStructureKey(base, new Set()), computeTreeStructureKey(switched, new Set()));

  const renamed = {
    ...base,
    libraries: [
      {
        ...base.libraries[0],
        notes: [
          { id: "n1", folder_id: null, title: "第一篇（已改名）", read_only: false, updated_at: 101 },
          base.libraries[0].notes[1]
        ]
      }
    ]
  };
  assert.notEqual(computeTreeStructureKey(base, new Set()), computeTreeStructureKey(renamed, new Set()));
  assert.notEqual(computeTreeStructureKey(base, new Set()), computeTreeStructureKey(base, new Set(["f:lib1:f1"])));
});

test("createSidebar preserves DOM nodes on note switch and computes navigation direction", () => {
  const prevDoc = globalThis.document;
  function makeStubEl(tag = "div") {
    const attrs = new Map();
    const listeners = new Map();
    const el = {
      tagName: tag.toUpperCase(),
      className: "",
      children: [],
      style: {},
      hidden: false,
      scrollTop: 0,
      textContent: "",
      innerHTMLValue: "",
      get innerHTML() { return this.innerHTMLValue; },
      set innerHTML(v) {
        this.innerHTMLValue = String(v || "");
        if (this.innerHTMLValue === "") this.children = [];
      },
      get childElementCount() { return this.children.length; },
      appendChild(child) { this.children.push(child); return child; },
      setAttribute(k, v) { attrs.set(k, String(v)); },
      getAttribute(k) { return attrs.has(k) ? attrs.get(k) : null; },
      addEventListener(type, fn) {
        const list = listeners.get(type) || [];
        list.push(fn);
        listeners.set(type, list);
      },
      querySelectorAll() { return []; },
      querySelector(sel) {
        if (sel === ".zw-tree-label") {
          return this.children.find((c) => c.className === "zw-tree-label") || null;
        }
        return null;
      },
      classList: { add() {}, remove() {} },
      focus() {},
      select() {}
    };
    return el;
  }

  globalThis.document = { createElement: (tag) => makeStubEl(tag) };
  try {
    const tree = makeStubEl("div");
    const sb = createSidebar({
      searchToggleBtn: makeStubEl("button"),
      addLibBtn: makeStubEl("button"),
      searchWrap: makeStubEl("div"),
      searchInput: makeStubEl("input"),
      searchResults: makeStubEl("div"),
      tree
    });

    const ws1 = {
      active_note_key: "lib1:n1",
      libraries: [
        {
          id: "lib1",
          name: "笔记本",
          folders: [],
          notes: [
            { id: "n1", folder_id: null, title: "笔记一", read_only: false },
            { id: "n2", folder_id: null, title: "笔记二", read_only: false },
            { id: "n3", folder_id: null, title: "笔记三", read_only: false }
          ]
        }
      ]
    };

    sb.setWorkspace(ws1);
    const noteRowsBefore = tree.children[0].children[1].children;
    assert.equal(noteRowsBefore.length, 3);
    assert.equal(noteRowsBefore[0].getAttribute("data-active"), "true");
    assert.equal(noteRowsBefore[1].getAttribute("data-active"), "false");

    // Optimistic in-place active switch keeps exact same DOM nodes
    sb.setActiveNoteKey("lib1:n2");
    assert.equal(noteRowsBefore[0].getAttribute("data-active"), "false");
    assert.equal(noteRowsBefore[1].getAttribute("data-active"), "true");

    // Host workspace_state with only active_note_key changed does NOT rebuild tree DOM
    sb.setWorkspace({ ...ws1, active_note_key: "lib1:n3" });
    const noteRowsAfter = tree.children[0].children[1].children;
    assert.strictEqual(noteRowsAfter[0], noteRowsBefore[0]);
    assert.strictEqual(noteRowsAfter[2], noteRowsBefore[2]);
    assert.equal(noteRowsAfter[1].getAttribute("data-active"), "false");
    assert.equal(noteRowsAfter[2].getAttribute("data-active"), "true");

    // Direction reflects note order (+1 downward, -1 upward)
    assert.equal(sb.getNoteDirection("lib1:n1", "lib1:n3"), 1);
    assert.equal(sb.getNoteDirection("lib1:n3", "lib1:n1"), -1);
    assert.equal(sb.hasNoteKey("lib1:n2"), true);
    assert.equal(sb.hasNoteKey("lib1:missing"), false);

    // syncNoteMeta updates title in-place without rebuilding DOM
    assert.equal(sb.syncNoteMeta("lib1:n2", { title: "新标题", read_only: false }), true);
    assert.strictEqual(tree.children[0].children[1].children[1], noteRowsBefore[1]);
    assert.equal(noteRowsBefore[1].querySelector(".zw-tree-label").textContent, "新标题");
  } finally {
    globalThis.document = prevDoc;
  }
});

test("findVisibleBlockRange binary-searches visible blocks and caps cloned count", () => {
  const blocks = Array.from({ length: 100 }, (_, i) => ({
    getBoundingClientRect: () => ({ top: i * 50, bottom: (i + 1) * 50, height: 50, left: 0, width: 600 })
  }));
  const mid = findVisibleBlockRange(blocks, 1000, 1220);
  assert.deepEqual(mid, { first: 20, last: 24 });

  const capped = findVisibleBlockRange(blocks, 0, 5000, 12);
  assert.deepEqual(capped, { first: 0, last: 11 });

  assert.equal(findVisibleBlockRange(blocks, 6000, 6500), null);
  assert.equal(findVisibleBlockRange([], 0, 500), null);
});

test("note transition controller crossfades, interrupts cleanly, preserves SVG IDs, and honors reduced motion", () => {
  function makeEl(tag, opts = {}) {
    const attrs = new Map(Object.entries(opts.attrs || {}));
    const classes = new Set(opts.classes || []);
    const animations = [];
    const el = {
      nodeType: 1,
      tagName: tag.toUpperCase(),
      namespaceURI: opts.namespaceURI || "http://www.w3.org/1999/xhtml",
      children: [],
      parent: null,
      hidden: !!opts.hidden,
      value: opts.value || "",
      checked: !!opts.checked,
      readOnly: false,
      disabled: false,
      tabIndex: 0,
      style: { ...(opts.style || {}) },
      animations,
      get childElementCount() { return this.children.length; },
      get className() { return Array.from(classes).join(" "); },
      set className(v) {
        classes.clear();
        String(v || "").split(/\s+/).filter(Boolean).forEach((c) => classes.add(c));
      },
      classList: {
        add: (...names) => names.forEach((n) => classes.add(n)),
        remove: (...names) => names.forEach((n) => classes.delete(n)),
        contains: (n) => classes.has(n)
      },
      hasAttribute: (k) => attrs.has(k),
      getAttribute: (k) => (attrs.has(k) ? attrs.get(k) : null),
      setAttribute: (k, v) => attrs.set(k, String(v)),
      removeAttribute: (k) => attrs.delete(k),
      appendChild(child) {
        if (child.parent) child.remove();
        child.parent = this;
        this.children.push(child);
        return child;
      },
      remove() {
        if (!this.parent) return;
        const idx = this.parent.children.indexOf(this);
        if (idx >= 0) this.parent.children.splice(idx, 1);
        this.parent = null;
      },
      querySelectorAll(sel) {
        const out = [];
        const walk = (node) => {
          for (const ch of node.children) {
            if (
              sel === "*" ||
              (sel === "textarea" && ch.tagName === "TEXTAREA") ||
              (sel === 'input[type="checkbox"]' && ch.tagName === "INPUT" && ch.getAttribute("type") === "checkbox")
            ) {
              out.push(ch);
            }
            walk(ch);
          }
        };
        walk(this);
        return out;
      },
      querySelector(sel) {
        if (sel === ".ProseMirror") {
          const all = this.querySelectorAll("*");
          return all.find((n) => n.classList.contains("ProseMirror")) || null;
        }
        return null;
      },
      cloneNode(deep) {
        const copy = makeEl(tag, {
          namespaceURI: this.namespaceURI,
          attrs: Object.fromEntries(attrs.entries()),
          classes: Array.from(classes),
          hidden: this.hidden,
          style: { ...this.style },
          rect: opts.rect
        });
        if (deep) {
          for (const ch of this.children) copy.appendChild(ch.cloneNode(true));
        }
        return copy;
      },
      getBoundingClientRect() {
        return opts.rect || { left: 0, top: 0, width: 700, height: 600, right: 700, bottom: 600 };
      },
      animate(keyframes, timing) {
        const anim = {
          keyframes,
          timing,
          cancelled: false,
          finished: false,
          onfinish: null,
          oncancel: null,
          cancel() {
            if (this.cancelled || this.finished) return;
            this.cancelled = true;
            if (typeof this.oncancel === "function") this.oncancel();
          },
          finish() {
            if (this.cancelled || this.finished) return;
            this.finished = true;
            if (typeof this.onfinish === "function") this.onfinish();
          }
        };
        animations.push(anim);
        return anim;
      }
    };
    return el;
  }

  // Verify sanitizeGhostSubtree strips HTML ids, preserves SVG marker ids, syncs textarea & checkbox
  const srcWrap = makeEl("div", { attrs: { id: "zw-doc-header", contenteditable: "true" }, classes: ["ProseMirror-selectednode"] });
  const srcTa = makeEl("textarea", { attrs: { id: "zw-doc-title" }, value: "测试标题", style: { height: "42px" } });
  const srcChk = makeEl("input", { attrs: { type: "checkbox", id: "chk-1" }, checked: true });
  const srcSvgMarker = makeEl("marker", { namespaceURI: "http://www.w3.org/2000/svg", attrs: { id: "zw-arrow-1" } });
  srcWrap.appendChild(srcTa);
  srcWrap.appendChild(srcChk);
  srcWrap.appendChild(srcSvgMarker);

  const dstWrap = sanitizeGhostSubtree(srcWrap.cloneNode(true), srcWrap);
  assert.equal(dstWrap.hasAttribute("id"), false);
  assert.equal(dstWrap.hasAttribute("contenteditable"), false);
  assert.equal(dstWrap.classList.contains("ProseMirror-selectednode"), false);
  assert.equal(dstWrap.children[0].hasAttribute("id"), false);
  assert.equal(dstWrap.children[0].value, "测试标题");
  assert.equal(dstWrap.children[0].readOnly, true);
  assert.equal(dstWrap.children[0].style.height, "42px");
  assert.equal(dstWrap.children[1].checked, true);
  assert.equal(dstWrap.children[1].disabled, true);
  assert.equal(dstWrap.children[2].getAttribute("id"), "zw-arrow-1");

  // Full crossfade lifecycle & rapid re-trigger interruption
  const editorPane = makeEl("div", { rect: { left: 0, top: 0, width: 800, height: 600, right: 800, bottom: 600 } });
  const scroll = makeEl("div", { rect: { left: 0, top: 0, width: 800, height: 600, right: 800, bottom: 600 } });
  const docStage = makeEl("div");
  const docHeader = makeEl("div", { attrs: { id: "zw-doc-header" }, rect: { left: 40, top: 20, width: 720, height: 80, right: 760, bottom: 100 } });
  const richRoot = makeEl("div", { attrs: { id: "zw-rich-root" } });
  const pm = makeEl("div", { classes: ["ProseMirror"], rect: { left: 40, top: 120, width: 720, height: 400, right: 760, bottom: 520 } });
  pm.appendChild(makeEl("p", { classes: ["zw-p"], rect: { left: 40, top: 120, width: 720, height: 30, right: 760, bottom: 150 } }));
  richRoot.appendChild(pm);
  docStage.appendChild(docHeader);
  docStage.appendChild(richRoot);
  scroll.appendChild(docStage);
  editorPane.appendChild(scroll);

  const breadcrumb = makeEl("nav");
  breadcrumb.appendChild(makeEl("span"));

  let reducedMotion = false;
  let currentOpacity = "1";
  const fakeWin = {
    matchMedia: () => ({ matches: reducedMotion }),
    getComputedStyle: () => ({ opacity: currentOpacity })
  };
  const fakeDoc = { createElement: (t) => makeEl(t) };

  const ctrl = createNoteTransition(
    { editorPane, scroll, docStage, docHeader, richRoot, breadcrumb },
    { window: fakeWin, document: fakeDoc }
  );

  // Switch 1 (moving down: direction = +1)
  const snap1 = ctrl.captureSnapshot({ mode: "rich", hasNote: true });
  assert.ok(snap1 && snap1.ghost);
  assert.equal(ctrl.commit(snap1, { mode: "rich", hasNote: true, direction: 1, animateBreadcrumb: true }), true);
  assert.equal(editorPane.children.filter((c) => c.classList.contains("zw-switch-ghost")).length, 1);
  assert.equal(docStage.animations.length, 1);
  assert.equal(docStage.animations[0].keyframes[0].transform, "translate3d(0, 7px, 0)");

  // Rapid Switch 2 mid-flight (moving up: direction = -1, current opacity 0.5)
  currentOpacity = "0.5";
  const snap2 = ctrl.captureSnapshot({ mode: "rich", hasNote: true });
  assert.equal(snap2.startOpacity, 0.5);
  assert.equal(docStage.animations[0].cancelled, true);
  assert.equal(editorPane.children.filter((c) => c.classList.contains("zw-switch-ghost")).length, 0);

  assert.equal(ctrl.commit(snap2, { mode: "rich", hasNote: true, direction: -1, animateBreadcrumb: true }), true);
  const ghostsAfterSecond = editorPane.children.filter((c) => c.classList.contains("zw-switch-ghost"));
  assert.equal(ghostsAfterSecond.length, 1);
  assert.equal(ghostsAfterSecond[0].animations[0].keyframes[0].opacity, 0.5);
  assert.equal(docStage.animations[1].keyframes[0].transform, "translate3d(0, -7px, 0)");

  // Finish animations -> ghost removed and will-change cleared
  ghostsAfterSecond[0].animations[0].finish();
  docStage.animations[1].finish();
  breadcrumb.animations[1].finish();
  assert.equal(editorPane.children.filter((c) => c.classList.contains("zw-switch-ghost")).length, 0);
  assert.equal(docStage.style.willChange, "");
  assert.equal(ctrl.isActive(), false);

  // Reduced motion skips ghost & animations entirely
  reducedMotion = true;
  const snap3 = ctrl.captureSnapshot({ mode: "rich", hasNote: true });
  assert.equal(snap3, null);
  assert.equal(ctrl.commit(snap3, { mode: "rich", hasNote: true, direction: 1 }), false);
  assert.equal(editorPane.children.filter((c) => c.classList.contains("zw-switch-ghost")).length, 0);
});

test("single-newline, stacked, nested, and mixed HTML images parse as resizable image_block/image_row instead of degrading", () => {
  const d1 = "a".repeat(64);
  const d2 = "b".repeat(64);
  const d3 = "c".repeat(64);

  // Text + single newline + image + single newline + text
  const p1 = parseMarkdownToDoc(`前文说明\n![图1](assets/${d1}.png)\n后文说明`, notesSchema);
  assert.equal(p1.doc.childCount, 3);
  assert.equal(p1.doc.child(0).type.name, "paragraph");
  assert.equal(p1.doc.child(0).textContent, "前文说明");
  assert.equal(p1.doc.child(1).type.name, "image_block");
  assert.equal(p1.doc.child(1).attrs.src, `assets/${d1}.png`);
  assert.equal(p1.doc.child(2).type.name, "paragraph");
  assert.equal(p1.doc.child(2).textContent, "后文说明");

  // 3+ images separated by single newlines become 3 independent image_block nodes
  const p2 = parseMarkdownToDoc(`![1](assets/${d1}.png)\n![2](assets/${d2}.png)\n![3](assets/${d3}.png)`, notesSchema);
  assert.equal(p2.doc.childCount, 3);
  assert.equal(p2.doc.child(0).type.name, "image_block");
  assert.equal(p2.doc.child(1).type.name, "image_block");
  assert.equal(p2.doc.child(2).type.name, "image_block");

  // List item with single-newline image promotes image to image_block inside list_item
  const p3 = parseMarkdownToDoc(`- 步骤一\n  ![图](assets/${d1}.png)`, notesSchema);
  assert.equal(p3.doc.childCount, 1);
  assert.equal(p3.doc.child(0).type.name, "bullet_list");
  const li = p3.doc.child(0).child(0);
  assert.equal(li.childCount, 2);
  assert.equal(li.child(0).type.name, "paragraph");
  assert.equal(li.child(1).type.name, "image_block");

  // Callout with single-newline image promotes image to image_block inside callout
  const p4 = parseMarkdownToDoc(`> [!NOTE]\n> ![图](assets/${d1}.png)`, notesSchema);
  assert.equal(p4.doc.childCount, 1);
  assert.equal(p4.doc.child(0).type.name, "callout");
  assert.equal(p4.doc.child(0).child(0).type.name, "image_block");

  // Multi-line HTML block starting with resized <img> followed by text or another image
  const p5 = parseMarkdownToDoc(
    `<img src="assets/${d1}.png" alt="宽图" width="420">\n下一行文字\n![图2](assets/${d2}.png)`,
    notesSchema
  );
  assert.equal(p5.doc.childCount, 3);
  assert.equal(p5.doc.child(0).type.name, "image_block");
  assert.equal(p5.doc.child(0).attrs.width, 420);
  assert.equal(p5.doc.child(1).type.name, "paragraph");
  assert.equal(p5.doc.child(1).textContent, "下一行文字");
  assert.equal(p5.doc.child(2).type.name, "image_block");
  assert.equal(p5.doc.child(2).attrs.src, `assets/${d2}.png`);

  // Two vertical resized <img> lines keep separate image_block widths rather than merging into a row
  const p6 = parseMarkdownToDoc(
    `<img src="assets/${d1}.png" alt="A" width="320">\n<img src="assets/${d2}.png" alt="B" width="480">`,
    notesSchema
  );
  assert.equal(p6.doc.childCount, 2);
  assert.equal(p6.doc.child(0).type.name, "image_block");
  assert.equal(p6.doc.child(0).attrs.width, 320);
  assert.equal(p6.doc.child(1).type.name, "image_block");
  assert.equal(p6.doc.child(1).attrs.width, 480);

  // Normal multi-line paragraph without images keeps softbreak as hard_break
  const p7 = parseMarkdownToDoc("第一行\n第二行", notesSchema);
  assert.equal(p7.doc.childCount, 1);
  assert.equal(p7.doc.child(0).type.name, "paragraph");
  assert.equal(serializeDocToMarkdown(p7.doc), "第一行\n第二行");
});

test("inline_image resize, nested image_row edits, and image deletion all undo/redo cleanly via prosemirror-history", () => {
  const d1 = "d".repeat(64);
  const d2 = "e".repeat(64);
  const md = [
    `说明文字 ![行内图](assets/${d1}.png) 尾部`,
    "",
    `![独立图](assets/${d1}.png)`,
    "",
    `> ![左图](assets/${d1}.png) ![右图](assets/${d2}.png)`
  ].join("\n");

  const { doc } = parseMarkdownToDoc(md, notesSchema);
  let st = PmEditorState.create({ doc, schema: notesSchema, plugins: [history({ depth: 100, newGroupDelay: 0 })] });

  // Locate positions of inline_image, image_block, and nested image_row
  let inlinePos = -1;
  let blockPos = -1;
  let nestedRowPos = -1;
  st.doc.descendants((node, pos) => {
    if (node.type.name === "inline_image" && inlinePos < 0) inlinePos = pos;
    if (node.type.name === "image_block" && blockPos < 0) blockPos = pos;
    if (node.type.name === "image_row" && nestedRowPos < 0) nestedRowPos = pos;
    return true;
  });
  assert.ok(inlinePos >= 0, "expected inline_image");
  assert.ok(blockPos >= 0, "expected image_block");
  assert.ok(nestedRowPos > 0, "expected nested image_row inside blockquote");

  // 1. Resize inline_image and verify Markdown round-trip + undo
  const resizeTr = setInlineImageWidthAtPosTransaction(st, inlinePos, 280);
  assert.ok(resizeTr);
  st = st.apply(resizeTr);
  assert.equal(st.doc.nodeAt(inlinePos).attrs.width, 280);
  assert.ok(serializeDocToMarkdown(st.doc).includes(`<img src="assets/${d1}.png" alt="行内图" width="280">`));
  assert.equal(pmUndo(st, (tr) => { st = st.apply(tr); }), true);
  assert.equal(st.doc.nodeAt(inlinePos).attrs.width, null);

  // 2. Edit nested image_row ratio, swap, remove, and undo each step
  const ratioTr = setImageRowRatioAtPosTransaction(st, nestedRowPos, 70);
  assert.ok(ratioTr);
  st = st.apply(ratioTr);
  assert.equal(st.doc.nodeAt(nestedRowPos).attrs.ratio, 70);

  const swapTr = swapImageRowAtPosTransaction(st, nestedRowPos);
  assert.ok(swapTr);
  st = st.apply(swapTr);
  assert.equal(st.doc.nodeAt(nestedRowPos).attrs.ratio, 30);
  assert.equal(st.doc.nodeAt(nestedRowPos).attrs.items[0].alt, "右图");

  const removeTr = removeImageFromRowAtPosTransaction(st, nestedRowPos, 0);
  assert.ok(removeTr);
  st = st.apply(removeTr);
  assert.equal(st.doc.nodeAt(nestedRowPos).type.name, "image_block");
  assert.equal(pmUndo(st, (tr) => { st = st.apply(tr); }), true);
  assert.equal(st.doc.nodeAt(nestedRowPos).type.name, "image_row");

  const splitTr = splitImageRowAtPosTransaction(st, nestedRowPos);
  assert.ok(splitTr);
  st = st.apply(splitTr);
  assert.equal(st.doc.nodeAt(nestedRowPos).type.name, "image_block");
  assert.equal(pmUndo(st, (tr) => { st = st.apply(tr); }), true);
  assert.equal(st.doc.nodeAt(nestedRowPos).type.name, "image_row");

  // 3. Delete standalone image_block via NodeSelection + Backspace/deleteSelection and restore via undo
  st = st.apply(st.tr.setSelection(NodeSelection.create(st.doc, blockPos)));
  assert.equal(deleteSelection(st, (tr) => { st = st.apply(tr); }), true);
  assert.ok(!serializeDocToMarkdown(st.doc).includes(`![独立图](assets/${d1}.png)`));
  assert.equal(pmUndo(st, (tr) => { st = st.apply(tr); }), true);
  assert.ok(serializeDocToMarkdown(st.doc).includes(`![独立图](assets/${d1}.png)`));
  assert.equal(pmRedo(st, (tr) => { st = st.apply(tr); }), true);
  assert.ok(!serializeDocToMarkdown(st.doc).includes(`![独立图](assets/${d1}.png)`));
  assert.equal(pmUndo(st, (tr) => { st = st.apply(tr); }), true);

  // 4. Delete inline_image via NodeSelection + deleteSelection and restore via undo
  st = st.apply(st.tr.setSelection(NodeSelection.create(st.doc, inlinePos)));
  assert.equal(deleteSelection(st, (tr) => { st = st.apply(tr); }), true);
  assert.ok(!serializeDocToMarkdown(st.doc).includes(`![行内图](assets/${d1}.png)`));
  assert.equal(pmUndo(st, (tr) => { st = st.apply(tr); }), true);
  assert.ok(serializeDocToMarkdown(st.doc).includes(`![行内图](assets/${d1}.png)`));
});

test("external Markdown relative image helpers allow safe relative paths and reject traversal", () => {
  assert.equal(isSafeRelativeImagePath("images/arch.png"), true);
  assert.equal(isSafeRelativeImagePath("./docs/flow.svg?v=1"), true);
  assert.equal(isSafeRelativeImagePath("../secret.png"), false);
  assert.equal(isSafeRelativeImagePath("/etc/passwd"), false);
  assert.equal(isSafeRelativeImagePath("https://example.com/a.png"), false);
  assert.equal(isSafeRelativeImagePath("images\\win.png"), false);
  assert.equal(resolveImageUrl("./images/a.png", "ext-7"), "zw-note-asset://ext-7/images/a.png");
  assert.equal(resolveImageUrl("./images/cpu_100%.png?v=1", "ext-7"), "zw-note-asset://ext-7/images/cpu_100%25.png");
  assert.equal(resolveImageUrl("../a.png", "ext-7"), "../a.png");
  assert.equal(unresolveImageUrl("zw-note-asset://ext-7/images/a.png", "./images/a.png"), "./images/a.png");
});

test("Safari 16.0-16.3 compatibility, round-trip fidelity, CSS injection, and MathML depth safety", () => {
  // CRLF/LF detection without regex lookbehind.
  const mixed = parseMarkdownToDoc("a\r\nb\r\nc\r\nd\n", notesSchema);
  assert.equal(mixed.lineEnding, "\r\n");

  // Bold containing inline math preserves formatting across two round-trips.
  const boldMath = "**bold $x+1$ text**\n";
  const bm1 = parseMarkdownToDoc(boldMath, notesSchema);
  const bmSer1 = serializeDocToMarkdown(bm1.doc, bm1);
  assert.equal(bmSer1, boldMath);
  const bm2 = parseMarkdownToDoc(bmSer1, notesSchema);
  assert.equal(serializeDocToMarkdown(bm2.doc, bm2), boldMath);

  // Linked image retains hyperlink (angle-bracketed URL with spaces/parens round-trips).
  const linkedImg = "[![badge](assets/" + "a".repeat(64) + ".png)](<https://example.com/a b(c)>)\n";
  const li = parseMarkdownToDoc(linkedImg, notesSchema);
  assert.equal(li.doc.child(0).child(0).type.name, "inline_image");
  assert.ok(li.doc.child(0).child(0).marks.some((m) => m.type.name === "link"), "expected link mark on inline_image");
  const liSer = serializeDocToMarkdown(li.doc, li);
  assert.ok(liSer.includes("<https://example.com/a%20b(c)>"), `expected angle brackets in: ${liSer}`);

  // Nested backticks in code_block choose longer fence.
  const nestedFence = "````md\n```\n~~~~\n````\n";
  const nf = parseMarkdownToDoc(nestedFence, notesSchema);
  assert.equal(nf.doc.childCount, 1);
  assert.equal(nf.doc.child(0).type.name, "code_block");
  const nfSer = serializeDocToMarkdown(nf.doc, nf);
  const nf2 = parseMarkdownToDoc(nfSer, notesSchema);
  assert.equal(nf2.doc.childCount, 1);
  assert.equal(nf2.doc.child(0).type.name, "code_block");

  // Trailing text after </details> is preserved.
  const detailsDoc = parseMarkdownToDoc("<details>\n<summary>S</summary>\n\nBody\n\n</details>\nAfter\n", notesSchema);
  const detailsSer = serializeDocToMarkdown(detailsDoc.doc, detailsDoc);
  assert.ok(detailsSer.includes("After"), `lost trailing text in: ${detailsSer}`);

  // Callout [!IMPORTANT] retains variant.
  const imp = parseMarkdownToDoc("> [!IMPORTANT]\n> Keep this\n", notesSchema);
  assert.equal(imp.doc.child(0).type.name, "callout");
  assert.equal(imp.doc.child(0).attrs.variant, "important");

  // hard_break before block starter serializes as two trailing spaces + newline.
  const hbDoc = notesSchema.nodes.doc.create(null, [
    notesSchema.nodes.paragraph.create(null, [
      notesSchema.text("line1"),
      notesSchema.nodes.hard_break.create(),
      notesSchema.text("# line2")
    ])
  ]);
  assert.ok(serializeDocToMarkdown(hbDoc).includes("line1  \n# line2"));

  // Deeply nested TeX does not stack-overflow, and prototype keys do not leak.
  const deepTex = "\\mathbf{".repeat(2000) + "x" + "}".repeat(2000);
  const deepOut = texToMathML(deepTex, true);
  assert.ok(deepOut.startsWith("<math"));
  const protoOut = texToMathML("\\left\\constructor x \\right)", false);
  assert.ok(!protoOut.includes("[native code]"), `prototype leaked: ${protoOut}`);

  // Table cell align attribute rejects CSS injection payloads.
  const alignSpec = notesSchema.nodes.table_cell.spec.attrs.align;
  assert.equal(alignSpec.default, "left");
  const evilDom = notesSchema.nodes.table_cell.spec.toDOM(notesSchema.nodes.table_cell.create({ align: "center; position:fixed" }));
  assert.equal(evilDom[1].style, undefined);
  const validDom = notesSchema.nodes.table_cell.spec.toDOM(notesSchema.nodes.table_cell.create({ align: "right" }));
  assert.equal(validDom[1].style, "text-align:right;");
});

test("editor.css defaults both table headers and cells to left alignment", () => {
  const css = readFileSync(resolve(here, "../../web_assets/editor.css"), "utf8");
  const match = css.match(/\.zw-table th,\s*\.zw-table td\s*\{([^}]*)\}/);
  assert.ok(match, "expected .zw-table th, .zw-table td rule in editor.css");
  assert.match(match[1], /text-align\s*:\s*left\s*;/);
  assert.doesNotMatch(match[1], /text-align\s*:\s*left\s*!important/);
});

test("setTableColumnAlign updates entire column from a body cell and round-trips to markdown", () => {
  const md = [
    "| 时间 | 更新人 | 版本号 |",
    "| :--- | :--- | :--- |",
    "| 2026-12-31 | 晏涛 | V1 |",
    "| 2027-01-01 | 张三 | V2 |"
  ].join("\n");
  const parsed = parseMarkdownToDoc(md, notesSchema);
  let state = PmEditorState.create({ doc: parsed.doc, schema: notesSchema });

  // Place cursor inside the second column of the first body row (row 1, col 1).
  let targetPos = -1;
  state.doc.descendants((node, pos) => {
    if (node.type.name === "table") {
      let off = pos + 1 + node.child(0).nodeSize + 1;
      off += node.child(1).child(0).nodeSize;
      targetPos = off + 1;
      return false;
    }
    return true;
  });
  assert.ok(targetPos > 0);
  state = state.apply(state.tr.setSelection(TextSelection.near(state.doc.resolve(targetPos), 1)));

  assert.equal(setTableColumnAlign("center")(state, (tr) => { state = state.apply(tr); }), true);
  let table = state.doc.child(0);
  assert.equal(table.child(0).child(1).attrs.align, "center");
  assert.equal(table.child(1).child(1).attrs.align, "center");
  assert.equal(table.child(2).child(1).attrs.align, "center");
  assert.equal(table.child(0).child(0).attrs.align, "left");
  assert.match(serializeDocToMarkdown(state.doc), /\|\s*:---\s*\|\s*:---:\s*\|\s*:---\s*\|/);

  // Switching back to left updates all rows and emits :---.
  assert.equal(setTableColumnAlign("left")(state, (tr) => { state = state.apply(tr); }), true);
  table = state.doc.child(0);
  assert.equal(table.child(0).child(1).attrs.align, "left");
  assert.equal(table.child(1).child(1).attrs.align, "left");
  assert.equal(table.child(2).child(1).attrs.align, "left");
  assert.match(serializeDocToMarkdown(state.doc), /\|\s*:---\s*\|\s*:---\s*\|\s*:---\s*\|/);
});

test("addTableRowPreservingAlign preserves mixed column alignments on inserted rows", () => {
  const md = [
    "| 名称 | 状态 | 耗时 |",
    "| :--- | :---: | ---: |",
    "| job-a | OK | 12ms |"
  ].join("\n");
  const parsed = parseMarkdownToDoc(md, notesSchema);
  let state = PmEditorState.create({ doc: parsed.doc, schema: notesSchema });

  let cellPos = -1;
  state.doc.descendants((node, pos) => {
    if (node.type.name === "table_cell" && cellPos < 0) {
      cellPos = pos + 1;
      return false;
    }
    return true;
  });
  assert.ok(cellPos > 0);
  state = state.apply(state.tr.setSelection(TextSelection.near(state.doc.resolve(cellPos), 1)));

  assert.equal(addTableRowPreservingAlign(addRowAfter)(state, (tr) => { state = state.apply(tr); }), true);
  const table = state.doc.child(0);
  assert.equal(table.childCount, 3);
  const newRow = table.child(2);
  assert.equal(newRow.child(0).attrs.align, "left");
  assert.equal(newRow.child(1).attrs.align, "center");
  assert.equal(newRow.child(2).attrs.align, "right");
});

test("createTableAlignNormalizePlugin syncs mismatched cell alignments to header row", () => {
  const headerRow = notesSchema.nodes.table_row.create(null, [
    notesSchema.nodes.table_header.create({ align: "left" }, [notesSchema.text("A")]),
    notesSchema.nodes.table_header.create({ align: "center" }, [notesSchema.text("B")]),
    notesSchema.nodes.table_header.create({ align: "right" }, [notesSchema.text("C")])
  ]);
  const badBodyRow = notesSchema.nodes.table_row.create(null, [
    notesSchema.nodes.table_cell.create({ align: "center" }, [notesSchema.text("1")]),
    notesSchema.nodes.table_cell.create({ align: "left" }, [notesSchema.text("2")]),
    notesSchema.nodes.table_cell.create({ align: "left" }, [notesSchema.text("3")])
  ]);
  const goodTable = notesSchema.nodes.table.create(null, [
    headerRow,
    notesSchema.nodes.table_row.create(null, [
      notesSchema.nodes.table_cell.create({ align: "left" }, [notesSchema.text("x")]),
      notesSchema.nodes.table_cell.create({ align: "center" }, [notesSchema.text("y")]),
      notesSchema.nodes.table_cell.create({ align: "right" }, [notesSchema.text("z")])
    ])
  ]);
  const baseDoc = notesSchema.nodes.doc.create(null, [notesSchema.nodes.paragraph.create(null, [notesSchema.text("intro")])]);
  let state = PmEditorState.create({ doc: baseDoc, schema: notesSchema, plugins: [createTableAlignNormalizePlugin()] });

  // Outside a table, active column alignment is null.
  assert.equal(getActiveTableColumnAlign(state), null);

  // Insert mismatched table (simulating external HTML paste).
  const badTable = notesSchema.nodes.table.create(null, [headerRow, badBodyRow]);
  state = state.apply(state.tr.insert(state.doc.content.size, badTable));
  const normalized = state.doc.lastChild;
  assert.equal(normalized.child(1).child(0).attrs.align, "left");
  assert.equal(normalized.child(1).child(1).attrs.align, "center");
  assert.equal(normalized.child(1).child(2).attrs.align, "right");

  // Already consistent table causes no extra change.
  state = state.apply(state.tr.insert(state.doc.content.size, goodTable));
  assert.equal(state.doc.lastChild.child(1).child(1).attrs.align, "center");
});

test("getActiveTableColumnAlign reports active column alignment and null outside table", () => {
  const md = [
    "| 左 | 中 | 右 |",
    "| :--- | :---: | ---: |",
    "| 1 | 2 | 3 |"
  ].join("\n");
  const parsed = parseMarkdownToDoc(md, notesSchema);
  let state = PmEditorState.create({ doc: parsed.doc, schema: notesSchema });

  const table = state.doc.child(0);
  const row1Start = 1 + table.child(0).nodeSize + 1;
  const colPos = (col) => {
    let off = row1Start;
    for (let c = 0; c < col; c++) off += table.child(1).child(c).nodeSize;
    return off + 1;
  };

  for (const [col, expected] of [[0, "left"], [1, "center"], [2, "right"]]) {
    state = state.apply(state.tr.setSelection(TextSelection.near(state.doc.resolve(colPos(col)), 1)));
    assert.equal(getActiveTableColumnAlign(state), expected);
  }
});

test("table <br> round-trips as hard_break and non-table paragraphs stay intact", () => {
  const md = [
    "| 参数 | 必填 / 互斥 | 说明与校验规则 |",
    "| :--- | :--- | :--- |",
    "| `--endpoint <HOST:PORT>` | 必填，可重复 | 支持 IPv4、IPv6。<br>- 传 1 个：切换为 `mode: single`。<br/>- 传 2 个及以上：切换为 `mode: sentinel`。 |",
    "",
    "普通段落\n第二行"
  ].join("\n");
  const parsed = parseMarkdownToDoc(md, notesSchema);
  const table = parsed.doc.child(0);
  assert.equal(table.type.name, "table");
  const descCell = table.child(1).child(2);
  let hardBreaks = 0;
  descCell.forEach((child) => {
    if (child.type.name === "hard_break") hardBreaks += 1;
  });
  assert.equal(hardBreaks, 2, "expected <br> and <br/> to parse into hard_break nodes");
  const out = serializeDocToMarkdown(parsed.doc);
  assert.ok(out.includes("<br>- 传 1 个："), `expected <br> serialized in table cell: ${out}`);
  assert.ok(out.includes("<br>- 传 2 个及以上："), `expected second <br> serialized in table cell: ${out}`);
  assert.ok(out.includes("普通段落\n第二行"), "non-table paragraph must not turn newline into <br>");
});

test("computeDefaultTableColumnLayout balances short flag/rule columns against long description columns", () => {
  const md = [
    "| 参数 | 必填 / 互斥 | 说明与校验规则 |",
    "| :--- | :--- | :--- |",
    "| `--endpoint <HOST:PORT>` | 必填，可重复 | 支持 IPv4、主机名、方括号 IPv6（如 `[2001:db8::1]:26379`），端口范围 `1..65535`。<br>- 传 1 个：切换为 `mode: single`。<br>- 传 2 个及以上：切换为 `mode: sentinel`。 |",
    "| `--password <PASS>` | 与 `--clear-password` 互斥 | 设置主库密码 `b.value`；禁止空字符串及换行/空字符 |",
    "| `--clear-sentinel-password` | 与 `--sentinel-password` 互斥 | 删除已存哨兵密码 `b.sentinel.value`（不影响主库密码 `b.value`） |"
  ].join("\n");
  const parsed = parseMarkdownToDoc(md, notesSchema);
  const layout = computeDefaultTableColumnLayout(parsed.doc.child(0));
  assert.equal(layout.percents.length, 3);
  const sum = layout.percents.reduce((a, b) => a + b, 0);
  assert.ok(Math.abs(sum - 100) < 0.05, `expected percents to sum to 100, got ${sum}`);
  assert.ok(layout.percents[0] >= 15, `first column too narrow: ${layout.percents[0]}%`);
  assert.ok(layout.percents[1] >= 15, `second column too narrow: ${layout.percents[1]}%`);
  assert.ok(layout.percents[2] > layout.percents[0], `description column should be widest: ${layout.percents}`);
  assert.ok(layout.minWidthsPx[0] >= 150, `first column minWidth too small: ${layout.minWidthsPx[0]}px`);
});

test("createSidebar renders local_files virtual library with full-path metadata and contextmenu", () => {
  function makeStubEl(tag) {
    const attrs = new Map();
    const listeners = new Map();
    return {
      tagName: tag.toUpperCase(),
      className: "",
      title: "",
      draggable: false,
      children: [],
      style: {},
      hidden: false,
      scrollTop: 0,
      textContent: "",
      innerHTMLValue: "",
      get innerHTML() { return this.innerHTMLValue; },
      set innerHTML(v) {
        this.innerHTMLValue = String(v || "");
        if (this.innerHTMLValue === "") this.children = [];
      },
      get childElementCount() { return this.children.length; },
      appendChild(child) { this.children.push(child); return child; },
      setAttribute(k, v) { attrs.set(k, String(v)); },
      getAttribute(k) { return attrs.has(k) ? attrs.get(k) : null; },
      addEventListener(type, fn) {
        const list = listeners.get(type) || [];
        list.push(fn);
        listeners.set(type, list);
      },
      dispatch(type, ev) {
        for (const fn of listeners.get(type) || []) fn(ev);
      },
      querySelectorAll() { return []; },
      querySelector() { return null; },
      classList: { add() {}, remove() {} },
      focus() {},
      select() {}
    };
  }

  const prevDoc = globalThis.document;
  globalThis.document = { createElement: (tag) => makeStubEl(tag) };
  try {
    const tree = makeStubEl("div");
    let menuCall = null;
    const sb = createSidebar(
      {
        searchToggleBtn: makeStubEl("button"),
        addLibBtn: makeStubEl("button"),
        searchWrap: makeStubEl("div"),
        searchInput: makeStubEl("input"),
        searchResults: makeStubEl("div"),
        tree
      },
      {
        onOpenTreeMenu: (anchor, info) => { menuCall = { anchor, info }; }
      }
    );
    const fullPath = "/Users/demo/docs/cluster-save-redis.md";
    const ws = {
      active_note_key: "local1:n1",
      libraries: [
        {
          id: "local1",
          name: "本地目录",
          virtual_kind: "local_files",
          ai_readable: true,
          ai_writable: false,
          folders: [],
          notes: [
            { id: "n1", folder_id: null, title: "cluster-save-redis.md", file_path: fullPath, read_only: false, missing: false }
          ]
        }
      ]
    };
    sb.setWorkspace(ws);
    const noteRow = tree.children[0].children[1].children[0];
    assert.equal(noteRow.draggable, false);
    assert.equal(noteRow.getAttribute("data-file-path"), fullPath);
    assert.equal(noteRow.title, fullPath);

    let prevented = false;
    let stopped = false;
    noteRow.dispatch("contextmenu", {
      clientX: 120,
      clientY: 240,
      preventDefault() { prevented = true; },
      stopPropagation() { stopped = true; }
    });
    assert.equal(prevented, true);
    assert.equal(stopped, true);
    assert.deepEqual(menuCall?.anchor, { x: 120, y: 240 });
    assert.equal(menuCall?.info.kind, "local_note");
    assert.equal(menuCall?.info.file_path, fullPath);
  } finally {
    globalThis.document = prevDoc;
  }
});

test("rich editor block Enter and Space rules handle code fences, math, HR, and callouts", async () => {
  const mathEdits = [];
  const callbacks = {
    onEditMathBlock: (pos, tex) => mathEdits.push({ pos, tex })
  };

  const makeState = (doc, selPos, plugins = []) => {
    const pos = Math.max(0, Math.min(doc.content.size, selPos));
    const rulesPlugin = buildInputRules(notesSchema, callbacks);
    return PmEditorState.create({
      doc,
      selection: TextSelection.create(doc, pos),
      plugins: [rulesPlugin, ...plugins]
    });
  };

  const simulateTextInput = (st, text) => {
    const rulesPlugin = st.plugins.find((p) => p.spec && p.spec.isInputRules);
    let next = st;
    const mockView = {
      composing: false,
      get state() { return next; },
      dispatch(tr) { next = next.apply(tr); }
    };
    const { from, to } = next.selection;
    const handled = rulesPlugin.props.handleTextInput(mockView, from, to, text);
    if (!handled) {
      next = next.apply(next.tr.insertText(text, from, to));
    }
    return { state: next, handled };
  };

  const simulateType = (st, str) => {
    let cur = st;
    let lastHandled = false;
    for (const ch of str) {
      const res = simulateTextInput(cur, ch);
      cur = res.state;
      lastHandled = res.handled;
    }
    return { state: cur, lastHandled };
  };

  const simulateEnter = (st, cbs = callbacks) => {
    let next = st;
    const cmd = chainCommands(createRichEnterCommand(notesSchema, cbs), baseKeymap.Enter);
    const handled = cmd(st, (tr) => { next = st.apply(tr); });
    return { state: next, handled };
  };

  const pDoc = (text = "") =>
    notesSchema.nodes.doc.create(null, [
      notesSchema.nodes.paragraph.create(null, text ? [notesSchema.text(text)] : [])
    ]);

  // ``` + Enter -> empty code_block with caret at 1
  {
    let st = makeState(pDoc("```"), 4);
    const res = simulateEnter(st);
    assert.equal(res.handled, true);
    assert.equal(res.state.doc.child(0).type.name, "code_block");
    assert.equal(res.state.doc.child(0).attrs.lang, "");
    assert.equal(res.state.selection.from, 1);
    assert.equal(res.state.selection.$from.parent.type.name, "code_block");
  }

  // ```zig, ```c#, ~~~python, ```mermaid via Enter
  for (const [raw, expectedType, expectedLang] of [
    ["```zig", "code_block", "zig"],
    ["```c#", "code_block", "c#"],
    ["~~~python", "code_block", "python"],
    ["```mermaid", "mermaid_block", null]
  ]) {
    const st = makeState(pDoc(raw), 1 + raw.length);
    const res = simulateEnter(st);
    assert.equal(res.handled, true, `expected Enter to handle ${raw}`);
    const node = res.state.doc.child(0);
    assert.equal(node.type.name, expectedType, `wrong type for ${raw}`);
    if (expectedLang !== null) assert.equal(node.attrs.lang, expectedLang);
  }

  // Same triggers via Space still work
  for (const [raw, expectedType, expectedLang] of [
    ["```", "code_block", ""],
    ["```c#", "code_block", "c#"],
    ["~~~rust", "code_block", "rust"],
    ["```mermaid", "mermaid_block", null]
  ]) {
    const st = makeState(pDoc(raw), 1 + raw.length);
    const res = simulateTextInput(st, " ");
    assert.equal(res.handled, true, `expected Space to handle ${raw}`);
    const node = res.state.doc.child(0);
    assert.equal(node.type.name, expectedType);
    if (expectedLang !== null) assert.equal(node.attrs.lang, expectedLang);
  }

  // Trailing text preserved when opening code_block via Enter or Space
  {
    const stEnter = makeState(pDoc("```hello"), 4);
    const r1 = simulateEnter(stEnter);
    assert.equal(r1.state.doc.child(0).type.name, "code_block");
    assert.equal(r1.state.doc.child(0).textContent, "hello");
    assert.equal(r1.state.selection.from, 1);

    const stSpace = makeState(pDoc("```hello"), 4);
    const r2 = simulateTextInput(stSpace, " ");
    assert.equal(r2.state.doc.child(0).type.name, "code_block");
    assert.equal(r2.state.doc.child(0).textContent, "hello");
    assert.equal(r2.state.selection.from, 1);
  }

  // $$ + Enter dry-run must NOT fire onEditMathBlock; real dispatch & Space MUST fire it
  {
    mathEdits.length = 0;
    const st = makeState(pDoc("$$"), 3);
    const dryCmd = createRichEnterCommand(notesSchema, callbacks);
    assert.equal(dryCmd(st, undefined), true);
    await new Promise((r) => setTimeout(r, 25));
    assert.equal(mathEdits.length, 0, "dry-run must not schedule onEditMathBlock");

    const rEnter = simulateEnter(st);
    assert.equal(rEnter.state.doc.child(0).type.name, "math_block");
    assert.equal(rEnter.state.doc.child(0).attrs.tex, "");
    await new Promise((r) => setTimeout(r, 25));
    assert.equal(mathEdits.length, 1);
    assert.deepEqual(mathEdits[0], { pos: 0, tex: "" });

    mathEdits.length = 0;
    const rSpace = simulateTextInput(makeState(pDoc("$$"), 3), " ");
    assert.equal(rSpace.handled, true);
    assert.equal(rSpace.state.doc.child(0).type.name, "math_block");
    await new Promise((r) => setTimeout(r, 25));
    assert.equal(mathEdits.length, 1);
    assert.deepEqual(mathEdits[0], { pos: 0, tex: "" });
  }

  // Single-line $$E=mc^2$$ + Enter -> [math_block, paragraph] with caret in new paragraph
  {
    const st = makeState(pDoc("$$E=mc^2$$"), 11);
    const res = simulateEnter(st);
    assert.equal(res.state.doc.childCount, 2);
    assert.equal(res.state.doc.child(0).type.name, "math_block");
    assert.equal(res.state.doc.child(0).attrs.tex, "E=mc^2");
    assert.equal(res.state.doc.child(1).type.name, "paragraph");
    assert.equal(res.state.selection.from, 2);
    assert.equal(res.state.selection.$from.parent.type.name, "paragraph");
  }

  // Horizontal rule --- / *** / ___ via Enter and Space places caret INSIDE new empty paragraph even before another block
  for (const marker of ["---", "***", "___"]) {
    for (const via of ["enter", "space"]) {
      const doc = notesSchema.nodes.doc.create(null, [
        notesSchema.nodes.paragraph.create(null, [notesSchema.text(marker)]),
        notesSchema.nodes.paragraph.create(null, [notesSchema.text("Below")])
      ]);
      const st = makeState(doc, 1 + marker.length);
      const res = via === "enter" ? simulateEnter(st) : simulateTextInput(st, " ");
      assert.equal(res.handled, true, `${marker} via ${via}`);
      assert.equal(res.state.doc.childCount, 3);
      assert.equal(res.state.doc.child(0).type.name, "horizontal_rule");
      assert.equal(res.state.doc.child(1).type.name, "paragraph");
      assert.equal(res.state.doc.child(1).textContent, "");
      assert.equal(res.state.doc.child(2).textContent, "Below");
      assert.equal(res.state.selection.from, 2);
      assert.equal(res.state.selection.$from.parent, res.state.doc.child(1));
    }
  }

  // Typing ***bold italic*** at line start must NOT hijack into horizontal_rule
  {
    let st = makeState(pDoc(""), 1);
    const res = simulateType(st, "***bold italic***");
    assert.equal(res.state.doc.child(0).type.name, "paragraph");
    const first = res.state.doc.child(0).firstChild;
    assert.equal(first.text, "bold italic");
    const marks = first.marks.map((m) => m.type.name).sort();
    assert.deepEqual(marks, ["em", "strong"]);
  }

  // Callouts: top-level >[!note] + Enter, >[!important] + Space, AND standard `> ` -> blockquote -> [!variant]
  {
    const r1 = simulateEnter(makeState(pDoc(">[!note]"), 9));
    assert.equal(r1.state.doc.child(0).type.name, "callout");
    assert.equal(r1.state.doc.child(0).attrs.variant, "note");

    const r2 = simulateTextInput(makeState(pDoc(">[!important]"), 14), " ");
    assert.equal(r2.state.doc.child(0).type.name, "callout");
    assert.equal(r2.state.doc.child(0).attrs.variant, "important");

    // Standard `> ` + `[!note]` + Enter
    let st = makeState(pDoc(""), 1);
    st = simulateType(st, "> [!note]").state;
    assert.equal(st.doc.child(0).type.name, "blockquote");
    const r3 = simulateEnter(st);
    assert.equal(r3.state.doc.child(0).type.name, "callout");
    assert.equal(r3.state.doc.child(0).attrs.variant, "note");

    // Standard `> ` + `[!warning]` + Space
    let stW = makeState(pDoc(""), 1);
    stW = simulateType(stW, "> [!warning]").state;
    const r4 = simulateTextInput(stW, " ");
    assert.equal(r4.state.doc.child(0).type.name, "callout");
    assert.equal(r4.state.doc.child(0).attrs.variant, "warning");

    // Multi-paragraph blockquote preserves trailing paragraphs when converted via `[!important]` + Enter
    const bqDoc = notesSchema.nodes.doc.create(null, [
      notesSchema.nodes.blockquote.create(null, [
        notesSchema.nodes.paragraph.create(null, [notesSchema.text("[!important]")]),
        notesSchema.nodes.paragraph.create(null, [notesSchema.text("Keep second paragraph")])
      ])
    ]);
    const r5 = simulateEnter(makeState(bqDoc, 14));
    assert.equal(r5.state.doc.child(0).type.name, "callout");
    assert.equal(r5.state.doc.child(0).attrs.variant, "important");
    assert.equal(r5.state.doc.child(0).childCount, 2);
    assert.equal(r5.state.doc.child(0).child(1).textContent, "Keep second paragraph");
  }
});

test("list-item block conversions split safely without RangeError and preserve ordered numbering", () => {
  const callbacks = { onEditMathBlock: () => {} };
  const makeState = (doc, selPos) =>
    PmEditorState.create({
      doc,
      selection: TextSelection.create(doc, selPos),
      plugins: [buildInputRules(notesSchema, callbacks)]
    });
  const simulateTextInput = (st, text) => {
    const rulesPlugin = st.plugins.find((p) => p.spec && p.spec.isInputRules);
    let next = st;
    const mockView = {
      composing: false,
      get state() { return next; },
      dispatch(tr) { next = next.apply(tr); }
    };
    const { from, to } = next.selection;
    const handled = rulesPlugin.props.handleTextInput(mockView, from, to, text);
    return { state: next, handled };
  };
  const simulateEnter = (st) => {
    let next = st;
    const handled = createRichEnterCommand(notesSchema, callbacks)(st, (tr) => { next = st.apply(tr); });
    return { state: next, handled };
  };

  // Single-item bullet list conversions (no RangeError)
  for (const [marker, expectedType] of [
    ["```", "code_block"],
    ["$$", "math_block"],
    ["---", "horizontal_rule"]
  ]) {
    for (const via of ["enter", "space"]) {
      const doc = notesSchema.nodes.doc.create(null, [
        notesSchema.nodes.bullet_list.create(null, [
          notesSchema.nodes.list_item.create(null, [
            notesSchema.nodes.paragraph.create(null, [notesSchema.text(marker)])
          ])
        ])
      ]);
      const st = makeState(doc, 3 + marker.length);
      const res = via === "enter" ? simulateEnter(st) : simulateTextInput(st, " ");
      assert.equal(res.handled, true, `bullet list ${marker} via ${via}`);
      assert.equal(res.state.doc.child(0).type.name, expectedType);
    }
  }

  // Middle item of 3-item ordered_list splits and preserves order=3 on tail
  for (const [marker, expectedType] of [
    ["```js", "code_block"],
    ["$$", "math_block"],
    ["---", "horizontal_rule"]
  ]) {
    for (const via of ["enter", "space"]) {
      const doc = notesSchema.nodes.doc.create(null, [
        notesSchema.nodes.ordered_list.create({ order: 1 }, [
          notesSchema.nodes.list_item.create(null, [
            notesSchema.nodes.paragraph.create(null, [notesSchema.text("One")])
          ]),
          notesSchema.nodes.list_item.create(null, [
            notesSchema.nodes.paragraph.create(null, [notesSchema.text(marker)])
          ]),
          notesSchema.nodes.list_item.create(null, [
            notesSchema.nodes.paragraph.create(null, [notesSchema.text("Three")])
          ])
        ])
      ]);
      // doc(0) ol(0..1) li1(1..8: p=2..7, "One"=3..6) li2(8..9) p2(9..10) marker(10..)
      const st = makeState(doc, 10 + marker.length);
      const res = via === "enter" ? simulateEnter(st) : simulateTextInput(st, " ");
      assert.equal(res.handled, true, `ordered list ${marker} via ${via}`);
      assert.equal(res.state.doc.child(0).type.name, "ordered_list");
      assert.equal(res.state.doc.child(0).attrs.order, 1);
      assert.equal(res.state.doc.child(1).type.name, expectedType);
      const tail = res.state.doc.lastChild;
      assert.equal(tail.type.name, "ordered_list");
      assert.equal(tail.attrs.order, 3);
      assert.equal(tail.textContent, "Three");
    }
  }

  // Second paragraph inside list_item keeps code_block nested inside list_item
  {
    const doc = notesSchema.nodes.doc.create(null, [
      notesSchema.nodes.bullet_list.create(null, [
        notesSchema.nodes.list_item.create(null, [
          notesSchema.nodes.paragraph.create(null, [notesSchema.text("item")]),
          notesSchema.nodes.paragraph.create(null, [notesSchema.text("```")])
        ])
      ])
    ]);
    // p1: "item" ends at 7, p1 closes at 8; p2 opens at 8..9, "```" is 9..12
    const st = makeState(doc, 12);
    const res = simulateEnter(st);
    assert.equal(res.handled, true);
    assert.equal(res.state.doc.child(0).type.name, "bullet_list");
    const li = res.state.doc.child(0).child(0);
    assert.equal(li.child(0).type.name, "paragraph");
    assert.equal(li.child(1).type.name, "code_block");
    assert.equal(res.state.selection.$from.parent.type.name, "code_block");
  }
});

test("inline input rules cover italic/bold/strike/highlight/code/link/math and respect inCodeMark", () => {
  const makeState = (text = "", storedMarks = null) => {
    const doc = notesSchema.nodes.doc.create(null, [
      notesSchema.nodes.paragraph.create(null, text ? [notesSchema.text(text)] : [])
    ]);
    let st = PmEditorState.create({
      doc,
      selection: TextSelection.create(doc, 1 + text.length),
      plugins: [buildInputRules(notesSchema, {})]
    });
    if (storedMarks) {
      st = st.apply(st.tr.setStoredMarks(storedMarks));
    }
    return st;
  };
  const typeAll = (st, str) => {
    const rulesPlugin = st.plugins.find((p) => p.spec && p.spec.isInputRules);
    let next = st;
    const mockView = {
      composing: false,
      get state() { return next; },
      dispatch(tr) { next = next.apply(tr); }
    };
    for (const ch of str) {
      const { from, to } = next.selection;
      if (!rulesPlugin.props.handleTextInput(mockView, from, to, ch)) {
        next = next.apply(next.tr.insertText(ch, from, to));
      }
    }
    return next;
  };

  const cases = [
    ["*italic*", "italic", ["em"]],
    ["_italic_", "italic", ["em"]],
    ["**bold**", "bold", ["strong"]],
    ["__bold__", "bold", ["strong"]],
    ["***bi***", "bi", ["em", "strong"]],
    ["___bi___", "bi", ["em", "strong"]],
    ["~~strike~~", "strike", ["strike"]],
    ["==hl==", "hl", ["highlight"]],
    ["`code`", "code", ["code"]],
    ["[a](https://example.com)", "a", ["link"]]
  ];
  for (const [input, expectedText, expectedMarks] of cases) {
    const next = typeAll(makeState(""), input);
    const first = next.doc.child(0).firstChild;
    assert.equal(first.text, expectedText, `text mismatch for ${input}`);
    assert.deepEqual(first.marks.map((m) => m.type.name).sort(), expectedMarks, `marks mismatch for ${input}`);
  }

  // Inline math
  {
    const next = typeAll(makeState(""), "$x^2$");
    assert.equal(next.doc.child(0).firstChild.type.name, "inline_math");
    assert.equal(next.doc.child(0).firstChild.attrs.tex, "x^2");
  }

  // Non-triggers
  for (const plain of ["foo_bar_baz_qux", "2 * 3 * 4", "```foo`"]) {
    const next = typeAll(makeState(""), plain);
    assert.equal(next.doc.child(0).textContent, plain);
    next.doc.child(0).forEach((node) => {
      assert.equal(node.marks.length, 0, `unexpected mark in ${plain}`);
    });
  }

  // inCodeMark: false prevents formatting triggers while code storedMark is active
  for (const raw of ["**bold**", "*italic*", "~~strike~~", "==hl==", "$x$"]) {
    const next = typeAll(makeState("", [notesSchema.marks.code.create()]), raw);
    assert.equal(next.doc.child(0).textContent, raw, `should stay literal in code mark: ${raw}`);
    next.doc.child(0).forEach((node) => {
      assert.deepEqual(node.marks.map((m) => m.type.name), ["code"], `unexpected extra mark in code for ${raw}`);
    });
  }
});

test("rich editor Backspace, code block Shift-Tab, and table Enter commands", () => {
  const bsCmd = createRichBackspaceCommand(notesSchema);
  const runBs = (doc, selPos) => {
    const st = PmEditorState.create({ doc, selection: TextSelection.create(doc, selPos) });
    let next = st;
    const handled = chainCommands(bsCmd, baseKeymap.Backspace)(st, (tr) => { next = st.apply(tr); });
    return { state: next, handled };
  };

  // Backspace in empty code_block (at doc start and after paragraph) -> paragraph
  {
    const doc1 = notesSchema.nodes.doc.create(null, [
      notesSchema.nodes.code_block.create({ lang: "js", wrap: false, folded: false })
    ]);
    const r1 = runBs(doc1, 1);
    assert.equal(r1.handled, true);
    assert.equal(r1.state.doc.child(0).type.name, "paragraph");

    const doc2 = notesSchema.nodes.doc.create(null, [
      notesSchema.nodes.paragraph.create(null, [notesSchema.text("intro")]),
      notesSchema.nodes.code_block.create({ lang: "js", wrap: false, folded: false })
    ]);
    const r2 = runBs(doc2, 8);
    assert.equal(r2.handled, true);
    assert.equal(r2.state.doc.childCount, 2);
    assert.equal(r2.state.doc.child(1).type.name, "paragraph");
  }

  // Backspace at start of heading (empty and non-empty) -> paragraph preserving text
  {
    const doc1 = notesSchema.nodes.doc.create(null, [
      notesSchema.nodes.heading.create({ level: 1 })
    ]);
    const r1 = runBs(doc1, 1);
    assert.equal(r1.handled, true);
    assert.equal(r1.state.doc.child(0).type.name, "paragraph");

    const doc2 = notesSchema.nodes.doc.create(null, [
      notesSchema.nodes.heading.create({ level: 2 }, [notesSchema.text("Title")])
    ]);
    const r2 = runBs(doc2, 1);
    assert.equal(r2.handled, true);
    assert.equal(r2.state.doc.child(0).type.name, "paragraph");
    assert.equal(r2.state.doc.child(0).textContent, "Title");
  }

  // Shift-Tab inside code_block unindents single and multi-line selections, returns true at 0 indent
  {
    const shiftTab = createCodeBlockShiftTabCommand(notesSchema);
    const code = "  line1\n\tline2\n line3\nline4";
    const doc = notesSchema.nodes.doc.create(null, [
      notesSchema.nodes.code_block.create({ lang: "js" }, [notesSchema.text(code)])
    ]);
    const stMulti = PmEditorState.create({ doc, selection: TextSelection.create(doc, 1, 1 + code.length) });
    let next = stMulti;
    assert.equal(shiftTab(stMulti, (tr) => { next = stMulti.apply(tr); }), true);
    assert.equal(next.doc.child(0).textContent, "line1\nline2\nline3\nline4");

    // 0 indent still returns true to keep focus in editor
    const stZero = PmEditorState.create({ doc: next.doc, selection: TextSelection.create(next.doc, 1, 1) });
    assert.equal(shiftTab(stZero, () => { throw new Error("should not dispatch"); }), true);
  }

  // Enter inside table_cell and table_header inserts hard_break (serializes to <br>)
  {
    const enterCmd = createRichEnterCommand(notesSchema, {});
    const { doc } = parseMarkdownToDoc("| Head | Col |\n| :--- | :--- |\n| A | B |", notesSchema);
    let headerPos = -1;
    let cellPos = -1;
    doc.descendants((node, pos) => {
      if (node.type.name === "table_header" && headerPos < 0) headerPos = pos + 1;
      if (node.type.name === "table_cell" && cellPos < 0) cellPos = pos + 1;
    });
    const stCell = PmEditorState.create({ doc, selection: TextSelection.create(doc, cellPos + 1) });
    let afterCell = stCell;
    assert.equal(enterCmd(stCell, (tr) => { afterCell = stCell.apply(tr); }), true);
    afterCell = afterCell.apply(afterCell.tr.insertText("2"));
    assert.ok(serializeDocToMarkdown(afterCell.doc).includes("A<br>2"));

    const stHead = PmEditorState.create({ doc, selection: TextSelection.create(doc, headerPos + 4) });
    let afterHead = stHead;
    assert.equal(enterCmd(stHead, (tr) => { afterHead = stHead.apply(tr); }), true);
    afterHead = afterHead.apply(afterHead.tr.insertText("Sub"));
    assert.ok(serializeDocToMarkdown(afterHead.doc).includes("Head<br>Sub"));
  }
});

test("source editor Enter auto-closes fresh fences without disturbing existing closed blocks", () => {
  const runSourceEnter = (docText, cursorPos, readOnly = false) => {
    const st = EditorState.create({
      doc: docText,
      selection: { anchor: cursorPos },
      extensions: [zwMarkdownLanguage, EditorState.readOnly.of(readOnly)]
    });
    const spec = createSourceEnterTransaction(st);
    if (!spec) return null;
    return st.update(spec).state;
  };

  // Fresh ``` / ```zig / ~~~ at EOF
  for (const [raw, expectedDoc, expectedCaret] of [
    ["```", "```\n\n```", 4],
    ["```zig", "```zig\n\n```", 7],
    ["~~~", "~~~\n\n~~~", 4],
    ["  ```c#", "  ```c#\n  \n  ```", 10]
  ]) {
    const next = runSourceEnter(raw, raw.length);
    assert.ok(next, `expected auto-close for ${raw}`);
    assert.equal(next.doc.toString(), expectedDoc);
    assert.equal(next.selection.main.head, expectedCaret);
  }

  // Fresh ```txt above an existing closed ```shell block still auto-closes
  {
    const doc = "```txt\n\n```shell\necho old\n```\n";
    const next = runSourceEnter(doc, 6);
    assert.ok(next);
    assert.equal(next.doc.toString(), "```txt\n\n```\n\n```shell\necho old\n```\n");
    assert.equal(next.selection.main.head, 7);
  }

  // Already-closed block opening line and closing line return null
  assert.equal(runSourceEnter("```txt\nold\n```", 6), null);
  assert.equal(runSourceEnter("```txt\nold\n```", 14), null);
  assert.equal(runSourceEnter("```", 3, true), null);
});

test("createRichSelectAllCommand selects code block first, then whole document, and skips empty code block", () => {
  const cmd = createRichSelectAllCommand(notesSchema);
  const { doc } = parseMarkdownToDoc("Before\n\n```js\nconst a = 1;\nconst b = 2;\n```\n\nAfter", notesSchema);
  // Find code_block range
  let codePos = -1;
  let codeNode = null;
  doc.descendants((node, pos) => {
    if (node.type.name === "code_block" && codePos < 0) {
      codePos = pos;
      codeNode = node;
    }
    return true;
  });
  assert.ok(codePos > 0 && codeNode);
  const codeStart = codePos + 1;
  const codeEnd = codeStart + codeNode.content.size;

  // 1. Inside code_block -> first Cmd+A selects only code block contents
  let st = PmEditorState.create({ doc, selection: TextSelection.create(doc, codeStart + 3) });
  assert.equal(cmd(st, (tr) => { st = st.apply(tr); }), true);
  assert.equal(st.selection.from, codeStart);
  assert.equal(st.selection.to, codeEnd);

  // 2. Already selecting full code_block -> second Cmd+A selects entire document
  assert.equal(cmd(st, (tr) => { st = st.apply(tr); }), true);
  assert.equal(st.selection.from, 0);
  assert.equal(st.selection.to, doc.content.size);

  // 3. Outside code_block -> Cmd+A selects entire document directly
  let stOut = PmEditorState.create({ doc, selection: TextSelection.create(doc, 2) });
  assert.equal(cmd(stOut, (tr) => { stOut = stOut.apply(tr); }), true);
  assert.equal(stOut.selection.from, 0);
  assert.equal(stOut.selection.to, doc.content.size);

  // 4. Empty code_block -> returns true without selecting entire document
  const emptyDoc = notesSchema.nodes.doc.create(null, [
    notesSchema.nodes.paragraph.create(null, [notesSchema.text("Keep")]),
    notesSchema.nodes.code_block.create({ lang: "sh" })
  ]);
  const stEmpty = PmEditorState.create({ doc: emptyDoc, selection: TextSelection.create(emptyDoc, 7) });
  let dispatched = false;
  assert.equal(cmd(stEmpty, () => { dispatched = true; }), true);
  assert.equal(dispatched, false);
});

test("buildCodeDownloadFilename sanitizes title and language into safe .txt filename", () => {
  assert.equal(buildCodeDownloadFilename("部署脚本/测试:v1", "bash"), "部署脚本 测试 v1-bash.txt");
  assert.equal(buildCodeDownloadFilename("notes", "plain text"), "notes.txt");
  assert.equal(buildCodeDownloadFilename("notes", "c++"), "notes-cpp.txt");
  assert.equal(buildCodeDownloadFilename("notes", "c#"), "notes-csharp.txt");
  assert.equal(buildCodeDownloadFilename("...///", ""), "code.txt");
  assert.equal(buildCodeDownloadFilename("demo-zig", "zig"), "demo-zig.txt");
  assert.ok(buildCodeDownloadFilename("a".repeat(120), "python").endsWith(".txt"));
  assert.ok(buildCodeDownloadFilename("a".repeat(120), "python").length <= 64);
});

test("sidebar renders markdown icon for all notes, omits library dots, and sets data-group-color", () => {
  function makeStubEl(tag) {
    const attrs = new Map();
    const listeners = new Map();
    return {
      tagName: tag.toUpperCase(),
      className: "",
      title: "",
      draggable: false,
      children: [],
      style: {},
      hidden: false,
      scrollTop: 0,
      textContent: "",
      innerHTMLValue: "",
      get innerHTML() { return this.innerHTMLValue; },
      set innerHTML(v) {
        this.innerHTMLValue = String(v || "");
        if (this.innerHTMLValue === "") this.children = [];
      },
      get childElementCount() { return this.children.length; },
      appendChild(child) { this.children.push(child); return child; },
      setAttribute(k, v) { attrs.set(k, String(v)); },
      getAttribute(k) { return attrs.has(k) ? attrs.get(k) : null; },
      addEventListener(type, fn) {
        const list = listeners.get(type) || [];
        list.push(fn);
        listeners.set(type, list);
      },
      querySelectorAll() { return []; },
      querySelector() { return null; },
      classList: { add() {}, remove() {} },
      focus() {},
      select() {}
    };
  }

  const prevDoc = globalThis.document;
  globalThis.document = { createElement: (tag) => makeStubEl(tag) };
  try {
    const tree = makeStubEl("div");
    const sb = createSidebar({
      searchToggleBtn: makeStubEl("button"),
      addLibBtn: makeStubEl("button"),
      searchWrap: makeStubEl("div"),
      searchInput: makeStubEl("input"),
      searchResults: makeStubEl("div"),
      tree
    });
    sb.setWorkspace({
      active_note_key: "lib1:n1",
      libraries: [
        {
          id: "lib1",
          name: "日常",
          folders: [],
          notes: [{ id: "n1", folder_id: null, title: "记录", read_only: false }]
        },
        {
          id: "lib2",
          name: "项目",
          folders: [],
          notes: [{ id: "n2", folder_id: null, title: "方案", read_only: false }]
        }
      ]
    });
    const group0 = tree.children[0];
    const group1 = tree.children[1];
    assert.equal(group0.getAttribute("data-group-color"), "0");
    assert.equal(group1.getAttribute("data-group-color"), "1");

    const libRow0 = group0.children[0];
    assert.ok(!libRow0.children.some((c) => c.className === "zw-tree-dot"), "library row must not render a dot");
    assert.ok(libRow0.children[0].innerHTML.includes('width="13"'), "library chevron should match host sidebar 13px");

    const noteRow0 = group0.children[1].children[0];
    const noteIcon0 = noteRow0.children[0];
    assert.ok(noteIcon0.innerHTML.includes("M3.2 10.5V5.5"), "regular notes must use the Markdown M-down logo");
    assert.ok(noteIcon0.innerHTML.includes('fill="#2B7DE9"'), "Markdown logo must use blue badge fill");
    assert.ok(noteIcon0.innerHTML.includes('fill="#FFFFFF"'), "Markdown logo must use white glyph fill");
  } finally {
    globalThis.document = prevDoc;
  }
});

test("utf8Len, countTextStats, extractOutlineFromDoc fast mode, findActiveHeadingIndex, and computeDirtyRanges", () => {
  const te = new TextEncoder();
  for (const s of ["", "hello", "中文测试", "a😀b", "mix 混合 🚀 123\n换行"]) {
    assert.equal(utf8Len(s), te.encode(s).length, `utf8Len mismatch for ${JSON.stringify(s)}`);
  }

  const stats = countTextStats("Hello world 你好世界 2026-12-30 🚀");
  assert.equal(stats.words, 2 + 4 + 1);
  assert.ok(stats.chars > 0);
  assert.equal(stats.readingMinutes, 1);

  const md = "# 第一章\n\n正文段落\n\n## 1.1 子节\n\n```js\nconst x = 1;\n```\n\n## 1.2 另一节";
  const { doc, lineEnding } = parseMarkdownToDoc(md, notesSchema);
  const full = extractOutlineFromDoc(doc, lineEnding);
  const fast = extractOutlineFromDoc(doc, lineEnding, { fast: true });
  assert.equal(fast.length, full.length);
  for (let i = 0; i < full.length; i++) {
    assert.equal(fast[i].level, full[i].level);
    assert.equal(fast[i].text, full[i].text);
    assert.equal(fast[i].number, full[i].number);
    assert.equal(fast[i].block_index, full[i].block_index);
    assert.equal(fast[i].byte_offset, 0);
  }
  assert.equal(computeOutlineSignature(full), computeOutlineSignature(fast));

  const headings = [
    { top: 100 },
    { top: 300 },
    { top: 600 },
    { top: 900 }
  ];
  assert.equal(findActiveHeadingIndex(headings, (h) => h.top, 50), 0);
  assert.equal(findActiveHeadingIndex(headings, (h) => h.top, 100), 0);
  assert.equal(findActiveHeadingIndex(headings, (h) => h.top, 450), 1);
  assert.equal(findActiveHeadingIndex(headings, (h) => h.top, 950), 3);

  const st = PmEditorState.create({ doc, schema: notesSchema });
  const tr = st.tr.insertText("A", 1).insertText("B", doc.content.size - 1);
  const ranges = computeDirtyRanges(tr);
  assert.equal(ranges.length, 2, "disjoint multi-step edits must stay separate instead of collapsing to entire doc");
  assert.ok(ranges[0].to < ranges[1].from);
});

test("built editor.js bundle exists and stays under 1.05 MB uncompressed", () => {
  const raw = readFileSync(bundlePath);
  assert.ok(raw.length > 50_000, "bundle looks unexpectedly small");
  assert.ok(raw.length < 1_050_000, `bundle exceeds 1.05 MB budget: ${raw.length} bytes`);
  assert.ok(!raw.toString("utf8").includes("(?<!"), "bundle must not contain Safari <16.4 regex lookbehind");
});

test("notes editor CSS defaults to wide 1240px and respects typography CSS variables", () => {
  const css = readFileSync(resolve(here, "../../web_assets/editor.css"), "utf8");
  const html = readFileSync(resolve(here, "../../web_assets/index.html"), "utf8");
  const bundle = readFileSync(bundlePath, "utf8");
  assert.ok(html.includes('data-wide="true"'), "index.html should default to wide layout");
  assert.ok(css.includes("--zw-max-width: 1240px;"), "CSS default max width should be 1240px");
  assert.ok(css.includes("--zw-code-font-size: 13px;"), "CSS should expose --zw-code-font-size");
  assert.ok(!css.includes('.zw-app[data-wide="true"]'), "data-wide must not hardcode max-width over --zw-max-width");
  const compactBlock = css.match(/\.zw-app\[data-compact="true"\]\s*\{[^}]*\}/);
  assert.ok(compactBlock && !compactBlock[0].includes("--zw-font-size"), "compact mode must not override custom --zw-font-size");
  assert.ok(bundle.includes("update_notes_pref"), "bundle must emit update_notes_pref");
  assert.ok(bundle.includes("open_notes_settings"), "bundle must emit open_notes_settings");
  assert.ok(bundle.includes("setDefaultCodeWrap"), "bundle must wire setDefaultCodeWrap");
});

test("focusOrAppendTrailingParagraphTransaction appends paragraph only after non-paragraph tail", () => {
  // Trailing code_block
  const codeDoc = parseMarkdownToDoc("```sh\necho hi\n```", notesSchema).doc;
  const codeState = PmEditorState.create({ doc: codeDoc, schema: notesSchema });
  const codeTr = focusOrAppendTrailingParagraphTransaction(codeState);
  assert.equal(codeTr.doc.childCount, codeDoc.childCount + 1);
  assert.equal(codeTr.doc.lastChild.type.name, "paragraph");
  assert.equal(codeTr.doc.lastChild.content.size, 0);
  assert.equal(codeTr.selection.$from.parent, codeTr.doc.lastChild);

  // Trailing horizontal_rule and heading
  for (const md of ["---", "## End Heading"]) {
    const d = parseMarkdownToDoc(md, notesSchema).doc;
    const s = PmEditorState.create({ doc: d, schema: notesSchema });
    const tr = focusOrAppendTrailingParagraphTransaction(s);
    assert.equal(tr.doc.childCount, d.childCount + 1, `should append after: ${md}`);
    assert.equal(tr.doc.lastChild.type.name, "paragraph");
    assert.equal(tr.doc.lastChild.content.size, 0);
    assert.equal(tr.selection.$from.parent, tr.doc.lastChild);
  }

  // Trailing empty paragraph -> reuse without duplicating
  const emptyParaDoc = notesSchema.node("doc", null, [notesSchema.node("paragraph")]);
  const emptyParaState = PmEditorState.create({ doc: emptyParaDoc, schema: notesSchema });
  const emptyParaTr = focusOrAppendTrailingParagraphTransaction(emptyParaState);
  assert.equal(emptyParaTr.doc.childCount, 1);
  assert.equal(emptyParaTr.selection.from, 1);

  // Trailing non-empty paragraph -> move caret to end without appending
  const textDoc = parseMarkdownToDoc("hello world", notesSchema).doc;
  const textState = PmEditorState.create({ doc: textDoc, schema: notesSchema });
  const textTr = focusOrAppendTrailingParagraphTransaction(textState);
  assert.equal(textTr.doc.childCount, 1);
  assert.equal(textTr.selection.from, textDoc.content.size - 1);
});

test("code_block and callout NodeViews ignore attribute mutations on root dom and support upward lang menu", () => {
  const richSrc = readFileSync(resolve(here, "../src/rich_editor.js"), "utf8");
  const css = readFileSync(resolve(here, "../../web_assets/editor.css"), "utf8");

  assert.match(
    richSrc,
    /ignoreMutation\(mutation\)\s*\{\s*if\s*\(mutation\.type\s*===\s*"selection"\)\s*\{\s*return header\.contains\(mutation\.target\)\s*\|\|\s*lineGutter\.contains\(mutation\.target\);\s*\}\s*return !code\.contains\(mutation\.target\);\s*\}/,
    "code_block ignoreMutation must ignore root dom attribute mutations (zw-menu-open/data-lines) while tracking contentDOM"
  );
  assert.match(
    richSrc,
    /ignoreMutation\(mutation\)\s*\{\s*if\s*\(mutation\.type\s*===\s*"attributes"\s*&&\s*mutation\.target\s*===\s*dom\)\s*return true;\s*return iconWrap\.contains\(mutation\.target\);\s*\}/,
    "callout ignoreMutation must ignore attribute mutations on root dom"
  );
  assert.ok(
    css.includes('.zw-code-lang-menu[data-placement="top"]'),
    "CSS must style upward-placed language menu"
  );
});
