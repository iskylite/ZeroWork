import { escapeHtml } from "./utils.js";

const UNSUPPORTED_DIAGRAM_RE = /^(classDiagram|stateDiagram(?:-v2)?|erDiagram|gantt|pie|mindmap|gitGraph|journey|quadrantChart|requirementDiagram|C4Context|timeline|sankey-beta|xychart-beta)\b/i;
let markerSeq = 0;

/**
 * Lightweight offline Mermaid SVG renderer for Flowchart / Graph & SequenceDiagram.
 * Unsupported diagram types fall back to a clean source preview card instead of
 * feeding invalid syntax into the flowchart parser.
 */
export function renderMermaidSvg(source) {
  const raw = String(source || "");
  const lines = raw
    .split(/\r?\n/)
    .map((l) => l.trim())
    .filter((l) => l && !l.startsWith("%%"));
  if (lines.length === 0) {
    return '<div class="zw-mermaid-fallback">空 Mermaid 图表（点击“编辑源码”输入内容）</div>';
  }
  const header = lines[0];
  if (/^sequenceDiagram\b/i.test(header)) {
    return renderSequenceSvg(lines.slice(1));
  }
  const unsupported = header.match(UNSUPPORTED_DIAGRAM_RE);
  if (unsupported) {
    return '<div class="zw-mermaid-fallback">' +
      '<div class="zw-mermaid-fallback-title">暂不支持离线渲染图表类型：<code>' + escapeHtml(unsupported[1]) + "</code>（已保留源码）</div>" +
      '<pre class="zw-mermaid-fallback-src">' + escapeHtml(raw) + "</pre>" +
      "</div>";
  }
  const dirMatch = header.match(/^(?:flowchart|graph)\s+(TD|TB|BT|LR|RL)?/i);
  if (!dirMatch) {
    return '<div class="zw-mermaid-fallback">' +
      '<div class="zw-mermaid-fallback-title">无法识别的 Mermaid 图表语法（支持 flowchart / graph / sequenceDiagram）</div>' +
      '<pre class="zw-mermaid-fallback-src">' + escapeHtml(raw) + "</pre>" +
      "</div>";
  }
  const dir = dirMatch[1] ? dirMatch[1].toUpperCase() : "TD";
  return renderFlowchartSvg(lines.slice(1), dir);
}

function parseMermaidNodeToken(rawToken, nodesMap) {
  const tok = rawToken.trim();
  if (!tok) return null;
  const patterns = [
    { re: /^([A-Za-z0-9_.-]+)\(\[(.+)\]\)$/, shape: "stadium" },
    { re: /^([A-Za-z0-9_.-]+)\[\[(.+)\]\]$/, shape: "subroutine" },
    { re: /^([A-Za-z0-9_.-]+)\(\((.+)\)\)$/, shape: "circle" },
    { re: /^([A-Za-z0-9_.-]+)\{(.+)\}$/, shape: "diamond" },
    { re: /^([A-Za-z0-9_.-]+)\((.+)\)$/, shape: "round" },
    { re: /^([A-Za-z0-9_.-]+)\[(.+)\]$/, shape: "rect" }
  ];
  for (const p of patterns) {
    const m = tok.match(p.re);
    if (m) {
      const id = m[1];
      const label = m[2].replace(/^"|"$/g, "").trim();
      nodesMap.set(id, { id, label, shape: p.shape });
      return id;
    }
  }
  const bare = tok.match(/^([A-Za-z0-9_.-]+)$/);
  if (bare) {
    const id = bare[1];
    if (!nodesMap.has(id)) nodesMap.set(id, { id, label: id, shape: "rect" });
    return id;
  }
  return null;
}

function renderFlowchartSvg(lines, dir) {
  const nodesMap = new Map();
  const edges = [];

  for (const line of lines) {
    if (/^(?:subgraph|end|style|classDef|class|click)\b/i.test(line)) continue;
    const edgeRe = /^(.+?)\s*(-->|-\.->|==>|--)\s*(?:\|([^|]+)\|\s*)?(.+)$/;
    const em = line.match(edgeRe);
    if (em) {
      const fromId = parseMermaidNodeToken(em[1], nodesMap);
      const toId = parseMermaidNodeToken(em[4], nodesMap);
      if (fromId && toId) {
        edges.push({
          from: fromId,
          to: toId,
          style: em[2],
          label: (em[3] || "").trim()
        });
      }
      continue;
    }
    parseMermaidNodeToken(line.replace(/;$/, ""), nodesMap);
  }

  if (nodesMap.size === 0) {
    return '<div class="zw-mermaid-fallback">暂未识别到流程图节点</div>';
  }

  const indeg = new Map();
  const adj = new Map();
  for (const id of nodesMap.keys()) {
    indeg.set(id, 0);
    adj.set(id, []);
  }
  for (const e of edges) {
    if (e.from !== e.to) {
      adj.get(e.from).push(e.to);
      indeg.set(e.to, (indeg.get(e.to) || 0) + 1);
    }
  }

  const rank = new Map();
  const queue = [];
  for (const [id, d] of indeg.entries()) {
    if (d === 0) {
      rank.set(id, 0);
      queue.push(id);
    }
  }
  while (queue.length > 0) {
    const u = queue.shift();
    const ru = rank.get(u) || 0;
    for (const v of adj.get(u)) {
      rank.set(v, Math.max(rank.get(v) || 0, ru + 1));
      indeg.set(v, indeg.get(v) - 1);
      if (indeg.get(v) === 0) queue.push(v);
    }
  }
  for (const id of nodesMap.keys()) {
    if (!rank.has(id)) rank.set(id, 0);
  }

  const layers = [];
  for (const [id, r] of rank.entries()) {
    while (layers.length <= r) layers.push([]);
    layers[r].push(nodesMap.get(id));
  }
  if (dir === "BT" || dir === "RL") layers.reverse();
  const horizontal = (dir === "LR" || dir === "RL");

  const nodeW = 144;
  const nodeH = 44;
  const gapMain = 76;
  const gapCross = 32;
  const pad = 24;

  const maxCrossCount = Math.max(1, ...layers.map((l) => l.length));
  const crossSpan = maxCrossCount * nodeW + (maxCrossCount - 1) * gapCross;
  const mainSpan = layers.length * (horizontal ? nodeW : nodeH) + Math.max(0, layers.length - 1) * gapMain;

  const width = horizontal ? mainSpan + pad * 2 : crossSpan + pad * 2;
  const height = horizontal ? maxCrossCount * nodeH + (maxCrossCount - 1) * gapCross + pad * 2 : mainSpan + pad * 2;

  const coords = new Map();
  layers.forEach((layer, li) => {
    const count = layer.length;
    layer.forEach((node, ni) => {
      const textLen = Array.from(node.label).reduce((acc, c) => acc + (c.charCodeAt(0) > 255 ? 1.8 : 1), 0);
      const w = Math.max(96, Math.min(220, Math.round(textLen * 8.5 + 32)));
      const h = node.shape === "diamond" ? 54 : nodeH;
      let cx;
      let cy;
      if (horizontal) {
        const totalH = count * nodeH + (count - 1) * gapCross;
        const startY = (height - totalH) / 2;
        cx = pad + li * (nodeW + gapMain) + nodeW / 2;
        cy = startY + ni * (nodeH + gapCross) + nodeH / 2;
      } else {
        const totalW = count * nodeW + (count - 1) * gapCross;
        const startX = (width - totalW) / 2;
        cx = startX + ni * (nodeW + gapCross) + nodeW / 2;
        cy = pad + li * (nodeH + gapMain) + nodeH / 2;
      }
      coords.set(node.id, { cx, cy, w, h, node });
    });
  });

  const arrowId = "zw-arrow-" + (++markerSeq);
  let svg = '<svg xmlns="http://www.w3.org/2000/svg" width="' + Math.round(width) +
    '" height="' + Math.round(height) + '" viewBox="0 0 ' + Math.round(width) + " " + Math.round(height) + '">';
  svg += '<defs><marker id="' + arrowId + '" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="6.5" markerHeight="6.5" orient="auto-start-reverse">' +
    '<path d="M 0 1.5 L 9 5 L 0 8.5 z" fill="var(--zw-fg-muted)"/></marker></defs>';

  for (const e of edges) {
    const a = coords.get(e.from);
    const b = coords.get(e.to);
    if (!a || !b) continue;
    let x1 = a.cx;
    let y1 = a.cy;
    let x2 = b.cx;
    let y2 = b.cy;
    if (horizontal) {
      x1 = a.cx <= b.cx ? a.cx + a.w / 2 : a.cx - a.w / 2;
      x2 = a.cx <= b.cx ? b.cx - b.w / 2 : b.cx + b.w / 2;
    } else {
      y1 = a.cy <= b.cy ? a.cy + a.h / 2 : a.cy - a.h / 2;
      y2 = a.cy <= b.cy ? b.cy - b.h / 2 : b.cy + b.h / 2;
    }
    const mx = (x1 + x2) / 2;
    const my = (y1 + y2) / 2;
    const d = horizontal
      ? "M " + x1 + " " + y1 + " C " + mx + " " + y1 + ", " + mx + " " + y2 + ", " + x2 + " " + y2
      : "M " + x1 + " " + y1 + " C " + x1 + " " + my + ", " + x2 + " " + my + ", " + x2 + " " + y2;
    const dash = e.style === "-.->" ? ' stroke-dasharray="4 3"' : "";
    const sw = e.style === "==>" ? "2.4" : "1.5";
    const marker = e.style === "--" ? "" : ' marker-end="url(#' + arrowId + ')"';
    svg += '<path d="' + d + '" fill="none" stroke="var(--zw-fg-muted)" stroke-width="' + sw + '"' + dash + marker + "/>";
    if (e.label) {
      const lw = Math.max(32, e.label.length * 8 + 14);
      svg += '<rect x="' + (mx - lw / 2) + '" y="' + (my - 10) + '" width="' + lw + '" height="20" rx="5" fill="var(--zw-surface-elevated)" stroke="var(--zw-border)"/>';
      svg += '<text x="' + mx + '" y="' + (my + 4) + '" text-anchor="middle" font-size="11" fill="var(--zw-fg)">' + escapeHtml(e.label) + "</text>";
    }
  }

  for (const item of coords.values()) {
    const { cx, cy, w, h, node } = item;
    const x = cx - w / 2;
    const y = cy - h / 2;
    if (node.shape === "diamond") {
      const pts = cx + "," + y + " " + (x + w) + "," + cy + " " + cx + "," + (y + h) + " " + x + "," + cy;
      svg += '<polygon points="' + pts + '" fill="var(--zw-surface-elevated)" stroke="var(--zw-accent)" stroke-width="1.5"/>';
    } else if (node.shape === "circle") {
      const r = Math.max(w, h) / 2;
      svg += '<circle cx="' + cx + '" cy="' + cy + '" r="' + r + '" fill="var(--zw-surface-elevated)" stroke="var(--zw-accent)" stroke-width="1.5"/>';
    } else {
      const rx = node.shape === "stadium" ? h / 2 : (node.shape === "round" ? 10 : 6);
      svg += '<rect x="' + x + '" y="' + y + '" width="' + w + '" height="' + h + '" rx="' + rx + '" fill="var(--zw-surface-elevated)" stroke="var(--zw-border-strong)" stroke-width="1.4"/>';
    }
    svg += '<text x="' + cx + '" y="' + (cy + 4.5) + '" text-anchor="middle" font-size="12.5" font-weight="550" fill="var(--zw-fg)">' + escapeHtml(node.label) + "</text>";
  }

  svg += "</svg>";
  return svg;
}

function renderSequenceSvg(lines) {
  const actors = new Map();
  const messages = [];

  function ensureActor(id, label) {
    if (!actors.has(id)) {
      actors.set(id, { id, label: label || id, index: actors.size });
    } else if (label) {
      actors.get(id).label = label;
    }
  }

  for (const line of lines) {
    const pm = line.match(/^(?:participant|actor)\s+([A-Za-z0-9_.-]+)(?:\s+as\s+(.+))?$/i);
    if (pm) {
      ensureActor(pm[1], pm[2] ? pm[2].trim() : pm[1]);
      continue;
    }
    const mm = line.match(/^([A-Za-z0-9_.-]+)\s*(-->>|->>|-->|->)\s*([A-Za-z0-9_.-]+)\s*:\s*(.*)$/);
    if (mm) {
      ensureActor(mm[1]);
      ensureActor(mm[3]);
      messages.push({ from: mm[1], to: mm[3], arrow: mm[2], text: mm[4].trim() });
    }
  }

  if (actors.size === 0) {
    return '<div class="zw-mermaid-fallback">暂未识别到时序图参与者</div>';
  }

  const actorList = Array.from(actors.values());
  const colGap = 160;
  const padX = 88;
  const topY = 24;
  const boxW = 112;
  const boxH = 34;
  const rowH = 44;
  const width = padX * 2 + Math.max(0, actorList.length - 1) * colGap;
  const endY = topY + boxH + 24 + messages.length * rowH + 16;
  const height = endY + boxH + 18;

  const seqArrowId = "zw-seq-arrow-" + (++markerSeq);
  let svg = '<svg xmlns="http://www.w3.org/2000/svg" width="' + width + '" height="' + height + '" viewBox="0 0 ' + width + " " + height + '">';
  svg += '<defs><marker id="' + seqArrowId + '" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="6.5" markerHeight="6.5" orient="auto-start-reverse">' +
    '<path d="M 0 1.5 L 9 5 L 0 8.5 z" fill="var(--zw-accent)"/></marker></defs>';

  actorList.forEach((a, i) => {
    const cx = padX + i * colGap;
    a.cx = cx;
    svg += '<line x1="' + cx + '" y1="' + (topY + boxH) + '" x2="' + cx + '" y2="' + endY + '" stroke="var(--zw-border-strong)" stroke-dasharray="4 4"/>';
    for (const by of [topY, endY]) {
      svg += '<rect x="' + (cx - boxW / 2) + '" y="' + by + '" width="' + boxW + '" height="' + boxH + '" rx="7" fill="var(--zw-surface-elevated)" stroke="var(--zw-border-strong)" stroke-width="1.3"/>';
      svg += '<text x="' + cx + '" y="' + (by + 21) + '" text-anchor="middle" font-size="12" font-weight="600" fill="var(--zw-fg)">' + escapeHtml(a.label) + "</text>";
    }
  });

  messages.forEach((m, idx) => {
    const y = topY + boxH + 34 + idx * rowH;
    const fromX = actors.get(m.from).cx;
    const toX = actors.get(m.to).cx;
    const dashed = m.arrow.startsWith("--") ? ' stroke-dasharray="5 3"' : "";
    if (fromX === toX) {
      const d = "M " + fromX + " " + (y - 6) + " L " + (fromX + 36) + " " + (y - 6) + " L " + (fromX + 36) + " " + (y + 12) + " L " + fromX + " " + (y + 12);
      svg += '<path d="' + d + '" fill="none" stroke="var(--zw-accent)" stroke-width="1.5"' + dashed + ' marker-end="url(#' + seqArrowId + ')"/>';
      svg += '<text x="' + (fromX + 42) + '" y="' + (y + 5) + '" font-size="11.5" fill="var(--zw-fg)">' + escapeHtml(m.text) + "</text>";
    } else {
      svg += '<line x1="' + fromX + '" y1="' + y + '" x2="' + toX + '" y2="' + y + '" stroke="var(--zw-accent)" stroke-width="1.5"' + dashed + ' marker-end="url(#' + seqArrowId + ')"/>';
      svg += '<text x="' + ((fromX + toX) / 2) + '" y="' + (y - 6) + '" text-anchor="middle" font-size="11.5" fill="var(--zw-fg)">' + escapeHtml(m.text) + "</text>";
    }
  });

  svg += "</svg>";
  return svg;
}
