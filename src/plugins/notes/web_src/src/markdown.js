import MarkdownIt from "markdown-it";
import { utf8Len } from "./utils.js";

function isValidInlineMath(tex) {
  const trimmed = String(tex || "").trim();
  if (!trimmed) return false;
  if (/^\d/.test(trimmed) && !/[\\^_=+\-*/]/.test(trimmed)) return false;
  return true;
}

function createMarkdownParser() {
  const md = new MarkdownIt("default", {
    html: true,
    linkify: false,
    breaks: false,
    typographer: false
  });

  // Block math rule: $$ ... $$ (single-line or multi-line).
  md.block.ruler.before("fence", "zw_math_block", (state, startLine, endLine, silent) => {
    const startPos = state.bMarks[startLine] + state.tShift[startLine];
    const maxPos = state.eMarks[startLine];
    if (startPos + 2 > maxPos) return false;
    const firstLine = state.src.slice(startPos, maxPos);
    if (!firstLine.startsWith("$$")) return false;

    // Single-line $$ expr $$
    const singleMatch = firstLine.trim().match(/^\$\$(.+)\$\$$/);
    if (singleMatch && firstLine.trim() !== "$$$$") {
      if (silent) return true;
      const token = state.push("zw_math_block", "math", 0);
      token.block = true;
      token.content = singleMatch[1].trim();
      token.map = [startLine, startLine + 1];
      state.line = startLine + 1;
      return true;
    }

    if (firstLine.trim() !== "$$") return false;
    if (silent) return true;

    let nextLine = startLine + 1;
    let found = false;
    while (nextLine < endLine) {
      const pos = state.bMarks[nextLine] + state.tShift[nextLine];
      const max = state.eMarks[nextLine];
      if (state.src.slice(pos, max).trim() === "$$") {
        found = true;
        break;
      }
      nextLine++;
    }
    const content = state.getLines(startLine + 1, nextLine, state.tShift[startLine], false).trim();
    const token = state.push("zw_math_block", "math", 0);
    token.block = true;
    token.content = content;
    token.map = [startLine, found ? nextLine + 1 : nextLine];
    state.line = found ? nextLine + 1 : nextLine;
    return true;
  });

  // Inline math rule: $...$ respecting \$ escapes and avoiding plain prices ($100).
  md.inline.ruler.after("escape", "zw_inline_math", (state, silent) => {
    const src = state.src;
    const start = state.pos;
    if (src.charCodeAt(start) !== 0x24 /* $ */) return false;
    if (start + 1 >= state.posMax) return false;
    if (src.charCodeAt(start + 1) === 0x24 /* $$ */) return false;
    if (start > 0 && src.charCodeAt(start - 1) === 0x5c /* \ */) return false;

    let pos = start + 1;
    let found = -1;
    while (pos < state.posMax) {
      const ch = src.charCodeAt(pos);
      if (ch === 0x5c /* \ */ && pos + 1 < state.posMax) {
        pos += 2;
        continue;
      }
      if (ch === 0x0a /* \n */) break;
      if (ch === 0x24 /* $ */) {
        found = pos;
        break;
      }
      pos++;
    }
    if (found === -1 || found <= start + 1) return false;
    const raw = src.slice(start + 1, found);
    if (!isValidInlineMath(raw)) return false;

    if (!silent) {
      const token = state.push("zw_inline_math", "math", 0);
      token.content = raw.trim();
    }
    state.pos = found + 1;
    return true;
  });

  // Inline highlight rule: ==text== (supports nested inline marks via sub-parse)
  md.inline.ruler.before("emphasis", "zw_highlight", (state, silent) => {
    const src = state.src;
    const start = state.pos;
    if (src.charCodeAt(start) !== 0x3d /* = */ || src.charCodeAt(start + 1) !== 0x3d /* = */) {
      return false;
    }
    if (start > 0 && src.charCodeAt(start - 1) === 0x5c /* \ */) return false;
    if (start + 2 >= state.posMax || src.charCodeAt(start + 2) === 0x3d) return false;

    let pos = start + 2;
    let found = -1;
    while (pos + 1 < state.posMax) {
      const ch = src.charCodeAt(pos);
      if (ch === 0x5c /* \ */ && pos + 1 < state.posMax) {
        pos += 2;
        continue;
      }
      if (ch === 0x0a /* \n */) break;
      if (ch === 0x3d && src.charCodeAt(pos + 1) === 0x3d) {
        found = pos;
        break;
      }
      pos++;
    }
    if (found === -1 || found <= start + 2) return false;
    const inner = src.slice(start + 2, found);
    if (!inner || !inner.trim()) return false;

    if (!silent) {
      const openTok = state.push("zw_highlight_open", "mark", 1);
      openTok.markup = "==";
      state.md.inline.tokenize(Object.assign(new state.md.inline.State(inner, state.md, state.env, []), {
        tokens: state.tokens
      }));
      const closeTok = state.push("zw_highlight_close", "mark", -1);
      closeTok.markup = "==";
    }
    state.pos = found + 2;
    return true;
  });

  return md;
}

const mdParser = createMarkdownParser();

function escapeHtmlAttr(str) {
  return String(str || "")
    .replace(/&/g, "&amp;")
    .replace(/"/g, "&quot;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;");
}

function unescapeHtmlAttr(str) {
  return String(str || "")
    .replace(/&quot;/g, '"')
    .replace(/&lt;/g, "<")
    .replace(/&gt;/g, ">")
    .replace(/&amp;/g, "&");
}

export function clampImageRowRatio(ratio) {
  const n = Number(ratio);
  if (!Number.isFinite(n)) return 50;
  return Math.max(20, Math.min(80, Math.round(n)));
}

function parseImgTagAttrs(raw) {
  const trimmed = String(raw || "").trim();
  const m = trimmed.match(/^<img\b([^>]*?)\s*\/?>$/i);
  if (!m) return null;
  const attrStr = m[1] || "";
  const readAttr = (name) => {
    const rx = new RegExp(`\\b${name}\\s*=\\s*(?:"([^"]*)"|'([^']*)'|([^\\s"'>]+))`, "i");
    const am = attrStr.match(rx);
    return am ? unescapeHtmlAttr(am[1] ?? am[2] ?? am[3] ?? "") : "";
  };
  const src = readAttr("src").trim();
  if (!src) return null;
  const alt = readAttr("alt");
  const wAttr = readAttr("width").trim();
  let width = null;
  let widthPct = null;
  const pctMatch = wAttr.match(/^(\d+(?:\.\d+)?)%$/);
  if (pctMatch) {
    const p = parseFloat(pctMatch[1]);
    if (Number.isFinite(p) && p >= 10 && p <= 90) widthPct = p;
  } else if (wAttr) {
    const pxMatch = wAttr.match(/^(\d+)(?:px)?$/i);
    if (pxMatch) {
      const wRaw = parseInt(pxMatch[1], 10);
      if (Number.isFinite(wRaw) && wRaw >= 60 && wRaw <= 2400) width = wRaw;
    }
  }
  return { src, alt, width, widthPct };
}

function computeRowRatioFromImages(imgs) {
  if (!Array.isArray(imgs) || imgs.length < 2) return 50;
  const a = imgs[0];
  const b = imgs[1];
  if (a.widthPct != null && b.widthPct != null && a.widthPct + b.widthPct > 0) {
    return clampImageRowRatio((a.widthPct / (a.widthPct + b.widthPct)) * 100);
  }
  if (a.widthPct != null) return clampImageRowRatio(a.widthPct);
  if (b.widthPct != null) return clampImageRowRatio(100 - b.widthPct);
  if (a.width != null && b.width != null && a.width + b.width > 0) {
    return clampImageRowRatio((a.width / (a.width + b.width)) * 100);
  }
  return 50;
}

function parseDualImgHtmlBlock(raw) {
  const trimmed = String(raw || "").trim();
  if (/[\r\n]/.test(trimmed)) return null;
  const matches = [];
  const rx = /<img\b[^>]*?\/?>/gi;
  let rest = trimmed;
  let m;
  while ((m = rx.exec(trimmed)) !== null) {
    const info = parseImgTagAttrs(m[0]);
    if (!info) return null;
    matches.push(info);
  }
  if (matches.length !== 2) return null;
  rest = trimmed.replace(rx, "").trim();
  if (rest.length > 0) return null;
  return {
    items: matches.map((it) => ({ src: it.src, alt: it.alt })),
    ratio: computeRowRatioFromImages(matches)
  };
}

function parseMixedImgHtmlBlock(raw, schema) {
  if (!/[\r\n]/.test(raw)) return null;
  const lines = raw.split(/\r?\n/);
  const hasStandaloneImg = lines.some((line) => {
    const t = line.trim();
    return t.length > 0 && (parseImgTagAttrs(t) !== null || parseDualImgHtmlBlock(t) !== null);
  });
  if (!hasStandaloneImg) return null;

  const out = [];
  let textLines = [];
  const flushTextLines = () => {
    const joined = textLines.join("\n").trim();
    textLines = [];
    if (!joined) return;
    const subBlocks = parseBlockTokens(mdParser.parse(joined, {}), 0, null, schema).blocks;
    out.push(...subBlocks);
  };

  for (const line of lines) {
    const trimmed = line.trim();
    if (!trimmed) {
      flushTextLines();
      continue;
    }
    const single = parseImgTagAttrs(trimmed);
    if (single) {
      flushTextLines();
      out.push(
        schema.nodes.image_block.create({
          src: single.src,
          alt: single.alt,
          width: single.width
        })
      );
      continue;
    }
    const dual = parseDualImgHtmlBlock(trimmed);
    if (dual) {
      flushTextLines();
      out.push(schema.nodes.image_row.create({ items: dual.items, ratio: dual.ratio }));
      continue;
    }
    textLines.push(line);
  }
  flushTextLines();
  return out.length > 0 ? out : null;
}

function extractLineImages(lineTokens) {
  if (!Array.isArray(lineTokens) || lineTokens.length === 0) return null;
  const imgs = [];
  for (const ch of lineTokens) {
    if (ch.type === "image") {
      const alt = ch.children ? ch.children.map((c) => c.content || "").join("") : (ch.content || "");
      const src = ch.attrGet("src") || "";
      if (!src) return null;
      imgs.push({ src, alt, width: null, widthPct: null });
    } else if (ch.type === "html_inline") {
      const info = parseImgTagAttrs(ch.content);
      if (!info) return null;
      imgs.push(info);
    } else if (ch.type === "text" && /^\s*$/.test(ch.content || "")) {
      continue;
    } else {
      return null;
    }
  }
  return imgs.length === 1 || imgs.length === 2 ? imgs : null;
}

function parseParagraphBlocks(children, schema) {
  if (!Array.isArray(children) || children.length === 0) {
    return [schema.nodes.paragraph.create()];
  }

  // Split inline children into physical lines only outside open inline marks so
  // standalone image lines (e.g. single-newline after text or 3+ stacked images)
  // become full image_block / image_row nodes instead of degrading to inline_image.
  const lines = [];
  let current = [];
  let markDepth = 0;
  for (let i = 0; i < children.length; i++) {
    const tok = children[i];
    if ((tok.type === "softbreak" || tok.type === "hardbreak") && markDepth === 0) {
      lines.push({ tokens: current, breakAfter: tok });
      current = [];
      continue;
    }
    if (tok.nesting) markDepth = Math.max(0, markDepth + tok.nesting);
    current.push(tok);
  }
  lines.push({ tokens: current, breakAfter: null });

  const out = [];
  let pendingInline = [];
  let pendingBreak = null;

  const flushParagraph = () => {
    if (pendingInline.length === 0) return;
    out.push(schema.nodes.paragraph.create(null, buildInlineNodes(pendingInline, schema)));
    pendingInline = [];
    pendingBreak = null;
  };

  for (const line of lines) {
    const lineImages = extractLineImages(line.tokens);
    if (lineImages && lineImages.length === 1) {
      flushParagraph();
      out.push(
        schema.nodes.image_block.create({
          src: lineImages[0].src,
          alt: lineImages[0].alt,
          width: lineImages[0].width
        })
      );
    } else if (lineImages && lineImages.length === 2) {
      flushParagraph();
      out.push(
        schema.nodes.image_row.create({
          items: lineImages.map((it) => ({ src: it.src, alt: it.alt })),
          ratio: computeRowRatioFromImages(lineImages)
        })
      );
    } else {
      if (pendingInline.length > 0 && pendingBreak) {
        pendingInline.push(pendingBreak);
      }
      pendingInline.push(...line.tokens);
      pendingBreak = line.breakAfter;
    }
  }
  flushParagraph();
  return out.length > 0 ? out : [schema.nodes.paragraph.create()];
}

function parseAlignFromToken(token) {
  const style = token.attrGet("style") || "";
  const m = style.match(/text-align\s*:\s*(left|center|right)/i);
  return m ? m[1].toLowerCase() : "left";
}

function buildInlineNodes(children, schema) {
  const nodes = [];
  let activeMarks = [];

  const pushText = (text) => {
    if (!text) return;
    nodes.push(schema.text(text, activeMarks));
  };

  for (let i = 0; i < children.length; i++) {
    const tok = children[i];
    switch (tok.type) {
      case "text":
        pushText(tok.content);
        break;
      case "code_inline": {
        const mark = schema.marks.code.create();
        nodes.push(schema.text(tok.content, mark.addToSet(activeMarks)));
        break;
      }
      case "zw_inline_math":
        nodes.push(schema.nodes.inline_math.create({ tex: tok.content || "" }, null, activeMarks));
        break;
      case "image": {
        const alt = tok.children ? tok.children.map((c) => c.content || "").join("") : (tok.content || "");
        const src = tok.attrGet("src") || "";
        nodes.push(schema.nodes.inline_image.create({ src, alt }, null, activeMarks));
        break;
      }
      case "softbreak":
      case "hardbreak":
        nodes.push(schema.nodes.hard_break.create());
        break;
      case "strong_open":
        activeMarks = schema.marks.strong.create().addToSet(activeMarks);
        break;
      case "strong_close":
        activeMarks = schema.marks.strong.removeFromSet(activeMarks);
        break;
      case "em_open":
        activeMarks = schema.marks.em.create().addToSet(activeMarks);
        break;
      case "em_close":
        activeMarks = schema.marks.em.removeFromSet(activeMarks);
        break;
      case "s_open":
        activeMarks = schema.marks.strike.create().addToSet(activeMarks);
        break;
      case "s_close":
        activeMarks = schema.marks.strike.removeFromSet(activeMarks);
        break;
      case "zw_highlight_open":
        activeMarks = schema.marks.highlight.create().addToSet(activeMarks);
        break;
      case "zw_highlight_close":
        activeMarks = schema.marks.highlight.removeFromSet(activeMarks);
        break;
      case "link_open": {
        const href = tok.attrGet("href") || "";
        const title = tok.attrGet("title") || null;
        activeMarks = schema.marks.link.create({ href, title }).addToSet(activeMarks);
        break;
      }
      case "link_close":
        activeMarks = schema.marks.link.removeFromSet(activeMarks);
        break;
      case "html_inline": {
        const trimmedHtml = String(tok.content || "").trim();
        if (/^<br\s*\/?>$/i.test(trimmedHtml)) {
          nodes.push(schema.nodes.hard_break.create());
        } else {
          const imgInfo = parseImgTagAttrs(tok.content);
          if (imgInfo) {
            nodes.push(schema.nodes.inline_image.create(imgInfo));
          } else {
            pushText(tok.content);
          }
        }
        break;
      }
      default:
        if (tok.content) pushText(tok.content);
        break;
    }
  }
  return nodes;
}

function detectTaskPrefix(paraNode, schema) {
  if (!paraNode || paraNode.type.name !== "paragraph" || paraNode.content.childCount === 0) return null;
  const first = paraNode.content.firstChild;
  if (!first || !first.isText) return null;
  const m = first.text.match(/^\[([ xX])\](?:\s+(.*)|$)/);
  if (!m) return null;
  const checked = m[1].toLowerCase() === "x";
  const restText = m[2] || "";
  const children = [];
  if (restText) children.push(schema.text(restText, first.marks));
  for (let i = 1; i < paraNode.content.childCount; i++) {
    children.push(paraNode.content.child(i));
  }
  return {
    checked,
    paragraph: schema.nodes.paragraph.create(null, children)
  };
}

function extractCalloutFromBlocks(blocks, schema) {
  if (!blocks || blocks.length === 0) return null;
  const first = blocks[0];
  if (first.type.name !== "paragraph" || first.content.childCount === 0) return null;
  const firstChild = first.content.firstChild;
  if (!firstChild || !firstChild.isText) return null;
  const m = firstChild.text.match(/^\[!(NOTE|TIP|WARNING|CAUTION|IMPORTANT)\](?:\s*|\s+([\s\S]*))$/i);
  if (!m) return null;
  const rawTag = m[1].toUpperCase();
  const variant = rawTag.toLowerCase();
  const rest = m[2] || "";

  const remainingInline = [];
  if (rest) remainingInline.push(schema.text(rest, firstChild.marks));
  let startIdx = 1;
  // Drop leading softbreak/hardbreak right after `> [!NOTE]\n> body`
  if (!rest && first.content.childCount > 1 && first.content.child(1).type.name === "hard_break") {
    startIdx = 2;
  }
  for (let k = startIdx; k < first.content.childCount; k++) {
    remainingInline.push(first.content.child(k));
  }

  let bodyBlocks;
  if (remainingInline.length === 0 && blocks.length > 1) {
    bodyBlocks = blocks.slice(1);
  } else {
    bodyBlocks = [schema.nodes.paragraph.create(null, remainingInline), ...blocks.slice(1)];
  }
  if (bodyBlocks.length === 0) bodyBlocks = [schema.nodes.paragraph.create()];
  return schema.nodes.callout.create({ variant }, bodyBlocks);
}

function parseDetailsBlock(raw, schema) {
  const openMatch = raw.match(/^\s*<details\b([^>]*)>/i);
  if (!openMatch) return null;
  const closeIdx = raw.search(/<\/details\s*>\s*$/i);
  if (closeIdx === -1) return null;
  const attrs = openMatch[1] || "";
  const open = /\bopen\b/i.test(attrs);
  let inner = raw.slice(openMatch[0].length, closeIdx);
  let summaryText = "";
  const sumMatch = inner.match(/^\s*<summary\b[^>]*>([\s\S]*?)<\/summary\s*>/i);
  if (sumMatch) {
    summaryText = sumMatch[1].trim();
    inner = inner.slice(sumMatch[0].length);
  }
  const summaryInline = summaryText
    ? buildInlineNodes((mdParser.parseInline(summaryText, {})[0]?.children) || [], schema)
    : [];
  const innerTrimmed = inner.trim();
  const bodyBlocks = innerTrimmed
    ? parseBlockTokens(mdParser.parse(innerTrimmed, {}), 0, null, schema).blocks
    : [];
  const normalizedBody = bodyBlocks.length > 0 ? bodyBlocks : [schema.nodes.paragraph.create()];
  return schema.nodes.toggle_block.create(
    { open },
    [schema.nodes.toggle_summary.create(null, summaryInline), ...normalizedBody]
  );
}

function countTagDelta(str, tagName) {
  const opens = (str.match(new RegExp(`<${tagName}\\b[^>]*>`, "gi")) || []).length;
  const closes = (str.match(new RegExp(`</${tagName}\\s*>`, "gi")) || []).length;
  return opens - closes;
}

function parseBlockTokens(tokens, startIdx, stopType, schema) {
  const blocks = [];
  let i = startIdx;

  while (i < tokens.length) {
    const tok = tokens[i];
    if (stopType && tok.type === stopType) {
      return { blocks, nextIndex: i + 1 };
    }

    switch (tok.type) {
      case "heading_open": {
        const level = Math.max(1, Math.min(6, parseInt(tok.tag.slice(1), 10) || 1));
        const inlineTok = tokens[i + 1];
        const content = inlineTok && inlineTok.children ? buildInlineNodes(inlineTok.children, schema) : [];
        blocks.push(schema.nodes.heading.create({ level }, content));
        i += 3; // open, inline, close
        break;
      }
      case "paragraph_open": {
        const inlineTok = tokens[i + 1];
        const children = (inlineTok && inlineTok.children) || [];
        blocks.push(...parseParagraphBlocks(children, schema));
        i += 3;
        break;
      }
      case "blockquote_open": {
        const inner = parseBlockTokens(tokens, i + 1, "blockquote_close", schema);
        const content = inner.blocks.length ? inner.blocks : [schema.nodes.paragraph.create()];
        const callout = extractCalloutFromBlocks(content, schema);
        blocks.push(callout || schema.nodes.blockquote.create(null, content));
        i = inner.nextIndex;
        break;
      }
      case "hr":
        blocks.push(schema.nodes.horizontal_rule.create());
        i += 1;
        break;
      case "fence":
      case "code_block": {
        const lang = (tok.info || "").trim().split(/\s+/)[0] || "";
        const code = (tok.content || "").replace(/\n$/, "");
        if (tok.type === "fence" && lang.toLowerCase() === "mermaid") {
          blocks.push(schema.nodes.mermaid_block.create({ code, viewMode: "preview" }));
        } else {
          const textNode = code ? [schema.text(code)] : [];
          blocks.push(schema.nodes.code_block.create({ lang, wrap: false, folded: false }, textNode));
        }
        i += 1;
        break;
      }
      case "zw_math_block":
        blocks.push(schema.nodes.math_block.create({ tex: tok.content || "" }));
        i += 1;
        break;
      case "html_block": {
        const raw = (tok.content || "").replace(/\n$/, "");
        const imgInfo = parseImgTagAttrs(raw);
        if (imgInfo) {
          blocks.push(
            schema.nodes.image_block.create({
              src: imgInfo.src,
              alt: imgInfo.alt,
              width: imgInfo.width
            })
          );
          i += 1;
          break;
        }
        const dualImgs = parseDualImgHtmlBlock(raw);
        if (dualImgs) {
          blocks.push(schema.nodes.image_row.create({ items: dualImgs.items, ratio: dualImgs.ratio }));
          i += 1;
          break;
        }
        const mixedImgBlocks = parseMixedImgHtmlBlock(raw, schema);
        if (mixedImgBlocks) {
          blocks.push(...mixedImgBlocks);
          i += 1;
          break;
        }
        if (/^\s*<details\b/i.test(raw)) {
          const single = countTagDelta(raw, "details") === 0 ? parseDetailsBlock(raw, schema) : null;
          if (single) {
            blocks.push(single);
            i += 1;
            break;
          }
          // Multi-token <details> block split across blank lines
          let depth = countTagDelta(raw, "details");
          let closeIdx = -1;
          for (let k = i + 1; k < tokens.length; k++) {
            if (tokens[k].type === "html_block") {
              const txt = tokens[k].content || "";
              depth += countTagDelta(txt, "details");
              if (depth <= 0 && /<\/details\s*>/i.test(txt)) {
                closeIdx = k;
                break;
              }
            }
          }
          if (closeIdx !== -1) {
            const openMatch = raw.match(/^\s*<details\b([^>]*)>([\s\S]*)$/i);
            const open = !!(openMatch && /\bopen\b/i.test(openMatch[1] || ""));
            const afterOpen = openMatch ? (openMatch[2] || "") : "";
            let summaryText = "";
            let leadingBody = afterOpen;
            const sumMatch = afterOpen.match(/^\s*<summary\b[^>]*>([\s\S]*?)<\/summary\s*>([\s\S]*)$/i);
            if (sumMatch) {
              summaryText = sumMatch[1].trim();
              leadingBody = sumMatch[2] || "";
            }
            const midTokens = tokens.slice(i + 1, closeIdx);
            const midBlocks = parseBlockTokens(midTokens, 0, null, schema).blocks;
            const leadingTrim = leadingBody.trim();
            const leadingBlocks = leadingTrim
              ? parseBlockTokens(mdParser.parse(leadingTrim, {}), 0, null, schema).blocks
              : [];
            const closeRaw = (tokens[closeIdx].content || "").replace(/\n$/, "");
            const closeSplit = closeRaw.match(/^([\s\S]*?)<\/details\s*>([\s\S]*)$/i);
            const beforeClose = closeSplit ? closeSplit[1].trim() : "";
            const afterClose = closeSplit ? closeSplit[2].trim() : "";
            const trailingBlocks = beforeClose
              ? parseBlockTokens(mdParser.parse(beforeClose, {}), 0, null, schema).blocks
              : [];
            const bodyBlocks = [...leadingBlocks, ...midBlocks, ...trailingBlocks];
            const summaryInline = summaryText
              ? buildInlineNodes((mdParser.parseInline(summaryText, {})[0]?.children) || [], schema)
              : [];
            blocks.push(
              schema.nodes.toggle_block.create(
                { open },
                [
                  schema.nodes.toggle_summary.create(null, summaryInline),
                  ...(bodyBlocks.length ? bodyBlocks : [schema.nodes.paragraph.create()])
                ]
              )
            );
            if (afterClose) {
              blocks.push(...parseBlockTokens(mdParser.parse(afterClose, {}), 0, null, schema).blocks);
            }
            i = closeIdx + 1;
            break;
          }
        }
        blocks.push(schema.nodes.html_comment.create({ text: raw }));
        i += 1;
        break;
      }
      case "bullet_list_open": {
        const items = [];
        let j = i + 1;
        while (j < tokens.length && tokens[j].type !== "bullet_list_close") {
          if (tokens[j].type === "list_item_open") {
            const inner = parseBlockTokens(tokens, j + 1, "list_item_close", schema);
            const itemBlocks = inner.blocks.length ? inner.blocks : [schema.nodes.paragraph.create()];
            // Normalize leading non-paragraph block if present (list_item requires leading paragraph).
            if (itemBlocks[0].type.name !== "paragraph") {
              itemBlocks.unshift(schema.nodes.paragraph.create());
            }
            items.push(itemBlocks);
            j = inner.nextIndex;
          } else {
            j += 1;
          }
        }
        const taskInfos = items.map((ib) => detectTaskPrefix(ib[0], schema));
        const hasTasks = taskInfos.some(Boolean);
        if (hasTasks && items.length > 0 && taskInfos.every(Boolean)) {
          const taskNodes = items.map((ib, idx) => {
            const content = [taskInfos[idx].paragraph, ...ib.slice(1)];
            return schema.nodes.task_item.create({ checked: taskInfos[idx].checked }, content);
          });
          blocks.push(schema.nodes.task_list.create(null, taskNodes));
        } else if (hasTasks) {
          // Mixed list: split consecutive task vs bullet runs cleanly.
          let run = [];
          let runIsTask = !!taskInfos[0];
          const flushRun = () => {
            if (!run.length) return;
            if (runIsTask) {
              blocks.push(schema.nodes.task_list.create(null, run));
            } else {
              blocks.push(schema.nodes.bullet_list.create(null, run));
            }
            run = [];
          };
          items.forEach((ib, idx) => {
            const isTask = !!taskInfos[idx];
            if (isTask !== runIsTask) {
              flushRun();
              runIsTask = isTask;
            }
            if (isTask) {
              run.push(schema.nodes.task_item.create({ checked: taskInfos[idx].checked }, [taskInfos[idx].paragraph, ...ib.slice(1)]));
            } else {
              run.push(schema.nodes.list_item.create(null, ib));
            }
          });
          flushRun();
        } else if (items.length > 0) {
          blocks.push(
            schema.nodes.bullet_list.create(
              null,
              items.map((ib) => schema.nodes.list_item.create(null, ib))
            )
          );
        }
        i = j + 1;
        break;
      }
      case "ordered_list_open": {
        const order = parseInt(tok.attrGet("start") || "1", 10) || 1;
        const items = [];
        let j = i + 1;
        while (j < tokens.length && tokens[j].type !== "ordered_list_close") {
          if (tokens[j].type === "list_item_open") {
            const inner = parseBlockTokens(tokens, j + 1, "list_item_close", schema);
            const itemBlocks = inner.blocks.length ? inner.blocks : [schema.nodes.paragraph.create()];
            if (itemBlocks[0].type.name !== "paragraph") {
              itemBlocks.unshift(schema.nodes.paragraph.create());
            }
            items.push(schema.nodes.list_item.create(null, itemBlocks));
            j = inner.nextIndex;
          } else {
            j += 1;
          }
        }
        if (items.length > 0) {
          blocks.push(schema.nodes.ordered_list.create({ order }, items));
        }
        i = j + 1;
        break;
      }
      case "table_open": {
        const rows = [];
        let j = i + 1;
        while (j < tokens.length && tokens[j].type !== "table_close") {
          if (tokens[j].type === "tr_open") {
            const cells = [];
            j += 1;
            while (j < tokens.length && tokens[j].type !== "tr_close") {
              if (tokens[j].type === "th_open" || tokens[j].type === "td_open") {
                const isHeader = tokens[j].type === "th_open";
                const align = parseAlignFromToken(tokens[j]);
                const inlineTok = tokens[j + 1];
                const content = inlineTok && inlineTok.children ? buildInlineNodes(inlineTok.children, schema) : [];
                const cellType = isHeader ? schema.nodes.table_header : schema.nodes.table_cell;
                cells.push(cellType.create({ align }, content));
                j += 3;
              } else {
                j += 1;
              }
            }
            if (cells.length > 0) {
              rows.push(schema.nodes.table_row.create(null, cells));
            }
          }
          j += 1;
        }
        if (rows.length > 0) {
          blocks.push(schema.nodes.table.create(null, rows));
        }
        i = j + 1;
        break;
      }
      default:
        i += 1;
        break;
    }
  }

  return { blocks, nextIndex: i };
}

export function parseMarkdownToDoc(markdown, schema) {
  const src = String(markdown || "");
  const crlfCount = (src.match(/\r\n/g) || []).length;
  const lfCount = (src.match(/\n/g) || []).length - crlfCount;
  const lineEnding = crlfCount > lfCount ? "\r\n" : "\n";
  const trailingNewline = src.endsWith("\n");

  const normalized = src.replace(/\r\n/g, "\n");
  if (!normalized) {
    return {
      doc: schema.nodes.doc.create(null, [schema.nodes.paragraph.create()]),
      lineEnding,
      trailingNewline
    };
  }

  const tokens = mdParser.parse(normalized, {});
  const { blocks } = parseBlockTokens(tokens, 0, null, schema);
  if (blocks.length === 0) {
    blocks.push(schema.nodes.paragraph.create());
  }
  return {
    doc: schema.nodes.doc.create(null, blocks),
    lineEnding,
    trailingNewline
  };
}

function escapeTableCell(str) {
  return String(str || "").replace(/\r?\n/g, "<br>").replace(/\|/g, "\\|").trim();
}

function wrapInlineCode(text) {
  const s = String(text || "");
  if (s.indexOf("`") === -1) return "`" + s + "`";
  const maxRun = Math.max(...(s.match(/`+/g) || [""]).map((r) => r.length));
  const delim = "`".repeat(maxRun + 1);
  const pad = s.startsWith("`") || s.endsWith("`") ? " " : "";
  return delim + pad + s + pad + delim;
}

function markOpen(mark) {
  switch (mark.type.name) {
    case "strong": return "**";
    case "em": return "*";
    case "strike": return "~~";
    case "highlight": return "==";
    case "link": return "[";
    default: return "";
  }
}

function markClose(mark) {
  switch (mark.type.name) {
    case "strong": return "**";
    case "em": return "*";
    case "strike": return "~~";
    case "highlight": return "==";
    case "link": {
      const rawHref = mark.attrs.href || "";
      const href = /[\s()<>]/.test(rawHref) ? "<" + rawHref + ">" : rawHref;
      const title = mark.attrs.title ? ' "' + mark.attrs.title.replace(/"/g, '\\"') + '"' : "";
      return "](" + href + title + ")";
    }
    default: return "";
  }
}

function serializeInline(parentNode, opts = {}) {
  const inTable = !!opts.inTable;
  const count = parentNode.content.childCount;
  if (count === 0) return "";
  let out = "";
  const active = [];

  const closeTo = (keepCount) => {
    while (active.length > keepCount) {
      out += markClose(active.pop());
    }
  };

  for (let i = 0; i < count; i++) {
    const child = parentNode.content.child(i);
    if (child.isText) {
      const codeMark = child.marks.find((m) => m.type.name === "code");
      const targetMarks = child.marks.filter((m) => m.type.name !== "code");

      // Compute shared prefix of marks
      let keep = 0;
      while (keep < active.length && keep < targetMarks.length && active[keep].eq(targetMarks[keep])) {
        keep++;
      }
      closeTo(keep);
      for (let m = keep; m < targetMarks.length; m++) {
        out += markOpen(targetMarks[m]);
        active.push(targetMarks[m]);
      }

      const rawText = (child.text || "").replace(/\u200B/g, "");
      if (codeMark) {
        out += wrapInlineCode(rawText);
      } else {
        out += rawText;
      }
    } else if (child.type.name === "hard_break") {
      closeTo(0);
      if (inTable) {
        out += "<br>";
      } else {
        const next = i + 1 < count ? parentNode.content.child(i + 1) : null;
        const nextText = next && next.isText ? (next.text || "") : "";
        const needsHard = /^\s*(?:#{1,6}\s|[-*+]\s|\d+\.\s|>|```|~~~|\|)/.test(nextText);
        out += needsHard ? "  \n" : "\n";
      }
    } else {
      const targetMarks = (child.marks || []).filter((m) => m.type.name !== "code");
      let keep = 0;
      while (keep < active.length && keep < targetMarks.length && active[keep].eq(targetMarks[keep])) {
        keep++;
      }
      closeTo(keep);
      for (let m = keep; m < targetMarks.length; m++) {
        out += markOpen(targetMarks[m]);
        active.push(targetMarks[m]);
      }
      if (child.type.name === "inline_math") {
        out += "$" + (child.attrs.tex || "") + "$";
      } else if (child.type.name === "inline_image") {
        const w = child.attrs.width;
        if (w && Number.isFinite(Number(w)) && Number(w) >= 60) {
          out += `<img src="${escapeHtmlAttr(child.attrs.src || "")}" alt="${escapeHtmlAttr(child.attrs.alt || "")}" width="${Math.round(Number(w))}">`;
        } else {
          out += "![" + (child.attrs.alt || "") + "](" + (child.attrs.src || "") + ")";
        }
      }
    }
  }
  closeTo(0);
  return out;
}

function indentBlock(text, prefix, firstPrefix = prefix) {
  const lines = String(text || "").split("\n");
  return lines.map((l, idx) => {
    if (idx === 0) return firstPrefix + l;
    return l.length ? prefix + l : "";
  }).join("\n");
}

function serializeListNode(listNode, kind) {
  const items = [];
  const startOrder = kind === "ordered" ? (listNode.attrs.order || 1) : 1;
  listNode.forEach((itemNode, _offset, idx) => {
    const marker = kind === "task"
      ? "- [" + (itemNode.attrs.checked ? "x" : " ") + "] "
      : (kind === "ordered" ? (startOrder + idx) + ". " : "- ");
    const contIndent = " ".repeat(kind === "task" ? 2 : Math.max(2, marker.length));

    const parts = [];
    itemNode.forEach((child, _co, ci) => {
      if (child.type.name === "bullet_list" || child.type.name === "ordered_list" || child.type.name === "task_list") {
        const subKind = child.type.name === "ordered_list" ? "ordered" : (child.type.name === "task_list" ? "task" : "bullet");
        const sub = serializeListNode(child, subKind);
        parts.push(sub.split("\n").map((l) => (l ? contIndent + l : "")).join("\n"));
      } else {
        const s = serializeBlockNode(child, "\n");
        if (ci === 0) {
          parts.push(indentBlock(s, contIndent, marker));
        } else {
          parts.push("\n" + indentBlock(s, contIndent, contIndent));
        }
      }
    });
    items.push(parts.join("\n"));
  });
  return items.join("\n");
}

function serializeTableNode(tableNode) {
  const rows = [];
  let aligns = [];
  tableNode.forEach((rowNode, _offset, rowIdx) => {
    const cells = [];
    const rowAligns = [];
    rowNode.forEach((cellNode) => {
      cells.push(escapeTableCell(serializeInline(cellNode, { inTable: true })));
      rowAligns.push(cellNode.attrs.align || "left");
    });
    if (rowIdx === 0) aligns = rowAligns;
    rows.push(cells);
  });
  if (rows.length === 0) return "";
  const cols = Math.max(1, ...rows.map((r) => r.length));
  const padRow = (r) => {
    const out = [];
    for (let c = 0; c < cols; c++) out.push(r[c] || "");
    return "| " + out.join(" | ") + " |";
  };
  const headerLine = padRow(rows[0].map((c) => c || " "));
  const delimCells = [];
  for (let c = 0; c < cols; c++) {
    const a = aligns[c] || "left";
    delimCells.push(a === "center" ? ":---:" : (a === "right" ? "---:" : ":---"));
  }
  const delimLine = "| " + delimCells.join(" | ") + " |";
  const bodyLines = rows.slice(1).map(padRow);
  return [headerLine, delimLine, ...bodyLines].join("\n");
}

export function serializeBlockNode(node, nl = "\n") {
  switch (node.type.name) {
    case "heading": {
      const lvl = Math.max(1, Math.min(6, node.attrs.level || 1));
      return "#".repeat(lvl) + " " + serializeInline(node).replace(/\r?\n/g, " ").trim();
    }
    case "paragraph":
      return serializeInline(node).replace(/\r?\n/g, nl);
    case "blockquote": {
      const innerParts = [];
      node.forEach((child) => innerParts.push(serializeBlockNode(child, "\n")));
      return innerParts
        .join("\n\n")
        .split("\n")
        .map((l) => (l.length ? "> " + l : ">"))
        .join(nl);
    }
    case "callout": {
      const tag = String(node.attrs.variant || "note").toUpperCase();
      const innerParts = [];
      node.forEach((child) => innerParts.push(serializeBlockNode(child, "\n")));
      const bodyLines = innerParts
        .join("\n\n")
        .split("\n")
        .map((l) => (l.length ? "> " + l : ">"));
      return ["> [!" + tag + "]", ...bodyLines].join(nl);
    }
    case "toggle_block": {
      const summaryNode = node.firstChild;
      const summaryText = summaryNode ? serializeInline(summaryNode).replace(/\r?\n/g, " ").trim() : "";
      const bodyParts = [];
      for (let ci = 1; ci < node.childCount; ci++) {
        bodyParts.push(serializeBlockNode(node.child(ci), "\n"));
      }
      const body = bodyParts.join("\n\n").replace(/\n/g, nl);
      const openAttr = node.attrs.open ? " open" : "";
      if (body.length > 0) {
        return `<details${openAttr}>${nl}<summary>${summaryText}</summary>${nl}${nl}${body}${nl}${nl}</details>`;
      }
      return `<details${openAttr}>${nl}<summary>${summaryText}</summary>${nl}</details>`;
    }
    case "horizontal_rule":
      return "---";
    case "code_block": {
      const text = node.textContent || "";
      let fence = "```";
      if (text.indexOf("```") !== -1) {
        if (text.indexOf("~~~~") === -1) {
          fence = "~~~~";
        } else {
          const runs = text.match(/`+/g) || [];
          const maxTicks = runs.reduce((m, r) => Math.max(m, r.length), 0);
          fence = "`".repeat(Math.max(4, maxTicks + 1));
        }
      }
      return fence + (node.attrs.lang || "") + nl + text.replace(/\n/g, nl) + nl + fence;
    }
    case "mermaid_block": {
      const code = node.attrs.code || "";
      const runs = code.match(/`+/g) || [];
      const maxTicks = runs.reduce((m, r) => Math.max(m, r.length), 0);
      const fence = "`".repeat(Math.max(3, maxTicks + 1));
      return fence + "mermaid" + nl + code.replace(/\n/g, nl) + nl + fence;
    }
    case "math_block":
      return "$$" + nl + (node.attrs.tex || "").replace(/\n/g, nl) + nl + "$$";
    case "html_comment":
      return (node.attrs.text || "").replace(/\n/g, nl);
    case "image_block": {
      const w = node.attrs.width;
      if (w && Number.isFinite(Number(w)) && Number(w) >= 60) {
        return `<img src="${escapeHtmlAttr(node.attrs.src || "")}" alt="${escapeHtmlAttr(node.attrs.alt || "")}" width="${Math.round(Number(w))}">`;
      }
      return "![" + String(node.attrs.alt || "").replace(/([\[\]])/g, "\\$1") + "](" + (node.attrs.src || "") + ")";
    }
    case "image_row": {
      const items = Array.isArray(node.attrs.items) ? node.attrs.items : [];
      const ratio = clampImageRowRatio(node.attrs.ratio);
      if (items.length === 2 && ratio !== 50) {
        const leftPct = ratio;
        const rightPct = 100 - ratio;
        return (
          `<img src="${escapeHtmlAttr(items[0].src || "")}" alt="${escapeHtmlAttr(items[0].alt || "")}" width="${leftPct}%"> ` +
          `<img src="${escapeHtmlAttr(items[1].src || "")}" alt="${escapeHtmlAttr(items[1].alt || "")}" width="${rightPct}%">`
        );
      }
      return items
        .map((it) => "![" + String(it.alt || "").replace(/([\[\]])/g, "\\$1") + "](" + (it.src || "") + ")")
        .join(" ");
    }
    case "bullet_list":
      return serializeListNode(node, "bullet").replace(/\n/g, nl);
    case "ordered_list":
      return serializeListNode(node, "ordered").replace(/\n/g, nl);
    case "task_list":
      return serializeListNode(node, "task").replace(/\n/g, nl);
    case "table":
      return serializeTableNode(node).replace(/\n/g, nl);
    default:
      return node.textContent || "";
  }
}

export function serializeDocToMarkdown(doc, opts = {}) {
  const nl = opts.lineEnding || "\n";
  const trailingNewline = !!opts.trailingNewline;
  const parts = [];
  doc.forEach((child) => {
    parts.push(serializeBlockNode(child, nl));
  });
  let joined;
  if (parts.length === 1 && parts[0] === "") {
    joined = "";
  } else {
    joined = parts.join(nl + nl);
  }
  if (trailingNewline && joined.length > 0 && !joined.endsWith(nl)) {
    joined += nl;
  }
  return joined;
}

const LEADING_HEADING_NUMBER_RE =
  /^(?:[1-9]\d?(?:\.[1-9]\d?){3,5}\.?(?:\s+|$)|[1-9]\d{0,2}(?:\.\d{1,3}){1,2}\.?(?:\s+|$)|[1-9]\d{0,2}\.(?!\d)(?:\s*|$)|[1-9]\d{0,2}[、)）](?:\s*|$))/;

export function hasLeadingHeadingNumber(text) {
  const s = String(text || "").trim();
  return LEADING_HEADING_NUMBER_RE.test(s);
}

export function formatHeadingNumber(level, rawNumber) {
  const s = String(rawNumber || "");
  return s && !s.includes(".") ? `${s}.` : s;
}

export function leadingHeadingNumberLength(text) {
  const s = String(text || "");
  const trimmedStart = s.length - s.trimStart().length;
  const match = s.slice(trimmedStart).match(LEADING_HEADING_NUMBER_RE);
  return match ? trimmedStart + match[0].length : 0;
}

export function stripLeadingHeadingNumber(text) {
  const s = String(text || "");
  const len = leadingHeadingNumberLength(s);
  return len > 0 ? s.slice(len) : s;
}

export function applyHeadingNumbersToMarkdown(markdown, options = {}) {
  const preserveExisting = !!options.preserveExisting;
  const raw = String(markdown || "");
  const lineEnding = raw.includes("\r\n") ? "\r\n" : "\n";
  const lines = raw.replace(/\r\n/g, "\n").split("\n");
  const counters = [0, 0, 0, 0, 0, 0];
  let inFence = false;
  const out = lines.map((line) => {
    if (/^ {0,3}(?:`{3,}|~{3,})/.test(line)) {
      inFence = !inFence;
      return line;
    }
    if (inFence) return line;
    const hm = line.match(/^( {0,3}(#{1,6})[ \t]+)(.*?)([ \t]+#+\s*)?$/);
    if (!hm) return line;
    const lvl = hm[2].length;
    counters[lvl - 1] += 1;
    for (let k = lvl; k < 6; k++) counters[k] = 0;
    if (preserveExisting && hasLeadingHeadingNumber(hm[3])) return line;
    const parts = [];
    for (let k = 0; k < lvl; k++) {
      if (counters[k] > 0 || k === lvl - 1) parts.push(counters[k] || 1);
    }
    const desired = `${formatHeadingNumber(lvl, parts.join("."))} `;
    const body = stripLeadingHeadingNumber(hm[3]);
    const closing = hm[4] || "";
    return `${hm[1]}${desired}${body}${closing}`;
  });
  return out.join(lineEnding);
}

export function removeHeadingNumbersFromMarkdown(markdown) {
  const raw = String(markdown || "");
  const lineEnding = raw.includes("\r\n") ? "\r\n" : "\n";
  const lines = raw.replace(/\r\n/g, "\n").split("\n");
  let inFence = false;
  const out = lines.map((line) => {
    if (/^ {0,3}(?:`{3,}|~{3,})/.test(line)) {
      inFence = !inFence;
      return line;
    }
    if (inFence) return line;
    const hm = line.match(/^( {0,3}(#{1,6})[ \t]+)(.*?)([ \t]+#+\s*)?$/);
    if (!hm) return line;
    const body = stripLeadingHeadingNumber(hm[3]);
    if (body === hm[3]) return line;
    const closing = hm[4] || "";
    return `${hm[1]}${body}${closing}`;
  });
  return out.join(lineEnding);
}

export function computeHeadingNumbers(doc) {
  const counters = [0, 0, 0, 0, 0, 0];
  const entries = [];
  let blockIndex = 0;
  doc.forEach((node) => {
    if (node.type.name === "heading") {
      const lvl = Math.max(1, Math.min(6, node.attrs.level || 1));
      counters[lvl - 1] += 1;
      for (let k = lvl; k < 6; k++) counters[k] = 0;
      const nums = [];
      for (let k = 0; k < lvl; k++) {
        if (counters[k] > 0 || k === lvl - 1) nums.push(counters[k] || 1);
      }
      entries.push({
        blockIndex,
        level: lvl,
        text: node.textContent.trim(),
        number: nums.join(".")
      });
    }
    blockIndex += 1;
  });
  return entries;
}

export function computeOutlineSignature(headings) {
  if (!headings || headings.length === 0) return "";
  const parts = [];
  for (let i = 0; i < headings.length; i++) {
    const h = headings[i];
    parts.push(`${h.level}:${h.block_index}:${h.number || ""}:${h.text || ""}`);
  }
  return parts.join("\u001f");
}

export function extractOutlineFromDoc(doc, lineEnding = "\n", opts = {}) {
  const fast = !!opts.fast;
  const nlBytes = fast ? 0 : utf8Len(lineEnding);
  const counters = [0, 0, 0, 0, 0, 0];
  const outline = [];
  let byteOffset = 0;
  let blockIndex = 0;

  doc.forEach((node) => {
    if (node.type.name === "heading") {
      const lvl = Math.max(1, Math.min(6, node.attrs.level || 1));
      counters[lvl - 1] += 1;
      for (let k = lvl; k < 6; k++) counters[k] = 0;
      const nums = [];
      for (let k = 0; k < lvl; k++) {
        if (counters[k] > 0 || k === lvl - 1) nums.push(counters[k] || 1);
      }
      outline.push({
        level: lvl,
        text: node.textContent.trim(),
        number: nums.join("."),
        block_index: blockIndex,
        byte_offset: fast ? 0 : byteOffset
      });
    }
    if (!fast) {
      const serialized = serializeBlockNode(node, lineEnding);
      byteOffset += utf8Len(serialized) + nlBytes * 2;
    }
    blockIndex += 1;
  });

  return outline;
}

export function extractOutlineFromMarkdown(markdown) {
  const lines = String(markdown || "").replace(/\r\n/g, "\n").split("\n");
  const counters = [0, 0, 0, 0, 0, 0];
  const outline = [];
  let inFence = false;
  let byteOffset = 0;
  lines.forEach((line, idx) => {
    const bLen = utf8Len(line);
    if (/^ {0,3}(?:`{3,}|~{3,})/.test(line)) {
      inFence = !inFence;
    } else if (!inFence) {
      const hm = line.match(/^ {0,3}(#{1,6})\s+(.*?)(?:\s+#+\s*)?$/);
      if (hm) {
        const lvl = hm[1].length;
        counters[lvl - 1] += 1;
        for (let k = lvl; k < 6; k++) counters[k] = 0;
        const parts = [];
        for (let k = 0; k < lvl; k++) {
          if (counters[k] > 0 || k === lvl - 1) parts.push(counters[k] || 1);
        }
        outline.push({
          level: lvl,
          text: hm[2].trim(),
          number: parts.join("."),
          block_index: idx,
          byte_offset: byteOffset
        });
      }
    }
    byteOffset += bLen + 1;
  });
  return outline;
}

function charVisualWidth(cp, isCode) {
  const isWide =
    (cp >= 0x1100 && cp <= 0x115f) ||
    (cp >= 0x2e80 && cp <= 0xa4cf) ||
    (cp >= 0xac00 && cp <= 0xd7a3) ||
    (cp >= 0xf900 && cp <= 0xfaff) ||
    (cp >= 0xfe10 && cp <= 0xfe6f) ||
    (cp >= 0xff00 && cp <= 0xff60) ||
    (cp >= 0xffe0 && cp <= 0xffe6) ||
    (cp >= 0x20000 && cp <= 0x2fffd);
  if (isWide) return isCode ? 2.1 : 2.0;
  return isCode ? 1.15 : 1.0;
}

function measureTableCellVisual(cellNode) {
  let maxLineLen = 0;
  let curLineLen = 0;
  let maxTokenLen = 0;
  let curTokenLen = 0;
  let totalLen = 0;

  const flushToken = () => {
    if (curTokenLen > maxTokenLen) maxTokenLen = curTokenLen;
    curTokenLen = 0;
  };
  const flushLine = () => {
    flushToken();
    if (curLineLen > maxLineLen) maxLineLen = curLineLen;
    curLineLen = 0;
  };

  const count = cellNode.content.childCount;
  for (let i = 0; i < count; i++) {
    const child = cellNode.content.child(i);
    if (child.isText) {
      const isCode = child.marks && child.marks.some((m) => m.type.name === "code");
      const text = (child.text || "").replace(/\u200B/g, "");
      if (isCode) {
        // Inline code pills carry padding and border, add subtle visual weight.
        curLineLen += 0.9;
        totalLen += 0.9;
      }
      for (const ch of text) {
        if (ch === "\n" || ch === "\r") {
          flushLine();
          continue;
        }
        const cp = ch.codePointAt(0);
        const w = charVisualWidth(cp, isCode);
        curLineLen += w;
        totalLen += w;
        if (/\s/.test(ch)) {
          flushToken();
        } else {
          curTokenLen += w;
        }
      }
      if (isCode) {
        curLineLen += 0.9;
        totalLen += 0.9;
      }
    } else if (child.type.name === "hard_break") {
      flushLine();
    } else {
      curLineLen += 4;
      totalLen += 4;
      flushToken();
    }
  }
  flushLine();
  return {
    lineLen: Math.max(maxLineLen, totalLen > 0 ? Math.min(totalLen, 160) : 0),
    tokenLen: Math.min(maxTokenLen, 26),
    totalLen
  };
}

export function computeDefaultTableColumnLayout(tableNode) {
  let colCount = 0;
  tableNode.forEach((rowNode) => {
    let rowCols = 0;
    rowNode.forEach((cellNode) => {
      rowCols += (cellNode.attrs && cellNode.attrs.colspan) || 1;
    });
    if (rowCols > colCount) colCount = rowCols;
  });
  if (colCount <= 0) {
    return { percents: [], minWidthsPx: [], totalMinWidthPx: 0 };
  }

  const headerLens = Array(colCount).fill(0);
  const bodyLineLens = Array.from({ length: colCount }, () => []);
  const maxTokenLens = Array(colCount).fill(0);

  tableNode.forEach((rowNode, _offset, rowIdx) => {
    let col = 0;
    rowNode.forEach((cellNode) => {
      const span = Math.max(1, (cellNode.attrs && cellNode.attrs.colspan) || 1);
      const isHeader = rowIdx === 0 || cellNode.type.name === "table_header";
      const metrics = measureTableCellVisual(cellNode);
      if (span === 1 && col < colCount) {
        if (isHeader) {
          headerLens[col] = Math.max(headerLens[col], metrics.lineLen);
        } else if (metrics.totalLen > 0) {
          bodyLineLens[col].push(metrics.lineLen);
        }
        maxTokenLens[col] = Math.max(maxTokenLens[col], metrics.tokenLen);
      } else {
        const shareLine = metrics.lineLen / span;
        const shareToken = metrics.tokenLen / span;
        for (let k = 0; k < span && col + k < colCount; k++) {
          if (isHeader) {
            headerLens[col + k] = Math.max(headerLens[col + k], shareLine);
          } else if (metrics.totalLen > 0) {
            bodyLineLens[col + k].push(shareLine);
          }
          maxTokenLens[col + k] = Math.max(maxTokenLens[col + k], shareToken);
        }
      }
      col += span;
    });
  });

  const weights = [];
  const minWidthsPx = [];
  let totalWeight = 0;
  let totalMinWidthPx = 0;

  for (let c = 0; c < colCount; c++) {
    const samples = bodyLineLens[c].sort((a, b) => a - b);
    let typical = 0;
    if (samples.length > 0) {
      const p75Idx = Math.min(samples.length - 1, Math.floor((samples.length - 1) * 0.75));
      typical = Math.min(samples[p75Idx], 120);
    }
    const header = Math.min(headerLens[c], 60);
    const token = maxTokenLens[c];
    const score = Math.max(4, header, typical, token);
    const weight = Math.pow(score, 0.58);
    const floorScore = Math.max(header, Math.min(token, 26), Math.min(typical, 18));
    const minPx = Math.max(96, Math.min(220, Math.round(floorScore * 7.8 + 30)));
    weights.push(weight);
    minWidthsPx.push(minPx);
    totalWeight += weight;
    totalMinWidthPx += minPx;
  }

  const percents = [];
  let assigned = 0;
  for (let c = 0; c < colCount; c++) {
    if (c === colCount - 1) {
      percents.push(Math.max(1, Number((100 - assigned).toFixed(2))));
    } else {
      const pct = Number(((weights[c] / totalWeight) * 100).toFixed(2));
      percents.push(pct);
      assigned += pct;
    }
  }

  return { percents, minWidthsPx, totalMinWidthPx };
}

export function computeDocInsertByteOffset(doc, pos, lineEnding = "\n") {
  const nlBytes = utf8Len(lineEnding);
  let targetIndex = doc.childCount - 1;
  if (typeof pos === "number" && pos >= 0 && doc.childCount > 0) {
    let cursor = 0;
    for (let i = 0; i < doc.childCount; i++) {
      const child = doc.child(i);
      const next = cursor + child.nodeSize;
      if (pos <= next) {
        targetIndex = i;
        break;
      }
      cursor = next;
    }
  }
  let acc = 0;
  for (let i = 0; i <= targetIndex && i < doc.childCount; i++) {
    acc += utf8Len(serializeBlockNode(doc.child(i), lineEnding));
    if (i < targetIndex) acc += nlBytes * 2;
  }
  return acc;
}
